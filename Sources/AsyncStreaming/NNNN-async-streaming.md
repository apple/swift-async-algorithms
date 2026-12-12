# Generalized asynchronous streaming

* Proposal: [SE-NNNN](NNNN-async-streaming.md)
* Authors: [Franz Busch](https://github.com/FranzBusch), [Karoy
  Lorentey](https://github.com/lorentey), [David
  Smith](https://github.com/Catfish-Man)
* Review Manager: TBD
* Status: **Awaiting implementation**
* Implementation: …
* Related Proposals:
    - [SE-0298: Async/Await: Sequences][SE-0298]
    - [SE-0447: `Span`: Safe Access to Contiguous Storage][SE-0447]
    - [SE-0461: Run nonisolated async functions on the caller's actor by default][SE-0461]
    - [SE-0485: `OutputSpan`: delegate initialization of contiguous memory][SE-0485]
    - [Pitch: `InputSpan`][input-span]
    - [Pitch: Single-yield functions][single-yield]
    - [Pitch: Asynchronous access to pointers of spans][async-pointers]
* Review: ([pitch](https://forums.swift.org/...))

> Note: This is written as a Swift evolution proposal that includes all of the various
streaming types at once. Ideally, this will be broken into multiple smaller
pieces but it's important to understand how all of them fit together.
Additionally, this is based on current language capabilities.

## Summary of changes

Introduces four protocols for asynchronous streaming covering a matrix of memory
ownership and element ownership after the iteration.

 * `AsyncReader` reads into memory that the caller provides.
 * `AsyncDrainingReader` lends the reader's memory and lets the caller take
   ownership of the elements.
 * `AsyncWriter` writes from memory that the caller provides.
 * `AsyncLendingWriter` lends the writer's memory to be filled.

The protocols support noncopyable elements, bulk access, fused end-of-stream
signaling with an optional final-element payload, and bidirectional streaming
while maintaining structured concurrency.

Additionally, it provides bridging extensions between `AsyncDrainingReader` and
`AsyncSequence` to ease migrations.

## Motivation

`AsyncSequence` ([SE-0298]) gave Swift a concurrency-compatible model for
streams of values arriving over time. It has served us well but has a number of
important limitations that become apparent when building high-performance,
bidirectional I/O systems.

### Lack of bulk iteration

When each value is computationally "large", the overhead of calling `next()` is
negligible. But for simple types like bytes, that per-element overhead can dwarf
the actual work. This forces library authors into tricky, not-fully-general
workarounds with inline functions (as seen in `AsyncBufferedByteIterator`) or
into giving up on the `AsyncSequence` abstraction entirely.

### No support for noncopyable types

`AsyncSequence` was introduced before noncopyable types existed and requires its
`Element` to be `Copyable`. Streaming types are conceptually about moving values
from one place to another, and many important types such as move-only buffers
are noncopyable by nature.

### The iterator pattern is a poor fit for asynchronous streams

`AsyncSequence` followed the design of its synchronous counterpart `Sequence` by
using an iterator pattern. While iterators work well for synchronous
collections, they are a poor fit for asynchronous streams for two reasons:

 * Most asynchronous sequences do not support multiple iterators: Unlike an
   `Array`, which can be iterated multiple times independently, a network socket
   or file stream produces each value exactly once.
 * Most asynchronous sequences are not replayable: The iterator pattern suggests
   that calling `makeAsyncIterator()` again would restart iteration from the
   beginning, but this is almost never true for asynchronous sources.

### Lack of write-side protocol

During the design of APIs supporting bidirectional streaming, such as HTTP or
gRPC, it became apparent that `AsyncSequence`'s pull-based model only works for
one side. Trying to express both sides as an `AsyncSequence` forces the
introduction of unstructured tasks, breaking structured concurrency guarantees:

```swift
func bidirectionalStreaming(
    input: some AsyncSequence<UInt8, Never>
) async throws -> some AsyncSequence<UInt8, Never> {
    // The output sequence can produce values before input is fully consumed.
    // This forces an unstructured task to continue iterating the input
    // after this method returns.
    Task {
        for await byte in input {
            // Send byte
        }
    }
    return SomeOutputSequence()
}
```

### Buffer management has no single optimal strategy

Given the limitations above, we need new streaming protocols. Addressing the
per-element overhead requires buffers, but someone must be responsible for
creating and managing each buffer. There are two fundamental choices:

 * The caller provides the buffer: The stream fills (for reads) or drains (for
   writes) the caller's buffer.
 * The callee provides the buffer: The stream lends a filled buffer (for reads)
   or an empty buffer (for writes) to the caller.

Each strategy is optimal in different situations, and neither can be eliminated
without imposing unnecessary overhead on important use cases:

Callee-owned read is optimal when data arrives from an external source. For
example when doing interprocess communication, the kernel's virtual memory
system can re-map a buffer from one process to another with zero copying. If the
read stream takes a buffer from its caller, this zero-copy transfer still incurs
a copy to move data from the remapped buffer to the client's buffer. With
callee-owned read, the data can be used in-place. The same applies to
kernel-managed buffer schemes such as the provided buffers of `io_uring`, where
the kernel picks the buffer when the read completes.

Caller-owned read is optimal when reading into an existing buffer. If the
caller wants to initialize a subrange of an existing allocation by reading into
it, having the stream produce its own buffer forces at least a copy from the
stream's buffer into the target region. With caller-owned read, the stream fills
the target region directly.

Caller-owned write is optimal when the data already exists in a buffer. Writing
the contents of an `Array` to disk via a stream that uses the `write()` syscall
internally requires no intermediate buffer if the caller hands the array's
storage directly to the stream. If the stream (callee) provided its own buffer,
the caller would have to copy the array's elements into it first.

Callee-owned write is optimal when the destination already has storage. In many
situations the writer already owns a buffer such as a kernel-shared memory
region, a pre-registered I/O buffer, or the backing storage of a collection
being initialized. With callee-owned write, the writer exposes that existing
storage directly, letting the producer write into it in-place with no
intermediate buffer and no copy.

Caller-owned read and write are also important for Embedded Swift and other
resource-constrained environments, where the caller provides one buffer up front
and nothing else in the system ever needs to allocate.

### Owned buffers

Scoped access to a buffer covers most of streaming I/O, but not all of it. Some
I/O systems hand out buffers that the receiver owns until it gives them back.
For example, an I/O executor that uses the provided buffers of `io_uring` reads
into a buffer of a kernel-registered pool and hands the buffer to the reader,
which has to return it to the pool once it is done:

```swift
var buffer = try await connection.read()
parse(buffer.bytes)
buffer.return()
```

Owning the buffer lets the receiver keep it beyond a single read. An HTTP/2
server can split one read into the payloads of several streams and hand each
payload to the task that handles its stream. A proxy can forward a buffer that
it read from one connection to another connection without copying it, and keep
it for a retry until the peer acknowledged it.

Streaming protocols that only lend scoped spans force a copy in all of these
cases. The protocols have to be able to transfer the ownership of elements in
both directions.

## Proposed solution

We propose four protocols. They differ in two ways: who provides the memory that
an operation uses, and who owns the elements once the operation is done.

| Protocol | Memory and span | Elements afterwards |
| --- | --- | --- |
| `AsyncReader` | the caller's memory, `inout OutputSpan` | moved to the caller |
| `AsyncDrainingReader` | the reader's memory, `inout InputSpan` | the caller takes the ones it wants, the rest are gone |
| `AsyncWriter` | the caller's memory, `inout InputSpan` | moved to the writer |
| `AsyncLendingWriter` | the writer's memory, `inout OutputSpan` | moved to the writer |

The bite-sized pseudocode:

```
protocol AsyncReader {
    // Caller provides an output span; the reader appends elements to it and returns the final element at the end
    func read(
      into buffer: inout OutputSpan<Element>
    ) async throws -> FinalElement?
}

protocol AsyncDrainingReader {
    // Reader lends the next elements and, at the end, the final element; the caller takes the ones it wants
    func drainNext(
      maxCount: Int,
      body: (inout InputSpan<Element>, FinalElement?) async throws -> R
    ) async throws -> R
}

protocol AsyncWriter {
    // Caller hands over elements; the writer takes them and writes them out
    func write(
      _ elements: inout InputSpan<Element>
    ) async throws
    // Caller hands over the last elements; the writer writes them and ends the stream with the final element
    consuming func finish(
      _ elements: inout InputSpan<Element>,
      finalElement: FinalElement
    ) async throws
}

protocol AsyncLendingWriter {
    // Writer lends an output span; the caller appends elements and returns whether the stream ends with a final element
    func write(
      body: (inout OutputSpan<Element>) async throws -> AsyncWriteResult<R, FinalElement>
    ) async throws -> R
}
```

### Reading

`AsyncReader` appends the next elements of the stream to an `OutputSpan` that
the caller provides. The span can cover memory that the caller already owns,
e.g. the free capacity of a receive buffer, so the reader initializes the target
directly:

```swift
// `output` is an `OutputSpan<UInt8>` over the free capacity of the caller's buffer.
let finalElement = try await connection.read(into: &output)
```

`AsyncDrainingReader` lends the next elements as an `InputSpan` over memory that
the reader owns. This avoids a copy when the data already is in memory that the
reader controls, e.g. a buffer that the kernel picked when the read completed.
The body takes ownership of the elements that it removes from the span, and
`maxCount` limits how many elements one call lends. The elements that the body
doesn't consume are gone, i.e., the next call to `drainNext` doesn't deliver them
again. This can be used to model a socket that hands out leased buffers without
requiring the caller to provide storage for them:

```swift
try await connection.leasedBuffers.drainNext(maxCount: 16) { buffers, _ in
    while let buffer = buffers.popFirst() {
        try await demultiplexer.route(buffer) // Takes ownership, returns it later
    }
}
```

### Writing

`AsyncWriter` writes elements that the caller hands over as an `InputSpan`. The
span covers memory that the caller owns, e.g. the storage of an array or the
memory of a draining reader, and the writer takes ownership of the elements that
it writes. The memory stays with the caller. A writer that keeps noncopyable
elements after the call, e.g. leases in an outbound queue, moves them out of the
span. A pipe from a draining reader passes its span straight through:

```swift
try await upstream.drainNext(maxCount: 4096) { elements, _ in
    try await downstream.write(&elements)
}
```

`AsyncLendingWriter` lends an `OutputSpan` over memory that the writer owns,
e.g. a registered I/O buffer. The caller appends elements, which hands them over
to the writer. The writer decides how much space it lends, so only the body
knows when the last elements fit. The body therefore ends the stream by
returning `.finished` with the final element, and the last elements and the end
go out in a single transport operation:

```swift
var isDone = false
while !isDone {
    isDone = try await connection.write { output in
        // `encode(into:)` returns `true` once it appended the last bytes.
        encoder.encode(into: &output) ? .finished(true, ()) : .continuing(false)
    }
}
```

### Progressive disclosure

Four protocols is a lot to take in, and it immediately raises the question
"which one(s) should my type conform to?". We believe the following rule of
thumb gets the best results in the majority of situations:

> If you are not sure, pick `AsyncDrainingReader` for read streams and
> `AsyncWriter` for write streams.

Data produced by the callee flows toward the caller on the read side, so the
callee is the natural owner of the memory. On the write side, data produced by
the caller flows toward the callee, so the caller is the natural owner.

For example, protocol libraries such as HTTP and gRPC expose these two
protocols for their bodies and messages. `AsyncReader` and `AsyncLendingWriter`
are for the layers below them that want to avoid copies such as I/O backends
that read into or write from memory that they already own, and layers that
parse, frame or encrypt. For example, a TLS layer can read records directly into
its own framing buffer through `AsyncReader`, and it lends the space after a
record header through `AsyncLendingWriter`, so that the plaintext is encrypted
in place.

### Bridging with `AsyncSequence`

Rather than reparenting `AsyncSequence`, we provide bidirectional bridging
extensions that allow converting freely between the two abstractions:

```swift
// AsyncDrainingReader -> AsyncSequence
let sequence = someReader.asyncSequence

// AsyncSequence -> AsyncDrainingReader
let reader = someSequence.asyncReader
```

## Detailed design

### Support types

```swift
/// A type-safe wrapper around one of two distinct error types.
@frozen
public enum EitherError<First: Error, Second: Error>: Error {
  /// An error of the first type.
  case first(First)

  /// An error of the second type.
  case second(Second)

  /// Throws the underlying error, unwrapping this either error.
  public func unwrap() throws
}

extension EitherError where Second == Never {
    public func unwrap() throws(First)
}

extension EitherError where First == Never {
    public func unwrap() throws(Second)
}
```

`AsyncDrainingReader` and `AsyncLendingWriter` take a body closure, so they have
two distinct failure types: the stream operation can fail, and the body closure
can fail.

### `AsyncReader`

```swift
public protocol AsyncReader<Element, Failure>: ~Copyable, ~Escapable {
  associatedtype Element: ~Copyable
  associatedtype Failure: Error

  /// The data the reader delivers alongside the end-of-stream signal.
  ///
  /// Defaults to `Void`. Use `Never` for streams that never end.
  associatedtype FinalElement: ~Copyable = Void

  /// Reads the next elements of the stream into the provided output span.
  ///
  /// The reader appends at least one element, or returns the end of the
  /// stream, or both. A reader that has nothing to deliver suspends until it
  /// can. `buffer` must have free capacity. If the read throws, the elements
  /// that it appended before stay in `buffer`. The caller owns the appended
  /// elements.
  ///
  /// - Returns: The final element if the stream ended, otherwise `nil`.
  mutating func read(
    into buffer: inout OutputSpan<Element>
  ) async throws(Failure) -> FinalElement?
}
```

### `AsyncDrainingReader`

```swift
public protocol AsyncDrainingReader<Element, Failure>: ~Copyable, ~Escapable {
  associatedtype Element: ~Copyable
  associatedtype Failure: Error
  associatedtype FinalElement: ~Copyable = Void

  /// Lends the next elements of the stream to `body`, which takes ownership
  /// of the elements that it removes from the span.
  ///
  /// The reader lends between one and `maxCount` elements, or the end of the
  /// stream, or both. `maxCount` must be greater than zero. The elements that
  /// `body` doesn't remove are gone when `body` returns or throws. The next
  /// call doesn't deliver them again.
  mutating func drainNext<Return: ~Copyable, BodyFailure: Error>(
    maxCount: Int,
    body: (inout InputSpan<Element>, consuming FinalElement?) async throws(BodyFailure) -> Return
  ) async throws(EitherError<Failure, BodyFailure>) -> Return
}
```

### `AsyncWriter`

```swift
public protocol AsyncWriter<Element, Failure>: ~Copyable, ~Escapable {
  associatedtype Element: ~Copyable
  associatedtype Failure: Error

  /// The data the writer delivers alongside the end-of-stream signal.
  ///
  /// Defaults to `Void`. With `Never`, the stream can't be ended.
  associatedtype FinalElement: ~Copyable = Void

  /// Takes the given elements and writes them.
  ///
  /// When the call returns, `elements` is empty, and the writer owns the
  /// elements that it took. If the call throws, the elements that the writer
  /// didn't take stay in `elements`.
  mutating func write(_ elements: inout InputSpan<Element>) async throws(Failure)

  /// Takes the last elements, writes them, and ends the stream with the final
  /// element.
  consuming func finish(
    _ elements: inout InputSpan<Element>,
    finalElement: consuming FinalElement
  ) async throws(Failure)
}

extension AsyncWriter where Self: ~Copyable, Self: ~Escapable, FinalElement == Void {
  /// Ends the stream with no last elements.
  public consuming func finish() async throws(Failure)
}
```

### `AsyncLendingWriter`

```swift
/// The result of the body of a lending write.
public enum AsyncWriteResult<Return: ~Copyable, FinalElement: ~Copyable>: ~Copyable {
  /// The stream goes on after the appended elements.
  case continuing(Return)

  /// The stream ends with the final element after the appended elements.
  case finished(Return, FinalElement)
}

extension AsyncWriteResult: Copyable where Return: Copyable, FinalElement: Copyable {}

public protocol AsyncLendingWriter<Element, Failure>: ~Copyable, ~Escapable {
  associatedtype Element: ~Copyable
  associatedtype Failure: Error
  associatedtype FinalElement: ~Copyable = Void

  /// Lends an output span with free capacity to `body`, and writes the
  /// elements that `body` appends.
  ///
  /// The span has room for at least one element. Its size is chosen by the
  /// writer, and its boundaries carry no meaning for the caller. The writer
  /// owns the elements that `body` appends, also when `body` throws. If
  /// `body` returns `.finished`, the writer ends the stream with the final
  /// element after these elements.
  mutating func write<Return: ~Copyable, BodyFailure: Error>(
    _ body: (inout OutputSpan<Element>) async throws(BodyFailure) -> AsyncWriteResult<Return, FinalElement>
  ) async throws(EitherError<Failure, BodyFailure>) -> Return
}

extension AsyncLendingWriter where Self: ~Copyable, Self: ~Escapable {
  /// Ends the stream with the final element and no last elements.
  public consuming func finish(finalElement: consuming FinalElement) async throws(Failure)
}

extension AsyncLendingWriter where Self: ~Copyable, Self: ~Escapable, FinalElement == Void {
  /// Ends the stream with no last elements.
  public consuming func finish() async throws(Failure)
}
```

The writer decides how much space it lends, so a caller can't know in advance
whether its last elements fit into one span. Only the body sees the free
capacity, so the body decides whether the stream ends.

### Final-element payload

Every protocol has a `FinalElement` associated type, the data, if any, that the
stream delivers alongside its end-of-stream signal. The default is `Void`, which
means no final element. Besides `Void` there are two other possibilities:

 * `FinalElement == Never` expresses an endless stream. Examples are clocks, log
   tails, logging sinks and metrics emitters.
 * A custom payload type lets the stream attach structured data to its end,
   e.g. HTTP trailers, a checksum, or a gRPC status. The last elements and the
   payload can be fused into a single transport operation on both sides.

### Bridging between `AsyncDrainingReader` and `AsyncSequence`

The bridging extensions require `Element: Copyable`, since `AsyncSequence`
doesn't support noncopyable elements.

```swift
extension AsyncDrainingReader where Self: ~Copyable, Element: Copyable, FinalElement == Void {
    /// Returns an `AsyncSequence` that yields the elements of this reader one
    /// at a time.
    public var asyncSequence: AsyncDrainingReaderSequence<Self> { consuming get }
}

extension AsyncSequence {
    /// Returns an `AsyncDrainingReader` that lends the elements of this
    /// sequence.
    public var asyncReader: AsyncSequenceReader<Self> { get }
}
```

## Source compatibility

This proposal is purely additive. It introduces new protocols, types, and
extensions without modifying any existing declarations.

## ABI compatibility

This proposal is purely an extension of the ABI of the standard library and
doesn't change any existing features.

## Implications on adoption

Like almost all new types, these protocols don't support back deployment.

Library authors can adopt these protocols additively. Conforming a type to one
of the new protocols doesn't affect existing API or ABI.

## Future directions

### `AsyncDrainingReader` without closures

The draining reader lends its spans to a closure, because the stream has to run
code after the caller is done with the span. Closures don't compose with control
flow such as `break` and `return`, they need `EitherError` to keep the two
failures apart, and every new language feature for closures, e.g. typed throws
or `nonisolated(nonsending)`, has to be adopted in each of them.
[Single-yield functions][single-yield] yield a value and run code after the
caller is done with it, and could allow us to get rid of these closures. They
require support for `async` single-yield functions.

```swift
// Strawman
mutating func drainNext(maxCount: Int) async throws(Failure) -> yield inout (InputSpan<Element>, FinalElement?)
```

In addition to requiring async single-yield functions it also requires support
for noncopyable and nonescapable types in tuples.

The lending writer doesn't fit. The code after the yield has to write the
elements that the caller appended which is both an async and throwing operation.
The currently pitched single-yield functions allow neither.

### Algorithms

Common operations on streams are piping a reader into a writer and collecting
the elements of a reader into a container.

| Reader -> writer | Label | Elements |
| --- | --- | --- |
| `AsyncDrainingReader` -> `AsyncWriter` | `passingTo:` | the drained span is handed to the writer |
| `AsyncDrainingReader` -> `AsyncLendingWriter` | `movingInto:` | moved into the writer's span, also noncopyable ones |
| `AsyncReader` -> `AsyncLendingWriter` | `readingInto:` | read directly into the writer's span |
| `AsyncReader` -> `AsyncWriter` | `bufferingInto:through:` | read into the caller's span, then handed to the writer |

We will also need replacements for many of the algorithms provided by the
standard library and `swift-async-algorithms` such as `map`, `merge`, `zip`,
etc.

### More capabilities for streams

Some streams can do more than read and write in order. Each of these
capabilities fits a separate protocol or a concrete type better than a new
requirement on the protocols of this proposal:

 * Seeking: A file has a position that can be moved. A reader could skip a part
   without reading it, and a writer could go back to fill in a length. A socket
   or a pipe can't, so a separate protocol with a requirement such as
   `seek(to:)` could solve this.
 * Vectored I/O: `readv` and `writev` read into or write from several buffers in
   one system call, e.g. a header and a payload. A vectored protocol needs a
   collection of spans, whose size is best chosen by the stream, e.g. `IOV_MAX`
   entries for a file. The stream can manage that storage, as the lending
   protocols do for a single span. A collection of spans, e.g. a
   `MutableSpan` of `InputSpan` or `OutputSpan` values, isn't expressible today, since the
   elements of a span must be `Escapable`.

## Alternatives considered

### The set of protocols

#### Fewer protocols

We considered shipping only the draining reader and the caller-provided writer,
which are the natural direction of data flow on each side. However, they can't
read into memory that the caller already owns, e.g. the free capacity of an
array or a registered buffer, or write into memory that the writer already owns,
e.g. a registered send buffer.

#### A lending reader

A reader could lend its elements as a `Span` instead of an `InputSpan`, like
`BorrowingIteratorProtocol`, so that the caller borrows them:

```swift
mutating func nextSpan<Return: ~Copyable, BodyFailure: Error>(
  maxCount: Int,
  body: (Span<Element>, consuming FinalElement?) async throws(BodyFailure) -> Return
) async throws(EitherError<Failure, BodyFailure>) -> Return
```

A `Span` can view memory that the caller must not change, e.g. a read-only
memory mapping of a file. However, a stream doesn't need its elements after it
delivered them, so draining is the more natural contract.

#### A borrowing writer

`AsyncWriter` could borrow the caller's elements as a `Span`:

```swift
mutating func write(_ elements: Span<Element>) async throws(Failure)
```

The caller would keep its elements, so it could retry a request or send the same
bytes to several destinations without a copy, and it could write from memory
that it can't give up, e.g. a constant. However, the writer could then never
keep an element after the call, so a writer of noncopyable elements would have
to finish with them before it returns, e.g. it couldn't put them into an
outbound queue.

#### Omitting the `FinalElement` associated type

An earlier shape of this proposal had no final element. Readers signaled the end
with an empty buffer, and writers ended when they were destroyed or consumed.
That design is simpler to teach, but it fails on two fronts:

 * It can't deliver data with the end such as HTTP that sends trailers after the
   last DATA frame, e.g. checksums, signatures or a gRPC status, which are only
   known once the body was sent.
 * It can't fuse the last write with the end. HTTP/2, HTTP/3 and QUIC attach the
   END_STREAM flag to the frame that carries the last bytes. Without a `finish`
   that takes both, a writer needs two transport operations for every stream.

Defaulting `FinalElement` to `Void` keeps the common case simple.

### Naming

 * Names from the iteration protocols: The standard library has `Iterable` and
   `BorrowingIteratorProtocol`, and `ContainersPreview` has `Producer` and
   `Drain`. We considered `AsyncProducer` for the caller-provided reader and
   `AsyncDrain` for the draining reader. `Producer.generate(into:)` fills its
   target unless it reached the end, while an I/O reader must return as soon as
   it has at least one element, so the name would promise the wrong contract.
   The writers have no counterpart in the current iteration protocols.
   `AsyncIterable` would be misleading too, since `Iterable` is multi-pass and a
   stream can be read only once.
 * "Buffered": We considered `AsyncBufferedReader` and `AsyncBufferedWriter`. In
   Rust, Java and Go, a buffered reader or writer is a wrapper with an internal
   buffer that offers `consume(n)` or `flush()`. These protocols offer neither,
   and the name would collide with a concrete buffered reader type.
 * Naming after the caller: We considered `CallerAsyncReader` and
   `CallerAsyncWriter`. The prefix describes the strategy instead of the role,
   and it gives the most common write protocol the longer name.

### Approaches in other ecosystems

Other language ecosystems have explored the same problem space of async I/O
buffer management.

#### Go

Go's I/O model is built on two minimal interfaces: `io.Reader` with `Read(p
[]byte) (n int, err error)` and `io.Writer` with `Write(p []byte) (n int, err
error)`. Buffer ownership is strictly caller-owned in both directions. The
documentation states "implementations must not retain p" but this is enforced
only by convention since Go has no lifetime or borrowing annotations.

Go has no general-purpose callee-owned buffer interface. The `bufio.Reader` type
provides `Peek()` and `ReadSlice()` methods that return views into an internal
buffer, but only as concrete methods on a specific type, not as an interface
abstraction. When data arrives from the kernel or IPC in an existing buffer, the
caller-only model forces a copy into the caller's `[]byte`.

Go's goroutine model means there is less pressure to model async operations at
the type level. The `io.Reader`/`io.Writer` interfaces are synchronous, and
concurrency comes from running readers and writers in separate goroutines. This
simplifies interface signatures but means cancellation is handled separately via
`context.Context`, outside the I/O interfaces themselves.

#### .NET

.NET's classic `System.IO.Stream` uses caller-owned buffers, like Go:
`ReadAsync(Memory<byte> buffer)` and `WriteAsync(ReadOnlyMemory<byte> buffer)`.
Limitations observed in high-performance server code (ASP.NET Core's Kestrel)
motivated a redesign.

`System.IO.Pipelines` (2018) introduces `PipeReader` and `PipeWriter` as
separate types with distinct buffer ownership strategies:

 * `PipeReader` is callee-owned read. `ReadAsync()` returns a `ReadResult`
   containing a `ReadOnlySequence<byte>` which is a linked list of memory
   segments owned by the pipe. The caller examines the data in-place, then calls
   `AdvanceTo(consumed, examined)` to signal how much was processed. This
   enables partial consumption without copying and provides .NET's answer to
   non-contiguous buffers: segments from multiple network reads are chained
   together without coalescing into a single contiguous buffer.

 * `PipeWriter` is callee-owned write. The writer exposes its internal buffer
   via `GetMemory()`/`GetSpan()`, the caller fills it, then calls `Advance()` to
   commit. This is formalized as the `IBufferWriter<T>` interface. `PipeWriter`
   also offers `WriteAsync(ReadOnlyMemory<byte>)` as a caller-owned convenience
   that internally copies into the pipe's buffer.

Pipelines includes built-in backpressure: when unconsumed data exceeds a
configurable threshold, `FlushAsync()` suspends the writer until the reader
catches up.

The lifetime safety of buffer access in Pipelines is enforced at runtime. .NET's
`Span<T>` (a stack-only ref struct that cannot survive across `await` points)
provides some compile-time safety, but `Memory<T>` (the heap-storable
counterpart needed for async code) does not.

#### Rust

In the Rust ecosystem, the `AsyncRead` and `AsyncWrite` traits use borrowed
buffers (`&mut [u8]`), which works for readiness-based I/O but is fundamentally
incompatible with completion-based I/O where the kernel holds the buffer for an
indeterminate period. This led to a fragmented ecosystem: readiness-based
runtimes (tokio, async-std) use one set of traits, while completion-based
runtimes (tokio-uring, monoio, compio) use a different set of ownership-transfer
traits (`IoBuf`/`IoBufMut`).

A major contributor to this fragmentation is the interaction between Rust's
`Future` trait (where futures can be dropped at any suspension point) and
completion-based I/O (where the kernel may still hold a buffer when a future is
cancelled). This creates potential use-after-free scenarios that require complex
workarounds: ownership transfer, buffer graveyards, or the still-unresolved
async destructor.

#### What Swift's design learns from these ecosystems

Swift's structured concurrency model avoids the cancellation and buffer lifetime
problems that fragment Rust's ecosystem: structured concurrency guarantees that
child tasks complete before the parent scope exits, and cancellation is
cooperative. A cancelled read either throws without having consumed data, or
returns the data, and it never returns while the platform can still write into
the buffer. The closure-scoped design of the draining reader and the lending
writer provides compiler-enforced safety. The span types are `~Escapable`, so
the compiler ensures the borrowed memory cannot be stored beyond the closure
scope. This is stronger than Go's convention-based "must not retain p" and
.NET's runtime-only enforcement after `AdvanceTo`.

Rust's completion-based runtimes transfer the ownership of buffers through
traits of their own. In Swift, noncopyable elements and the `InputSpan` and
`OutputSpan` types transfer ownership through the same protocols, so
readiness-based and completion-based I/O don't need separate abstractions.

Covering both memory owners in both directions is unique among these
ecosystems. Go provides only caller-owned memory for both directions. .NET
Pipelines provides callee-owned memory for both directions (with a caller-owned
write convenience) but not caller-owned read as a first-class abstraction. This
proposal covers all combinations, informed by the observation that each is
optimal in distinct situations, and adds the draining reader for elements that
the caller has to own.

[SE-0298]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0298-asyncsequence.md
[SE-0447]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0447-span-access-shared-contiguous-storage.md
[SE-0461]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md
[SE-0485]: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0485-outputspan.md
[input-span]: https://forums.swift.org/t/pitch-inputspan/90942
[single-yield]: https://forums.swift.org/t/pitch-single-yield-functions/90319
[async-pointers]: https://forums.swift.org/t/pitch-asynchronous-access-to-pointers-of-spans/91016
