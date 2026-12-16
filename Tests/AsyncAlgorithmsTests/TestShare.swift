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

#if compiler(>=6.2)

import XCTest
import AsyncAlgorithms
import Synchronization

@available(macOS 15.0, *)
final class TestShare: XCTestCase {

  // MARK: - Basic Functionality Tests

  func test_share_delivers_elements_to_multiple_consumers() async {
    let source = [1, 2, 3, 4, 5]
    let shared = source.async.share()
    let gate1 = Gate()
    let gate2 = Gate()

    async let consumer1 = Task.detached {
      var results = [Int]()
      var iterator = shared.makeAsyncIterator()
      gate1.open()
      await gate2.enter()
      while let value = await iterator.next(isolation: nil) {
        results.append(value)
      }
      return results
    }

    async let consumer2 = Task.detached {
      var results = [Int]()
      var iterator = shared.makeAsyncIterator()
      gate2.open()
      await gate1.enter()
      while let value = await iterator.next(isolation: nil) {
        results.append(value)
      }
      return results
    }
    let results1 = await consumer1.value
    let results2 = await consumer2.value

    XCTAssertEqual(results1, [1, 2, 3, 4, 5])
    XCTAssertEqual(results2, [1, 2, 3, 4, 5])
  }

  func test_share_with_single_consumer() async {
    let source = [1, 2, 3, 4, 5]
    let shared = source.async.share()

    var results = [Int]()
    for await value in shared {
      results.append(value)
    }

    XCTAssertEqual(results, [1, 2, 3, 4, 5])
  }

  func test_share_with_empty_source() async {
    let source = [Int]()
    let shared = source.async.share()

    var results = [Int]()
    for await value in shared {
      results.append(value)
    }

    XCTAssertEqual(results, [])
  }

  // MARK: - Buffering Policy Tests

  func test_share_with_bounded_buffering() async {
    var gated = GatedSequence([1, 2, 3, 4, 5])
    let shared = gated.share(bufferingPolicy: .bounded(2))

    let results1 = Mutex([Int]())
    let results2 = Mutex([Int]())
    let gate1 = Gate()
    let gate2 = Gate()

    let consumer1 = Task {
      var iterator = shared.makeAsyncIterator()
      gate1.open()
      await gate2.enter()
      // Consumer 1 reads first element
      if let value = await iterator.next(isolation: nil) {
        results1.withLock { $0.append(value) }
      }
      // Delay to allow consumer 2 to get ahead
      try? await Task.sleep(for: .milliseconds(10))
      // Continue reading
      while let value = await iterator.next(isolation: nil) {
        results1.withLock { $0.append(value) }
      }
    }

    let consumer2 = Task {
      var iterator = shared.makeAsyncIterator()
      gate2.open()
      await gate1.enter()
      // Consumer 2 reads all elements quickly
      while let value = await iterator.next(isolation: nil) {
        results2.withLock { $0.append(value) }
      }
    }

    // Advance the gated sequence to make elements available
    gated.advance()  // 1
    gated.advance()  // 2
    gated.advance()  // 3
    gated.advance()  // 4
    gated.advance()  // 5

    await consumer1.value
    await consumer2.value

    // Both consumers should receive all elements
    XCTAssertEqual(results1.withLock { $0 }.sorted(), [1, 2, 3, 4, 5])
    XCTAssertEqual(results2.withLock { $0 }.sorted(), [1, 2, 3, 4, 5])
  }

