# Debounce Max Wait

* Proposal: [SAA-0019](https://github.com/apple/swift-async-algorithms/blob/main/Evolution/0019-debounce-max-wait.md)
* Author(s): [Ricky Witherspoon](https://github.com/Rspoon3)
* Status: **Proposed**
* Implementation: [Source](https://github.com/apple/swift-async-algorithms/blob/main/Sources/AsyncAlgorithms/Debounce/AsyncDebounceSequence.swift) |
[Tests](https://github.com/apple/swift-async-algorithms/blob/main/Tests/AsyncAlgorithmsTests/TestDebounce.swift)
* Decision Notes:
* Bugs:

## Introduction

`debounce` only emits after its source has been quiet for a full interval. This proposal adds an optional `maxWait` that bounds how long an element can be held back, so a source that never goes quiet is still emitted regularly.

## Motivation

Consider a municipality running a traffic study. A roadside sensor reports every car that passes, and the app keeps a running tally by direction and vehicle class. The study runs for days and cannot be repeated cheaply, so the tally is checkpointed to disk in case the app crashes. Writing a checkpoint for every car is wasteful, so the tally is debounced:

```swift
let tallies = detections.reductions(TrafficTally()) { tally, detection in
  tally.adding(detection)
}

for await tally in tallies.debounce(for: .seconds(5)) {
  try await studyStore.save(tally)
}
```

The traffic is bursty. At 3 a.m. a car passes every few minutes, and each one is checkpointed 5 seconds after it passes, which is what is wanted. During rush hour a car passes every second or two for hours, so there is never a 5 second gap. Every car restarts the quiescence period, and no checkpoint is written for the entire rush hour, which is the busiest and most valuable part of the study. If the app crashes at the end of it, the whole rush hour's counts are lost, which is exactly what the checkpoint was meant to prevent.

`throttle` bounds the gap between emissions but is not a replacement. It emits the first element immediately, and the last element of a burst is only emitted if another element follows it, so the final tally may never reach the disk (see [#266](https://github.com/apple/swift-async-algorithms/issues/266)). The same starvation of `debounce` was reported in [#260](https://github.com/apple/swift-async-algorithms/issues/260).

## Proposed Solution

Add `maxWait` to `debounce`. The latest element is emitted after the quiescence period, or once `maxWait` has elapsed since the first element that has not been emitted yet, whichever comes first.

```swift
for await tally in tallies.debounce(for: .seconds(5), maxWait: .seconds(60)) {
  try await studyStore.save(tally)
}
```

At night nothing changes: each car is checkpointed 5 seconds after it passes. During rush hour the tally is checkpointed at least every 60 seconds, so a crash loses at most about a minute of counts. When traffic dies down, the final tally is checkpointed after 5 seconds of quiet. A single car still waits for the quiescence period, so there is no leading edge as with `throttle`.

```swift
extension AsyncSequence {
  public func debounce<C: Clock>(
    for interval: C.Instant.Duration,
    maxWait: C.Instant.Duration,
    tolerance: C.Instant.Duration? = nil,
    clock: C
  ) -> AsyncDebounceSequence<Self, C>

  public func debounce(
    for interval: Duration,
    maxWait: Duration,
    tolerance: Duration? = nil
  ) -> AsyncDebounceSequence<Self, ContinuousClock>
}
```

## Detailed Design

The returned type is the existing `AsyncDebounceSequence`; its behavior without `maxWait` is unchanged.

When an element arrives and no earlier element is waiting, it starts a batch and the instant `maxWait` after it becomes the batch's maximum deadline. Later elements in the same batch replace the pending element and extend the quiescence deadline, but never past the maximum deadline. When the deadline is reached the latest element is emitted and the next element starts a new batch.

* If the base sequence finishes, the pending element is emitted immediately, as with `debounce` today.
* If the base sequence throws, the error is rethrown immediately, as with `debounce` today.
* If `maxWait` is shorter than `interval`, elements are emitted after `maxWait`.
* Elements are produced only in response to demand, so a slow consumer coalesces more elements into each emission.

## Effect on API Resilience

The new overloads are additive. The existing overloads and `AsyncDebounceSequence` are not changed.

## Alternatives Considered

### Name

`maxWait` follows lodash's `debounce(fn, wait, { maxWait })`. A throttle-style spelling such as a trailing-only `throttle` (RxJS `auditTime`, lodash `throttle(..., { leading: false })`) was considered, but it has no separate quiescence period, so the last value can be held for a full window after the source stops.

### Chunking

`chunks(ofCount:or:)` flushes on a count or a timer and could also bound the gap. It delivers every element, whereas this proposal delivers only the latest, which is what is wanted when each element is a snapshot that supersedes the previous one, such as a running tally. It is the right tool when every individual detection must be kept, for example to upload raw detections in batches.

### A new operator

A separate operator would duplicate the debounce state machine. An optional parameter shares it.

## Credits/Inspiration

[lodash `debounce`](https://lodash.com/docs/#debounce) and its `maxWait` option.
