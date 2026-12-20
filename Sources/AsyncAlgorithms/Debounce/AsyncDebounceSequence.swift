//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Async Algorithms open source project
//
// Copyright (c) 2022 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
//
//===----------------------------------------------------------------------===//

@available(AsyncAlgorithms 1.0, *)
extension AsyncSequence {
  /// Creates an asynchronous sequence that emits the latest element after a given quiescence period
  /// has elapsed by using a specified Clock.
  @available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
  public func debounce<C: Clock>(
    for interval: C.Instant.Duration,
    tolerance: C.Instant.Duration? = nil,
    clock: C
  ) -> AsyncDebounceSequence<Self, C> where Self: Sendable, Self.Element: Sendable {
    AsyncDebounceSequence(self, interval: interval, tolerance: tolerance, clock: clock)
  }

  /// Creates an asynchronous sequence that emits the latest element after a given quiescence period
  /// has elapsed.
  @available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
  public func debounce(
    for interval: Duration,
    tolerance: Duration? = nil
  ) -> AsyncDebounceSequence<Self, ContinuousClock> where Self: Sendable, Self.Element: Sendable {
    self.debounce(for: interval, tolerance: tolerance, clock: .continuous)
  }

  /// Creates an asynchronous sequence that emits the latest element after a given quiescence period
  /// has elapsed, or after a maximum interval has elapsed since the first element that has not yet been
  /// emitted, whichever happens first, by using a specified Clock.
  ///
  /// Unlike ``debounce(for:tolerance:clock:)``, a continuous stream of elements that arrive more frequently
  /// than `interval` does not keep extending the debounce deadline. The deadline is capped at
  /// `maximumInterval` from the first pending element, even if it is shorter than `interval`.
  /// Delivery still depends on downstream demand and clock tolerance.
  ///
  /// - Parameters:
  ///   - interval: The quiescence period that must elapse without a new element before the latest element
  ///     is emitted.
  ///   - maximumInterval: The cap on the debounce deadline, measured from the first pending element.
  ///   - tolerance: The tolerance of the clock.
  ///   - clock: The clock.
  @available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
  public func debounce<C: Clock>(
    for interval: C.Instant.Duration,
    maximumInterval: C.Instant.Duration,
    tolerance: C.Instant.Duration? = nil,
    clock: C
  ) -> AsyncDebounceSequence<Self, C> where Self: Sendable, Self.Element: Sendable {
    AsyncDebounceSequence(
      self,
      interval: interval,
      maximumInterval: maximumInterval,
      tolerance: tolerance,
      clock: clock
    )
  }

  /// Creates an asynchronous sequence that emits the latest element after a given quiescence period
  /// has elapsed, or after a maximum interval has elapsed since the first element that has not yet been
  /// emitted, whichever happens first.
  ///
  /// Unlike ``debounce(for:tolerance:)``, a continuous stream of elements that arrive more frequently
  /// than `interval` does not keep extending the debounce deadline. The deadline is capped at
  /// `maximumInterval` from the first pending element, even if it is shorter than `interval`.
  /// Delivery still depends on downstream demand and clock tolerance.
  ///
  /// - Parameters:
  ///   - interval: The quiescence period that must elapse without a new element before the latest element
  ///     is emitted.
  ///   - maximumInterval: The cap on the debounce deadline, measured from the first pending element.
  ///   - tolerance: The tolerance of the clock.
  @available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
  public func debounce(
    for interval: Duration,
    maximumInterval: Duration,
    tolerance: Duration? = nil
  ) -> AsyncDebounceSequence<Self, ContinuousClock> where Self: Sendable, Self.Element: Sendable {
    self.debounce(for: interval, maximumInterval: maximumInterval, tolerance: tolerance, clock: .continuous)
  }
}

/// An `AsyncSequence` that emits the latest element after a given quiescence period
/// has elapsed, optionally bounded by a maximum interval.
@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
public struct AsyncDebounceSequence<Base: AsyncSequence & Sendable, C: Clock>: Sendable where Base.Element: Sendable {
  private let base: Base
  private let clock: C
  private let interval: C.Instant.Duration
  private let maximumInterval: C.Instant.Duration?
  private let tolerance: C.Instant.Duration?

  /// Initializes a new ``AsyncDebounceSequence``.
  ///
  /// - Parameters:
  ///   - base: The base sequence.
  ///   - interval: The interval to debounce.
  ///   - maximumInterval: The cap on the debounce deadline, or `nil` for ordinary debounce behavior.
  ///   - tolerance: The tolerance of the clock.
  ///   - clock: The clock.
  init(
    _ base: Base,
    interval: C.Instant.Duration,
    maximumInterval: C.Instant.Duration? = nil,
    tolerance: C.Instant.Duration?,
    clock: C
  ) {
    self.base = base
    self.interval = interval
    self.maximumInterval = maximumInterval
    self.tolerance = tolerance
    self.clock = clock
  }
}

@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
extension AsyncDebounceSequence: AsyncSequence {
  public typealias Element = Base.Element

  public func makeAsyncIterator() -> Iterator {
    let storage = DebounceStorage(
      base: self.base,
      interval: self.interval,
      maximumInterval: self.maximumInterval,
      tolerance: self.tolerance,
      clock: self.clock
    )
    return Iterator(storage: storage)
  }
}

@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
extension AsyncDebounceSequence {
  public struct Iterator: AsyncIteratorProtocol {
    /// This class is needed to hook the deinit to observe once all references to the ``AsyncIterator`` are dropped.
    ///
    /// If we get move-only types we should be able to drop this class and use the `deinit` of the ``AsyncIterator`` struct itself.
    final class InternalClass: Sendable {
      private let storage: DebounceStorage<Base, C>

      fileprivate init(storage: DebounceStorage<Base, C>) {
        self.storage = storage
      }

      deinit {
        self.storage.iteratorDeinitialized()
      }

      func next() async rethrows -> Element? {
        try await self.storage.next()
      }
    }

    let internalClass: InternalClass

    fileprivate init(storage: DebounceStorage<Base, C>) {
      self.internalClass = InternalClass(storage: storage)
    }

    public mutating func next() async rethrows -> Element? {
      try await self.internalClass.next()
    }
  }
}

@available(*, unavailable)
extension AsyncDebounceSequence.Iterator: Sendable {}