  func test_share_with_no_buffering() async {
    let shared = [1, 2, 3, 4, 5].async.share(bufferingPolicy: .bounded(0))

    let expectation1 = XCTestExpectation(description: "Consumer 1 finished looping")
    let expectation2 = XCTestExpectation(description: "Consumer 2 finished looping")

    let results1 = Mutex([Int]())
    let results2 = Mutex([Int]())
    let gate1 = Gate()
    let gate2 = Gate()

    let consumer1 = Task {
      var iterator = shared.makeAsyncIterator()
      gate2.open()
      await gate1.enter()
      while let value = await iterator.next(isolation: nil) {
        results1.withLock { $0.append(value) }
        // Add some delay to consumer 1
        try? await Task.sleep(for: .milliseconds(1))
      }
      expectation1.fulfill()
    }

    let consumer2 = Task {
      var iterator = shared.makeAsyncIterator()
      gate1.open()
      await gate2.enter()
      while let value = await iterator.next(isolation: nil) {
        results2.withLock { $0.append(value) }
      }
      expectation2.fulfill()
    }

    await fulfillment(of: [expectation1, expectation2], timeout: 5)

    await consumer1.value
    await consumer2.value

    // Both consumers should receive all elements
    XCTAssertEqual(results1.withLock { $0 }.sorted(), [1, 2, 3, 4, 5])
    XCTAssertEqual(results2.withLock { $0 }.sorted(), [1, 2, 3, 4, 5])
  }

  func test_share_with_no_buffering_multiple() async {
    for _ in 0..<10 {
      await test_share_with_no_buffering()
    }
  }

  func test_share_with_unbounded_buffering() async {
    let source = [1, 2, 3, 4, 5]
    let shared = source.async.share(bufferingPolicy: .unbounded)

    let results1 = Mutex([Int]())
    let results2 = Mutex([Int]())
    let gate1 = Gate()
    let gate2 = Gate()

    let consumer1 = Task {
      var iterator = shared.makeAsyncIterator()
      gate2.open()
      await gate1.enter()
      while let value = await iterator.next(isolation: nil) {
        results1.withLock { $0.append(value) }
        // Add some delay to consumer 1
        try? await Task.sleep(for: .milliseconds(1))
      }
    }

    let consumer2 = Task {
      var iterator = shared.makeAsyncIterator()
      gate1.open()
      await gate2.enter()
      while let value = await iterator.next(isolation: nil) {
        results2.withLock { $0.append(value) }
      }
    }

    await consumer1.value
    await consumer2.value

    XCTAssertEqual(results1.withLock { $0 }, [1, 2, 3, 4, 5])
    XCTAssertEqual(results2.withLock { $0 }, [1, 2, 3, 4, 5])
  }

  func test_share_with_bufferingLatest_buffering() async {
    var gated = GatedSequence([1, 2, 3, 4, 5])
    let shared = gated.share(bufferingPolicy: .bufferingLatest(2))

    let fastResults = Mutex([Int]())
    let slowResults = Mutex([Int]())
    let gate1 = Gate()
    let gate2 = Gate()

    let fastConsumer = Task.detached {
      var iterator = shared.makeAsyncIterator()
      gate2.open()
      await gate1.enter()
      while let value = await iterator.next(isolation: nil) {
        fastResults.withLock { $0.append(value) }
      }
    }

    let slowConsumer = Task.detached {
      var iterator = shared.makeAsyncIterator()
      gate1.open()
      await gate2.enter()
      // Read first element immediately
      if let value = await iterator.next(isolation: nil) {
        slowResults.withLock { $0.append(value) }
      }
      // Add significant delay to let buffer fill up and potentially overflow
      try? await Task.sleep(for: .milliseconds(50))
      // Continue reading remaining elements
      while let value = await iterator.next(isolation: nil) {
        slowResults.withLock { $0.append(value) }
      }
    }

    // Release all elements quickly to test buffer overflow behavior
    gated.advance()  // 1
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 2
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 3
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 4
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 5

    await fastConsumer.value
    await slowConsumer.value

    let slowResultsArray = slowResults.withLock { $0 }

    // Slow consumer should get the first element plus the latest elements in buffer
    // With bufferingLatest(2), when buffer overflows, older elements are discarded
    XCTAssertTrue(slowResultsArray.count >= 1, "Should have at least the first element")
    XCTAssertEqual(slowResultsArray.first, 1, "Should start with first element")

    // Due to bufferingLatest policy, the slow consumer should favor newer elements
    // It may miss some middle elements but should get the latest ones
    let receivedSet = Set(slowResultsArray)
    XCTAssertTrue(receivedSet.isSubset(of: Set([1, 2, 3, 4, 5])))

    // With bufferingLatest, we expect the slow consumer to get newer elements
    // when it finally catches up after the delay
    if slowResultsArray.count > 1 {
      let laterElements = Set(slowResultsArray.dropFirst())
      // Should have received some of the later elements (4, 5) due to bufferingLatest
      XCTAssertTrue(
        laterElements.contains(4) || laterElements.contains(5) || laterElements.contains(3),
        "BufferingLatest should favor keeping newer elements"
      )
    }
  }

