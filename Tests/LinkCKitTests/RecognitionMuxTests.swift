import XCTest
@testable import LinkCKit

/// The recognizer tasks of one dictation: a new one starts at each pause while the one before it still settles.
/// Whatever order their results come in, the words go out in the order they were spoken, each once.
final class RecognitionMuxTests: XCTestCase {
    private var mux = RecognitionMux()

    // MARK: - Tasks

    func testTasksAreNumberedInOrderAndTheLatestIsTheNewest() {
        XCTAssertEqual(mux.newest, 0)
        XCTAssertEqual(mux.begin(), 1)
        XCTAssertEqual(mux.begin(), 2)
        XCTAssertEqual(mux.newest, 2)
    }

    func testItWantsATaskUntilOneIsListening() {
        XCTAssertTrue(mux.needsTask, "nothing has begun")
        _ = mux.begin()
        XCTAssertFalse(mux.needsTask)
        _ = mux.final("hello", task: 1)
        XCTAssertTrue(mux.needsTask, "the newest settled and the dictation goes on")
    }

    func testANewestTaskThatSettledBehindAnOlderOneStillNeedsReplacing() {
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.final("two", task: 2)
        XCTAssertTrue(mux.needsTask, "task 2 is done, though its words wait for task 1")
    }

    func testItNeverWantsATaskOnceStopping() {
        _ = mux.begin()
        mux.stop()
        _ = mux.final("hello", task: 1)
        XCTAssertFalse(mux.needsTask)
    }

    // MARK: - What is shown

    func testTheNewestTasksPartialIsShown() {
        _ = mux.begin()
        XCTAssertEqual(mux.partial("hel", task: 1), [.partial("hel")])
        XCTAssertEqual(mux.partial("hello", task: 1), [.partial("hello")])
    }

    func testAnOlderTasksPartialIsNotShown() {
        _ = mux.begin()
        _ = mux.begin()
        XCTAssertEqual(mux.partial("stale", task: 1), [])
        XCTAssertEqual(mux.partial("fresh", task: 2), [.partial("fresh")])
    }

    func testAPartialForATaskThatIsGoneOrSettledIsIgnored() {
        _ = mux.begin()
        _ = mux.final("done", task: 1)
        XCTAssertEqual(mux.partial("late", task: 1), [])
        XCTAssertEqual(mux.partial("who", task: 9), [])
    }

    // MARK: - Finals

    func testAFinalIsReleasedAtOnce() {
        _ = mux.begin()
        XCTAssertEqual(mux.final("hello world", task: 1), [.final("hello world")])
    }

    func testFinalsAreReleasedInTaskOrderWhateverOrderTheyArriveIn() {
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.begin()
        XCTAssertEqual(mux.final("three", task: 3), [], "waits for 1 and 2")
        XCTAssertEqual(mux.final("two", task: 2), [], "waits for 1")
        XCTAssertEqual(mux.final("one", task: 1), [.final("one"), .final("two"), .final("three")])
    }

    func testEveryArrivalOrderOfFourFinalsComesOutInTaskOrderOnceEach() {
        let orders = permutations([1, 2, 3, 4])
        XCTAssertEqual(orders.count, 24)
        for order in orders {
            var mux = RecognitionMux()
            for _ in 1...4 { _ = mux.begin() }
            var out: [RecognitionMux.Output] = []
            for task in order { out += mux.final("w\(task)", task: task) }
            XCTAssertEqual(out, [.final("w1"), .final("w2"), .final("w3"), .final("w4")], "arrived as \(order)")
        }
    }

    func testAnOlderFinalDoesNotWipeTheNewerTasksPartial() {
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.partial("and then", task: 2)
        XCTAssertEqual(mux.final("hello", task: 1), [.final("hello"), .partial("and then")],
                       "the final clears what is shown, so the newer partial is shown again after it")
    }

    func testAnOlderFinalWithNothingNewerBeingHeardClearsOnly() {
        _ = mux.begin()
        _ = mux.begin()
        XCTAssertEqual(mux.final("hello", task: 1), [.final("hello")])
    }

