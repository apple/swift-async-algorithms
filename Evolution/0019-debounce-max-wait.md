# Debounce Maximum Interval

* Proposal: SAA-0019 (provisional)
* Author(s): [Ricky Witherspoon](https://github.com/Rspoon3)
* Status: **Proposed**
* Implementation: [Pull request #489](https://github.com/apple/swift-async-algorithms/pull/489)
* Decision Notes:
* Bugs:

## Introduction

`debounce` only emits after its source has been quiet for a full interval. This proposal adds overloads with a `maximumInterval` that caps the debounce deadline, so a busy source can emit without first going quiet.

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

Add `maximumInterval` to `debounce`. With downstream demand, the latest element is eligible for emission after the quiescence period or once `maximumInterval` has elapsed since the first pending element, whichever comes first.

```swift
for await tally in tallies.debounce(for: .seconds(5), maximumInterval: .seconds(60)) {
  try await studyStore.save(tally)
}
```

When the consumer is ready, the tally becomes eligible for a checkpoint after 5 seconds of quiet or after 60 seconds of sustained traffic. The cap is on the debounce timer, not on the time to write a checkpoint. A slow consumer or a slow disk can increase the time between writes. Unlike `throttle`, there is no separate leading-edge emission.

```swift
extension AsyncSequence {
  public func debounce<C: Clock>(
    for interval: C.Instant.Duration,
    maximumInterval: C.Instant.Duration,
    tolerance: C.Instant.Duration? = nil,
    clock: C
  ) -> AsyncDebounceSequence<Self, C>

  public func debounce(
    for interval: Duration,
    maximumInterval: Duration,
    tolerance: Duration? = nil
  ) -> AsyncDebounceSequence<Self, ContinuousClock>
}
```

## Detailed Design

The returned type is the existing `AsyncDebounceSequence`; its behavior without `maximumInterval` is unchanged.

When an element arrives and no earlier element is waiting, it starts a batch and the instant `maximumInterval` after it becomes the batch's maximum deadline. Later elements in the same batch replace the pending element and extend the quiescence deadline, but never past the maximum deadline. Once the deadline is reached, the latest element can be delivered subject to downstream demand and clock tolerance. After delivery, the next pending element starts a new batch.

* If the base sequence finishes, the pending element is emitted immediately, as with `debounce` today.
* If the base sequence throws, the error is rethrown immediately, as with `debounce` today.
* If `maximumInterval` is shorter than `interval`, the cap determines the debounce deadline.
* Elements are produced only in response to demand, so a slow consumer coalesces more elements into each emission.

## Effect on API Resilience

The new overloads are additive. The existing overloads and `AsyncDebounceSequence` are not changed.

## Alternatives Considered

### Name

The original `maxWait` spelling followed lodash's `debounce(fn, wait, { maxWait })`. The [pitch discussion](https://forums.swift.org/t/pitch-swift-async-algorithms-debounce-for/91293) suggested `maximumInterval` and a `ClosedRange<Duration>`. Separate labels distinguish the quiet period from the deadline cap; the debounce period itself does not range between the two values.

A throttle-style spelling such as a trailing-only `throttle` (RxJS `auditTime`, lodash `throttle(..., { leading: false })`) was considered, but it has no separate quiescence period, so the last value can be held for a full window after the source stops.

### Chunking

`chunks(ofCount:or:)` flushes on a count or a timer and could also bound the gap. It delivers every element, whereas this proposal delivers only the latest, which is what is wanted when each element is a snapshot that supersedes the previous one, such as a running tally. It is the right tool when every individual detection must be kept, for example to upload raw detections in batches.

### A new operator

A separate operator would duplicate the debounce state machine. An optional parameter shares it.

## Credits/Inspiration

[lodash `debounce`](https://lodash.com/docs/#debounce) and its `maxWait` option.