  func test_share_with_bufferingOldest_buffering() async {
    var gated = GatedSequence([1, 2, 3, 4, 5])
    let shared = gated.share(bufferingPolicy: .bufferingOldest(2))

    let fastResults = Mutex([Int]())
    let slowResults = Mutex([Int]())
    let gate1 = Gate()
    let gate2 = Gate()

    let fastConsumer = Task {
      var iterator = shared.makeAsyncIterator()
      gate2.open()
      await gate1.enter()
      while let value = await iterator.next(isolation: nil) {
        fastResults.withLock { $0.append(value) }
      }
    }

    let slowConsumer = Task {
      var iterator = shared.makeAsyncIterator()
      gate1.open()
      await gate2.enter()
      // Read first element immediately
      if let value = await iterator.next(isolation: nil) {
        slowResults.withLock { $0.append(value) }
      }
      // Add significant delay to let buffer fill up and potentially overflow
      try? await Task.sleep(for: .milliseconds(50))
      // Continue reading remaining elements
      while let value = await iterator.next(isolation: nil) {
        slowResults.withLock { $0.append(value) }
      }
    }

    // Release all elements quickly to test buffer overflow behavior
    gated.advance()  // 1
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 2
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 3
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 4
    try? await Task.sleep(for: .milliseconds(5))
    gated.advance()  // 5

    await fastConsumer.value
    await slowConsumer.value

    let slowResultsArray = slowResults.withLock { $0 }

    // Slow consumer should get the first element plus the oldest elements that fit in buffer
    // With bufferingOldest(2), when buffer overflows, newer elements are ignored
    XCTAssertTrue(slowResultsArray.count >= 1, "Should have at least the first element")
    XCTAssertEqual(slowResultsArray.first, 1, "Should start with first element")

    // Due to bufferingOldest policy, the slow consumer should favor older elements
    let receivedSet = Set(slowResultsArray)
    XCTAssertTrue(receivedSet.isSubset(of: Set([1, 2, 3, 4, 5])))

    // With bufferingOldest, when the buffer is full, newer elements are ignored
    // So the slow consumer should be more likely to receive earlier elements
    if slowResultsArray.count > 1 {
      let laterElements = Array(slowResultsArray.dropFirst())
      // Should have received earlier elements due to bufferingOldest policy
      // Elements 4 and 5 are less likely to be received since they're newer
      let hasEarlierElements = laterElements.contains(2) || laterElements.contains(3)
      let hasLaterElements = laterElements.contains(4) && laterElements.contains(5)

      // BufferingOldest should favor keeping older elements when buffer is full
      // So we should be more likely to see earlier elements than later ones
      XCTAssertTrue(
        hasEarlierElements || !hasLaterElements,
        "BufferingOldest should favor keeping older elements over newer ones"
      )
    }
  }

  // MARK: - Cancellation Tests

  func test_share_cancellation_of_single_consumer() async {
    let shared = Indefinite(value: 42).async.share()

    let finished = expectation(description: "finished")
    let iterated = expectation(description: "iterated")

    let task = Task {
      var firstIteration = false
      for await _ in shared {
        if !firstIteration {
          firstIteration = true
          iterated.fulfill()
        }
      }
      finished.fulfill()
    }

    // Wait for the task to start iterating
    await fulfillment(of: [iterated], timeout: 1.0)

    // Cancel the task
    task.cancel()

    // Verify the task finishes
    await fulfillment(of: [finished], timeout: 1.0)
  }