    func testTheNewestFinalLeavesNothingToShowAgain() {
        _ = mux.begin()
        _ = mux.partial("hello", task: 1)
        XCTAssertEqual(mux.final("hello", task: 1), [.final("hello")])
    }

    func testAFinalSentTwiceOrForAnUnknownTaskIsIgnored() {
        _ = mux.begin()
        _ = mux.begin()
        XCTAssertEqual(mux.final("a", task: 1), [.final("a")])
        XCTAssertEqual(mux.final("a again", task: 1), [])
        XCTAssertEqual(mux.final("b", task: 2), [.final("b")])
        XCTAssertEqual(mux.final("nobody", task: 7), [])
    }

    // MARK: - Silence and empty finals

    func testATaskThatHeardNothingReleasesThoseBehindIt() {
        _ = mux.begin()
        _ = mux.begin()
        XCTAssertEqual(mux.final("two", task: 2), [])
        XCTAssertEqual(mux.silent(task: 1), [.final("two")])
    }

    func testAnEmptyFinalTypesNothingWhenNothingWasHeard() {
        _ = mux.begin()
        XCTAssertEqual(mux.final("", task: 1), [])
        XCTAssertEqual(mux.pending, 0)
    }

    func testAnEmptyFinalAfterWordsWereHeardKeepsTheLastPartial() {
        _ = mux.begin()
        _ = mux.partial("remember the milk", task: 1)
        XCTAssertEqual(mux.final("", task: 1), [.final("remember the milk")])
    }

    func testASilentTaskThatHadAPartialKeepsIt() {
        _ = mux.begin()
        _ = mux.partial("so far", task: 1)
        XCTAssertEqual(mux.silent(task: 1), [.final("so far")])
    }

    // MARK: - Stopping

    func testAStoppingDictationIsSettledWhenEveryTaskHasReleasedItsWords() {
        _ = mux.begin()
        _ = mux.begin()
        mux.stop()
        XCTAssertFalse(mux.isSettled)
        _ = mux.final("two", task: 2)
        XCTAssertFalse(mux.isSettled, "task 1 is still settling")
        _ = mux.final("one", task: 1)
        XCTAssertTrue(mux.isSettled)
    }

    func testADictationThatIsNotStoppingIsNeverSettled() {
        _ = mux.begin()
        _ = mux.final("one", task: 1)
        XCTAssertFalse(mux.isSettled)
    }

    // MARK: - Giving up

    func testGivingUpHandsBackEveryWordNotYetReleasedInOrder() {
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.partial("one so far", task: 1)
        _ = mux.final("two", task: 2)
        _ = mux.partial("three so far", task: 3)
        XCTAssertEqual(mux.unsettledWords, ["one so far", "two", "three so far"])
        XCTAssertEqual(mux.abandon(), ["one so far", "two", "three so far"])
        XCTAssertEqual(mux.pending, 0)
        XCTAssertEqual(mux.unsettledWords, [])
    }

    func testGivingUpSkipsTasksThatHeardNothing() {
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.partial("words", task: 2)
        XCTAssertEqual(mux.abandon(), ["words"])
    }

    func testResultsThatArriveAfterGivingUpAreIgnored() {
        _ = mux.begin()
        _ = mux.abandon()
        XCTAssertEqual(mux.final("late", task: 1), [])
        XCTAssertEqual(mux.partial("late", task: 1), [])
    }

    func testWordsAlreadyReleasedAreNotHandedBackAgain() {
        _ = mux.begin()
        _ = mux.begin()
        _ = mux.final("one", task: 1)
        _ = mux.partial("two so far", task: 2)
        XCTAssertEqual(mux.abandon(), ["two so far"])
    }

    // MARK: - Helpers

    private func permutations(_ items: [Int]) -> [[Int]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { index -> [[Int]] in
            var rest = items
            let head = rest.remove(at: index)
            return permutations(rest).map { [head] + $0 }
        }
    }
}