  func test_share_cancellation_with_multiple_consumers() async {
    let shared = Indefinite(value: 42).async.share()

    let consumer1Finished = expectation(description: "consumer1Finished")
    let consumer2Finished = expectation(description: "consumer2Finished")
    let consumer1Iterated = expectation(description: "consumer1Iterated")
    let consumer2Iterated = expectation(description: "consumer2Iterated")

    let consumer1 = Task {
      var firstIteration = false
      for await _ in shared {
        if !firstIteration {
          firstIteration = true
          consumer1Iterated.fulfill()
        }
      }
      consumer1Finished.fulfill()
    }

    let consumer2 = Task {
      var firstIteration = false
      for await _ in shared {
        if !firstIteration {
          firstIteration = true
          consumer2Iterated.fulfill()
        }
      }
      consumer2Finished.fulfill()
    }

    // Wait for both consumers to start
    await fulfillment(of: [consumer1Iterated, consumer2Iterated], timeout: 1.0)

    // Cancel only consumer1
    consumer1.cancel()

    // Consumer1 should finish
    await fulfillment(of: [consumer1Finished], timeout: 1.0)

    // Consumer2 should still be running, so cancel it too
    consumer2.cancel()
    await fulfillment(of: [consumer2Finished], timeout: 1.0)
  }

  func test_share_cancellation_cancels_source_when_no_consumers() async {
    let source = Indefinite(value: 1).async
    let shared = source.share()

    let finished = expectation(description: "finished")
    let iterated = expectation(description: "iterated")

    let task = Task {
      var iterator = shared.makeAsyncIterator()
      if await iterator.next(isolation: nil) != nil {
        iterated.fulfill()
      }
      // Task will be cancelled here, so iteration should stop
      while await iterator.next(isolation: nil) != nil {
        // Continue iterating until cancelled
      }
      finished.fulfill()
    }

    await fulfillment(of: [iterated], timeout: 1.0)
    task.cancel()
    await fulfillment(of: [finished], timeout: 1.0)
  }

  // MARK: - Error Handling Tests

  func test_share_propagates_errors_to_all_consumers() async {
    let source = [1, 2, 3, 4, 5].async.map { value in
      if value == 3 {
        throw TestError.failure
      }
      return value
    }
    let shared = source.share()

    let consumer1Results = Mutex([Int]())
    let consumer2Results = Mutex([Int]())
    let consumer1Error = Mutex<Error?>(nil)
    let consumer2Error = Mutex<Error?>(nil)
    let gate1 = Gate()
    let gate2 = Gate()

    let consumer1 = Task {
      do {
        var iterator = shared.makeAsyncIterator()
        gate2.open()
        await gate1.enter()
        while let value = try await iterator.next() {
          consumer1Results.withLock { $0.append(value) }
        }
      } catch {
        consumer1Error.withLock { $0 = error }
      }
    }

    let consumer2 = Task {
      do {
        var iterator = shared.makeAsyncIterator()
        gate1.open()
        await gate2.enter()
        while let value = try await iterator.next() {
          consumer2Results.withLock { $0.append(value) }
        }
      } catch {
        consumer2Error.withLock { $0 = error }
      }
    }

    await consumer1.value
    await consumer2.value

    // Both consumers should receive the first two elements
    XCTAssertEqual(consumer1Results.withLock { $0 }, [1, 2])
    XCTAssertEqual(consumer2Results.withLock { $0 }, [1, 2])

    // Both consumers should receive the error
    XCTAssertTrue(consumer1Error.withLock { $0 is TestError })
    XCTAssertTrue(consumer2Error.withLock { $0 is TestError })
  }

  // MARK: - Timing and Race Condition Tests

  func test_share_with_late_joining_consumer() async {
    var gated = GatedSequence([1, 2, 3, 4, 5])
    let shared = gated.share(bufferingPolicy: .unbounded)

    let earlyResults = Mutex([Int]())
    let lateResults = Mutex([Int]())

    // Start early consumer
    let earlyConsumer = Task {
      var iterator = shared.makeAsyncIterator()
      while let value = await iterator.next(isolation: nil) {
        earlyResults.withLock { $0.append(value) }
      }
    }

    // Advance some elements
    gated.advance()  // 1
    gated.advance()  // 2

    // Give early consumer time to consume
    try? await Task.sleep(for: .milliseconds(10))

    // Start late consumer
    let lateConsumer = Task {
      var iterator = shared.makeAsyncIterator()
      while let value = await iterator.next(isolation: nil) {
        lateResults.withLock { $0.append(value) }
      }
    }

    // Advance remaining elements
    gated.advance()  // 3
    gated.advance()  // 4
    gated.advance()  // 5

    await earlyConsumer.value
    await lateConsumer.value

    // Early consumer gets all elements
    XCTAssertEqual(earlyResults.withLock { $0 }, [1, 2, 3, 4, 5])
    // Late consumer only gets elements from when it joined
    XCTAssertTrue(lateResults.withLock { $0.count <= 5 })
  }

  func test_share_iterator_independence() async {
    let source = [1, 2, 3, 4, 5]
    let shared = source.async.share()

    var iterator1 = shared.makeAsyncIterator()
    var iterator2 = shared.makeAsyncIterator()

    // Both iterators should independently get the same elements
    let value1a = await iterator1.next(isolation: nil)
    let value2a = await iterator2.next(isolation: nil)

    let value1b = await iterator1.next(isolation: nil)
    let value2b = await iterator2.next(isolation: nil)

    XCTAssertEqual(value1a, 1)
    XCTAssertEqual(value2a, 1)
    XCTAssertEqual(value1b, 2)
    XCTAssertEqual(value2b, 2)
  }

  // MARK: - Memory and Resource Management Tests

  func test_share_cleans_up_when_all_consumers_finish() async {
    let source = [1, 2, 3]
    let shared = source.async.share()

    var results = [Int]()
    for await value in shared {
      results.append(value)
    }

    XCTAssertEqual(results, [1, 2, 3])

    // Create a new iterator after the sequence finished
    var newIterator = shared.makeAsyncIterator()
    let value = await newIterator.next(isolation: nil)
    XCTAssertNil(value)  // Should return nil since source is exhausted
  }

  func test_share_multiple_sequential_consumers() async {
    let source = [1, 2, 3, 4, 5]
    let shared = source.async.share(bufferingPolicy: .unbounded)

    // First consumer
    var results1 = [Int]()
    for await value in shared {
      results1.append(value)
    }

    // Second consumer (starting after first finished)
    var results2 = [Int]()
    for await value in shared {
      results2.append(value)
    }

    XCTAssertEqual(results1, [1, 2, 3, 4, 5])
    XCTAssertEqual(results2, [])  // Should be empty since source is exhausted
  }

  // MARK: - Finished Base Iterator Tests

  func test_share_does_not_call_base_next_after_base_ends() async {
    for (label, policy) in Self.bufferingPolicies {
      let state = ManagedCriticalState(BaseProbeState())
      let shared = ProbeSequence(count: 3, state: state).share(bufferingPolicy: policy)

      var iterator = shared.makeAsyncIterator()
      var elements = [Int]()
      while let element = await iterator.next(isolation: nil) {
        elements.append(element)
      }
      XCTAssertEqual(elements, [1, 2, 3], label)

      // Let the iteration task settle onto its wait before asking for more
      // values. On the unfixed implementation each call below wakes that wait
      // and makes it call the finished base's next() again.
      try? await Task.sleep(for: .milliseconds(20))

      for _ in 0..<3 {
        let element = await iterator.next(isolation: nil)
        XCTAssertNil(element, label)
      }
      for _ in 0..<3 {
        var late = shared.makeAsyncIterator()
        let element = await late.next(isolation: nil)
        XCTAssertNil(element, label)
      }

      // Give a regression in the iteration loop time to ask the base again.
      try? await Task.sleep(for: .milliseconds(100))
      let probe = state.withCriticalRegion { $0 }
      XCTAssertEqual(
        probe.postEndCallCount,
        0,
        "\(label): share() called the base's next() again after it returned nil"
      )
      XCTAssertEqual(
        probe.nextCallCount,
        4,
        "\(label): share() did not call the base's next() exactly once per element and once for the end"
      )
    }
  }

  func test_share_releases_base_iterator_after_base_ends() async {
    for (label, policy) in Self.bufferingPolicies {
      let state = ManagedCriticalState(BaseProbeState())
      let shared = ProbeSequence(count: 3, state: state).share(bufferingPolicy: policy)

      var iterator = shared.makeAsyncIterator()
      var elements = [Int]()
      while let element = await iterator.next(isolation: nil) {
        elements.append(element)
      }
      XCTAssertEqual(elements, [1, 2, 3], label)

      // The base has finished, so its iterator must be released while the
      // shared sequence and the shared iterator are still alive.
      let released = await waitUntil {
        state.withCriticalRegion { $0.iteratorReleaseCount } == 1
      }
      XCTAssertTrue(released, "\(label): the finished base iterator was not released")

      // Keep the shared sequence and the iterator alive and use the iterator
      // after the end: the base must stay released and untouched.
      _ = shared
      let afterEnd = await iterator.next(isolation: nil)
      XCTAssertNil(afterEnd, label)
      try? await Task.sleep(for: .milliseconds(50))
      let probe = state.withCriticalRegion { $0 }
      XCTAssertEqual(probe.iteratorReleaseCount, 1, "\(label): the base iterator was unexpectedly recreated")
      XCTAssertEqual(probe.postEndCallCount, 0, "\(label): share() called the finished base's next() again")
    }
  }

  func test_share_slow_consumer_reads_buffered_elements_after_base_ends() async {
    let scenarios:
      [(label: String, policy: AsyncBufferSequencePolicy, count: Int, expectedFast: [Int], expectedSlow: [Int])] = [
        (".bounded(0)", .bounded(0), 5, [1, 2, 3, 4, 5], [1, 2, 3, 4, 5]),
        (".bounded(2)", .bounded(2), 1, [1], [1]),
        (".bounded(3)", .bounded(3), 2, [1, 2], [1, 2]),
        (".unbounded", .unbounded, 5, [1, 2, 3, 4, 5], [1, 2, 3, 4, 5]),
        (".bufferingOldest(2)", .bufferingOldest(2), 5, [1, 2], [1, 2]),
        (".bufferingLatest(2)", .bufferingLatest(2), 5, [1, 2], [4, 5]),
      ]

    for (label, policy, count, expectedFast, expectedSlow) in scenarios {
      let state = ManagedCriticalState(BaseProbeState())
      let shared = ProbeSequence(count: count, state: state).share(bufferingPolicy: policy)

      // Both sides exist from the start. The fast side drains the base to its
      // end before the slow side has asked for a single element.
      var fast = shared.makeAsyncIterator()
      var slow = shared.makeAsyncIterator()
      var fastElements = [Int]()
      while let element = await fast.next(isolation: nil) {
        fastElements.append(element)
      }
      XCTAssertEqual(fastElements, expectedFast, "\(label): unexpected elements for the fast consumer")

      // The base has ended. Let the iteration task settle before the slow
      // consumer catches up on the buffered elements.
      try? await Task.sleep(for: .milliseconds(20))

      var slowElements = [Int]()
      while let element = await slow.next(isolation: nil) {
        slowElements.append(element)
      }
      XCTAssertEqual(slowElements, expectedSlow, label)

      // Reading past the end keeps returning nil without touching the base.
      let afterEnd = await slow.next(isolation: nil)
      XCTAssertNil(afterEnd, label)

      try? await Task.sleep(for: .milliseconds(100))
      let probe = state.withCriticalRegion { $0 }
      XCTAssertEqual(
        probe.postEndCallCount,
        0,
        "\(label): reading the buffer woke the finished base and called its next() again"
      )
    }
  }

  func test_share_concurrent_consumers_and_post_end_calls() async {
    for (label, policy) in Self.bufferingPolicies {
      let state = ManagedCriticalState(BaseProbeState())
      let shared = ProbeSequence(count: 5, state: state).share(bufferingPolicy: policy)

      let collected = await withTaskGroup(of: [Int].self) { group in
        for _ in 0..<8 {
          group.addTask {
            var iterator = shared.makeAsyncIterator()
            var elements = [Int]()
            while let element = await iterator.next(isolation: nil) {
              elements.append(element)
            }
            return elements
          }
        }
        var all = [[Int]]()
        for await elements in group {
          all.append(elements)
        }
        return all
      }

      for elements in collected {
        XCTAssertEqual(elements, elements.sorted(), "\(label): a consumer saw elements out of order: \(elements)")
        XCTAssertEqual(Set(elements).count, elements.count, "\(label): a consumer saw a duplicate: \(elements)")
        XCTAssertTrue(
          elements.allSatisfy { (1...5).contains($0) },
          "\(label): a consumer saw an unexpected element: \(elements)"
        )
      }
      XCTAssertTrue(collected.contains { !$0.isEmpty }, "\(label): no consumer received an element")

      // The base has finished. Concurrent calls on new iterators after the
      // end must all return nil without waking the base.
      await withTaskGroup(of: Int?.self) { group in
        for _ in 0..<32 {
          group.addTask {
            var iterator = shared.makeAsyncIterator()
            return await iterator.next(isolation: nil)
          }
        }
        for await element in group {
          XCTAssertNil(element, label)
        }
      }

      try? await Task.sleep(for: .milliseconds(100))
      let probe = state.withCriticalRegion { $0 }
      XCTAssertEqual(probe.postEndCallCount, 0, "\(label): concurrent post-end calls woke the finished base")
      XCTAssertEqual(probe.nextCallCount, 6, "\(label): share() did not stop at the end of the base")
    }
  }

  /// Runs `condition` until it is true or `timeout` elapses.
  private func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: @Sendable () -> Bool
  ) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() {
        return true
      }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
  }

  private static let bufferingPolicies: [(label: String, policy: AsyncBufferSequencePolicy)] = [
    (".bounded(0)", .bounded(0)),
    (".bounded(1)", .bounded(1)),
    (".bounded(3)", .bounded(3)),
    (".unbounded", .unbounded),
    (".bufferingOldest(2)", .bufferingOldest(2)),
    (".bufferingLatest(2)", .bufferingLatest(2)),
  ]
}

// MARK: - Helper Types

private enum TestError: Error, Equatable {
  case failure
}

private struct BaseProbeState: Sendable {
  var nextCallCount = 0
  var postEndCallCount = 0
  var iteratorReleaseCount = 0
}

/// A base sequence that yields `1...count` and then `nil`. It records every
/// call to `next()` after it has already returned `nil`, and when its iterator
/// is released. `share()` creates the iterator eagerly, so a release count of
/// one means the shared iteration no longer holds the base iterator.
private struct ProbeSequence: AsyncSequence, Sendable {
  let count: Int
  let state: ManagedCriticalState<BaseProbeState>

  struct Iterator: AsyncIteratorProtocol {
    let count: Int
    let state: ManagedCriticalState<BaseProbeState>
    var current = 0
    var finished = false
    private let lifetime: IteratorLifetime

    init(count: Int, state: ManagedCriticalState<BaseProbeState>) {
      self.count = count
      self.state = state
      self.lifetime = IteratorLifetime(state: state)
    }

    mutating func next() async -> Int? {
      state.withCriticalRegion { $0.nextCallCount += 1 }
      if finished {
        state.withCriticalRegion { $0.postEndCallCount += 1 }
        return nil
      }
      if current == count {
        finished = true
        return nil
      }
      current += 1
      return current
    }
  }

  func makeAsyncIterator() -> Iterator {
    Iterator(count: count, state: state)
  }
}

private final class IteratorLifetime: Sendable {
  let state: ManagedCriticalState<BaseProbeState>

  init(state: ManagedCriticalState<BaseProbeState>) {
    self.state = state
  }

  deinit {
    state.withCriticalRegion { $0.iteratorReleaseCount += 1 }
  }
}

#endif
