import XCTest
@testable import LinkCKit

/// A microphone-less engine: the test decides what permission says and emits the partial and final results
/// and levels itself.
@MainActor
private final class FakeDictationEngine: DictationEngine {
    var authorization: DictationAuthorization = .granted
    var authorizationFailure: Error?
    var startFailure: Error?
    /// Sent from inside `start`, before it throws `startFailure`: an engine that got as far as hearing something.
    var eventsBeforeStartFails: [DictationEvent] = []
    /// Holds `requestAuthorization()` until `answerAuthorization(_:)`, as the system's prompt does.
    var holdsAuthorization = false
    private(set) var authorizationRequests = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var handler: (@MainActor (DictationEvent) -> Void)?
    private var held: CheckedContinuation<DictationAuthorization, Never>?

    func requestAuthorization() async throws -> DictationAuthorization {
        authorizationRequests += 1
        if let authorizationFailure { throw authorizationFailure }
        guard holdsAuthorization else { return authorization }
        return await withCheckedContinuation { held = $0 }
    }

    func start(_ onEvent: @escaping @MainActor (DictationEvent) -> Void) throws {
        handler = onEvent
        for event in eventsBeforeStartFails { onEvent(event) }
        if let startFailure { throw startFailure }
        startCount += 1
    }

    func stop() { stopCount += 1 }

    func emit(_ event: DictationEvent) { handler?(event) }

    /// Waits until the controller is asking, then answers.
    func answerAuthorization(_ answer: DictationAuthorization) async {
        while held == nil { await Task.yield() }
        held?.resume(returning: answer)
        held = nil
    }
}

/// Collects what would be typed into the focused prompt.
@MainActor
private final class TypedTextSink: DictationTextSink {
    private(set) var typed: [String] = []
    private(set) var preview = ""
    /// How many segments had been typed at each submit, so a test sees it came after the words.
    private(set) var submittedAfter: [Int] = []
    var failure: Error?
    var submitFailure: Error?

    func insert(_ text: String) throws {
        if let failure { throw failure }
        typed.append(text)
    }

    func submit() throws {
        if let submitFailure { throw submitFailure }
        submittedAfter.append(typed.count)
    }

    func showPreview(_ text: String) { preview = text }
}

/// ⌥Q dictation: the toggle and Esc state machine, what gets typed and when, and every way it can fail.
@MainActor
final class DictationControllerTests: XCTestCase {
    private var engine: FakeDictationEngine!
    private var sink: TypedTextSink!
    private var errors: [String]!
    private var now: TimeInterval = 0
    /// Whether linkC has a key window when permission comes back.
    private var linkCIsKey = true
    /// Holds the key window check until `answerKeyCheck(_:)`, as a window that has not yet become key does.
    private var holdsKeyCheck = false
    private var heldKeyCheck: CheckedContinuation<Bool, Never>?
    private var controller: DictationController!

    override func setUp() async throws {
        engine = FakeDictationEngine()
        sink = TypedTextSink()
        errors = []
        now = 0
        linkCIsKey = true
        holdsKeyCheck = false
        heldKeyCheck = nil
        controller = DictationController(engine: engine, sink: sink, surface: { [unowned self] in errors.append($0) },
                                         hasKeyWindow: { [unowned self] in await keyWindow() }, clock: { [unowned self] in now })
    }

    private func keyWindow() async -> Bool {
        guard holdsKeyCheck else { return linkCIsKey }
        return await withCheckedContinuation { heldKeyCheck = $0 }
    }

    /// Waits until the controller is asking whether linkC has a key window, then answers.
    private func answerKeyCheck(_ answer: Bool) async {
        while heldKeyCheck == nil { await Task.yield() }
        heldKeyCheck?.resume(returning: answer)
        heldKeyCheck = nil
    }

    /// ⌥Q until the controller is listening.
    private func listen() async {
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .listening)
    }

    /// ⌥Q again, and the engine winding down.
    private func stopAndEnd() {
        controller.toggle()
        engine.emit(.ended)
    }

    // MARK: - Toggle and Esc

    func testAFreshControllerIsIdle() {
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.transcript, "")
        XCTAssertEqual(controller.waveform, LevelMeter().text)
    }

    func testTheFirstToggleAsksForPermissionThenListens() async {
        controller.toggle()
        XCTAssertEqual(controller.state, .requesting)
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .listening)
        XCTAssertEqual(engine.authorizationRequests, 1)
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertEqual(errors, [])
    }

    func testTogglingWhileListeningStopsTheEngineAndTheEngineEndingMakesItIdle() async {
        await listen()
        controller.toggle()
        XCTAssertEqual(controller.state, .stopping)
        XCTAssertEqual(engine.stopCount, 1)
        engine.emit(.ended)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(errors, [])
    }

    func testEscapeStopsWhileListeningAndSaysItTookTheKey() async {
        await listen()
        XCTAssertTrue(controller.escape())
        XCTAssertEqual(controller.state, .stopping)
        XCTAssertEqual(engine.stopCount, 1)
    }

    func testEscapePassesThroughInEveryOtherState() async {
        XCTAssertFalse(controller.escape(), "idle")
        XCTAssertEqual(controller.state, .idle)

        engine.holdsAuthorization = true
        controller.toggle()
        XCTAssertFalse(controller.escape(), "requesting")
        XCTAssertEqual(controller.state, .requesting)
        await engine.answerAuthorization(.granted)
        await controller.waitForStart()

        controller.toggle()
        XCTAssertFalse(controller.escape(), "stopping")
        XCTAssertEqual(controller.state, .stopping)
        XCTAssertEqual(engine.stopCount, 1)
    }

    func testStopIfListeningStopsOnlyAListeningDictation() async {
        controller.stopIfListening()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(engine.stopCount, 0)

        engine.holdsAuthorization = true
        controller.toggle()
        controller.stopIfListening()
        XCTAssertEqual(controller.state, .requesting, "the system's prompt takes the key from linkC: that must not cancel it")
        await engine.answerAuthorization(.granted)
        await controller.waitForStart()

        controller.stopIfListening()
        XCTAssertEqual(controller.state, .stopping)
        XCTAssertEqual(engine.stopCount, 1)
        controller.stopIfListening()
        XCTAssertEqual(engine.stopCount, 1)
    }

    func testTogglingWhileStoppingChangesNothing() async {
        await listen()
        controller.toggle()
        controller.toggle()
        XCTAssertEqual(controller.state, .stopping)
        XCTAssertEqual(engine.stopCount, 1)
    }

    func testTogglingWhileRequestingCancelsAndALateGrantStartsNothing() async {
        engine.holdsAuthorization = true
        controller.toggle()
        controller.toggle()
        XCTAssertEqual(controller.state, .idle)
        await engine.answerAuthorization(.granted)
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(engine.startCount, 0)
    }

    func testItCanListenAgainAfterAStop() async {
        await listen()
        stopAndEnd()
        await listen()
        XCTAssertEqual(engine.startCount, 2)
    }

    // MARK: - What is typed

    func testSpeechAppearsAtThePromptBeforeTheRecognizerFinishes() async {
        await listen()
        engine.emit(.partial("hello world"))
        engine.emit(.partial("hello world again"))
        XCTAssertEqual(sink.preview, "hello world again")
        XCTAssertTrue(sink.typed.isEmpty)
        engine.emit(.final("hello world again"))
        XCTAssertEqual(sink.preview, "")
        XCTAssertEqual(sink.typed, ["hello world again "])
    }

    func testPreviewClearsWhenTheEngineEndsOrFails() async {
        await listen()
        engine.emit(.partial("hello"))
        engine.emit(.ended)
        XCTAssertEqual(sink.preview, "")
        XCTAssertEqual(sink.typed, ["hello "])

        await listen()
        engine.emit(.partial("again"))
        engine.emit(.failed("stopped"))
        XCTAssertEqual(sink.preview, "")
        XCTAssertEqual(sink.typed, ["hello ", "again "])
    }

    func testPartialResultsAreShownButNeverTyped() async {
        await listen()
        engine.emit(.partial("hel"))
        engine.emit(.partial("hello wor"))
        XCTAssertEqual(controller.transcript, "hello wor")
        XCTAssertEqual(sink.typed, [])
    }

    func testAFinalResultIsTypedOnceAndClearsThePartial() async {
        await listen()
        engine.emit(.partial("hello wor"))
        engine.emit(.final("hello world"))
        XCTAssertEqual(sink.typed, ["hello world "])
        XCTAssertEqual(controller.transcript, "")
        stopAndEnd()
        XCTAssertEqual(sink.typed, ["hello world "], "nothing is left to flush, so stopping types nothing more")
    }

    func testStoppingFlushesTheWordsThatNeverSettled() async {
        await listen()
        engine.emit(.partial("and then"))
        controller.toggle()
        XCTAssertEqual(sink.typed, [], "the engine may still settle them: wait for it")
        engine.emit(.ended)
        XCTAssertEqual(sink.typed, ["and then "])
        XCTAssertEqual(controller.transcript, "")
    }

    func testAFinalThatArrivesWhileStoppingIsTheOnlyThingTyped() async {
        await listen()
        engine.emit(.partial("hello"))
        controller.toggle()
        engine.emit(.final("hello there"))
        engine.emit(.ended)
        XCTAssertEqual(sink.typed, ["hello there "])
    }

    func testEverySegmentEndsWithOneSpaceAndNoneStartsWithOne() async {
        await listen()
        engine.emit(.final("one"))
        engine.emit(.final("two"))
        engine.emit(.partial("three"))
        stopAndEnd()
        XCTAssertEqual(sink.typed, ["one ", "two ", "three "])
    }

    func testWhitespaceAroundASegmentIsTrimmedSoSegmentsNeverDoubleSpace() async {
        await listen()
        engine.emit(.final("  one \n"))
        engine.emit(.final(" two"))
        XCTAssertEqual(sink.typed, ["one ", "two "])
    }

    func testAnEmptyFinalTypesNothingAndTheNextSegmentStillStartsClean() async {
        await listen()
        engine.emit(.final(""))
        engine.emit(.final("   "))
        engine.emit(.final("first"))
        XCTAssertEqual(sink.typed, ["first "])
    }

    func testASecondDictationIntoTheSamePromptNeverJoinsTheWords() async {
        await listen()
        engine.emit(.final("one"))
        stopAndEnd()
        await listen()
        engine.emit(.final("again"))
        XCTAssertEqual(sink.typed, ["one ", "again "])
    }

    func testResultsAfterTheEngineEndedAreIgnored() async {
        await listen()
        stopAndEnd()
        engine.emit(.partial("late"))
        engine.emit(.final("late"))
        XCTAssertEqual(sink.typed, [])
        XCTAssertEqual(controller.transcript, "")
    }

    func testResultsWhileRequestingAreIgnored() async {
        // The engine of the dictation before still holds its handler, so a late event from it reaches the controller.
        await listen()
        stopAndEnd()
        engine.holdsAuthorization = true
        controller.toggle()
        XCTAssertEqual(controller.state, .requesting)
        engine.emit(.final("early"))
        engine.emit(.partial("early"))
        XCTAssertEqual(sink.typed, [])
        XCTAssertEqual(controller.transcript, "")
        await engine.answerAuthorization(.granted)
        await controller.waitForStart()
        XCTAssertEqual(sink.typed, [])
    }

    // MARK: - The waveform

    func testLevelsDrawTheWaveformWhileListeningAndItBlanksWhenDone() async {
        await listen()
        engine.emit(.level(1))
        XCTAssertEqual(controller.waveform.count, 20)
        XCTAssertEqual(controller.waveform.last, "█")
        now += LevelMeter.interval
        engine.emit(.level(0))
        XCTAssertEqual(controller.waveform.suffix(2), "█▁")
        stopAndEnd()
        XCTAssertEqual(controller.waveform, LevelMeter().text)
    }

    func testANewDictationStartsWithABlankWaveformAndNoWordsLeftFromAStartThatFailed() async {
        // An engine that heard something and then failed to start leaves its level and words behind.
        engine.eventsBeforeStartFails = [.level(1), .partial("leftover")]
        engine.startFailure = DictationError.engine("no microphone")
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        engine.eventsBeforeStartFails = []
        engine.startFailure = nil
        await listen()
        XCTAssertEqual(controller.waveform, LevelMeter().text)
        XCTAssertEqual(controller.transcript, "")
    }

    // MARK: - Losing the keyboard to the permission prompt

    func testNothingStartsWhenLinkCLostTheKeyWindowToThePermissionPrompt() async {
        linkCIsKey = false
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(engine.startCount, 0, "a microphone nobody can switch off is never started")
        XCTAssertEqual(errors, ["Dictation didn't start: linkC lost focus to the permission prompt. Press ⌥Q again."])
    }

    func testAKeyWindowAtThatMomentStartsAsUsual() async {
        linkCIsKey = true
        await listen()
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertEqual(errors, [])
    }

    func testItWaitsForTheKeyWindowCheckAndListensWhenAWindowTurnsUpInTime() async {
        holdsKeyCheck = true
        controller.toggle()
        while heldKeyCheck == nil { await Task.yield() }
        XCTAssertEqual(controller.state, .requesting, "still deciding: nothing is listening yet")
        XCTAssertEqual(engine.startCount, 0)
        await answerKeyCheck(true)
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .listening)
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertEqual(errors, [])
    }

    func testItGivesUpWhenNoWindowTurnsUpInTime() async {
        holdsKeyCheck = true
        controller.toggle()
        await answerKeyCheck(false)
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(engine.startCount, 0)
        XCTAssertEqual(errors, ["Dictation didn't start: linkC lost focus to the permission prompt. Press ⌥Q again."])
    }

    func testTogglingWhileItWaitsForTheKeyWindowCancelsTheStart() async {
        holdsKeyCheck = true
        controller.toggle()
        while heldKeyCheck == nil { await Task.yield() }
        controller.toggle()
        XCTAssertEqual(controller.state, .idle)
        await answerKeyCheck(true)
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(engine.startCount, 0, "a start that was cancelled while it waited must not start the microphone")
        XCTAssertEqual(errors, [])
    }

    func testADeniedPermissionIsReportedAsDeniedEvenWithoutAKeyWindow() async {
        linkCIsKey = false
        engine.authorization = .denied(.microphone)
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("Microphone"), errors.first ?? "")
    }

    // MARK: - Errors

    func testADeniedMicrophoneSaysWhichPermissionAndWhereToTurnItOn() async {
        engine.authorization = .denied(.microphone)
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(engine.startCount, 0)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("Microphone"), (errors.first ?? ""))
        XCTAssertTrue((errors.first ?? "").contains("System Settings › Privacy & Security › Microphone"), (errors.first ?? ""))
    }

    func testADeniedSpeechRecognitionSaysSo() async {
        engine.authorization = .denied(.speechRecognition)
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue((errors.first ?? "").contains("Speech Recognition"), (errors.first ?? ""))
        XCTAssertTrue((errors.first ?? "").contains("System Settings › Privacy & Security › Speech Recognition"), (errors.first ?? ""))
    }

    func testAnAuthorizationThatFailsIsSurfacedAndLeavesItIdle() async {
        engine.authorizationFailure = DictationError.engine("no Info.plist")
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("no Info.plist"), (errors.first ?? ""))
    }

    func testOnDeviceRecognitionBeingUnavailableIsSurfacedNotFallenBackFrom() async {
        engine.startFailure = DictationError.onDeviceUnavailable(locale: "fr_FR")
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("fr_FR"), (errors.first ?? ""))
        XCTAssertTrue((errors.first ?? "").contains("On-device speech recognition"), (errors.first ?? ""))
    }

    func testAnEngineThatCannotStartIsSurfacedWithItsReason() async {
        struct Broken: LocalizedError { var errorDescription: String? { "the input device vanished" } }
        engine.startFailure = Broken()
        controller.toggle()
        await controller.waitForStart()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("the input device vanished"), (errors.first ?? ""))
    }

    func testNothingFocusedSurfacesAnErrorThatKeepsTheWords() async {
        sink.failure = DictationError.noTarget
        await listen()
        engine.emit(.final("remember the milk"))
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("remember the milk"), (errors.first ?? ""))
        XCTAssertEqual(controller.state, .listening, "one lost segment does not end the dictation")
        XCTAssertEqual(controller.transcript, "")
    }

    func testAFocusedTerminalThatEndedSurfacesAnErrorThatKeepsTheWords() async {
        sink.failure = DictationError.targetEnded
        await listen()
        engine.emit(.partial("write the tests"))
        stopAndEnd()
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("write the tests"), (errors.first ?? ""))
        XCTAssertTrue((errors.first ?? "").contains("ended"), (errors.first ?? ""))
    }

    func testASegmentThatFailedToTypeLeavesNoTraceInTheNextOne() async {
        await listen()
        sink.failure = DictationError.noTarget
        engine.emit(.final("lost"))
        sink.failure = nil
        engine.emit(.final("kept"))
        XCTAssertEqual(sink.typed, ["kept "])
    }

    func testAnUnexpectedSinkFailureIsSurfacedWithTheWords() async {
        struct Odd: LocalizedError { var errorDescription: String? { "pty closed" } }
        sink.failure = Odd()
        await listen()
        engine.emit(.final("hello"))
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("pty closed"), (errors.first ?? ""))
        XCTAssertTrue((errors.first ?? "").contains("hello"), (errors.first ?? ""))
    }

    func testAnEngineFailureEndsTheDictationSurfacesItAndKeepsTheWordsHeard() async {
        await listen()
        engine.emit(.partial("half a sentence"))
        engine.emit(.failed("the microphone went away"))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(sink.typed, ["half a sentence "])
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("the microphone went away"), (errors.first ?? ""))
        XCTAssertEqual(engine.stopCount, 0, "a failed engine has already torn itself down")
    }

    func testWordsThatCouldNotBeTypedOnTopOfAnEngineFailureAreInTheLastErrorShownAndNotCalledTyped() async {
        sink.failure = DictationError.noTarget
        await listen()
        engine.emit(.partial("do not lose me"))
        engine.emit(.failed("recognizer died"))
        XCTAssertEqual(errors.count, 2)
        XCTAssertTrue((errors.first ?? "").contains("do not lose me"), (errors.first ?? ""))
        XCTAssertEqual(errors.last, "Dictation failed: recognizer died. Unsettled words: “do not lose me”.")
        XCTAssertFalse((errors.last ?? "").contains("typed"), (errors.last ?? ""))
    }

    func testUnsettledWordsAreTypedInOrderAndTheFailureSaysSo() async {
        await listen()
        engine.emit(.failed("the recognizer did not settle your last words in time", unsettled: ["one", "two so far"]))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(sink.typed, ["one ", "two so far "])
        XCTAssertEqual(errors, ["Dictation failed: the recognizer did not settle your last words in time. "
                                + "The last words were typed as heard, unsettled: “one two so far”."])
    }

    func testUnsettledWordsThatCouldNotBeTypedAreInTheFailureAndNotCalledTyped() async {
        sink.failure = DictationError.targetEnded
        await listen()
        engine.emit(.failed("recognizer died", unsettled: ["one", "two"]))
        XCTAssertEqual(sink.typed, [])
        XCTAssertEqual(errors.count, 3, "each segment says it was not typed, then the failure")
        XCTAssertTrue((errors.first ?? "").contains("one"), (errors.first ?? ""))
        XCTAssertEqual(errors.last, "Dictation failed: recognizer died. Unsettled words: “one two”.")
    }

    func testUnsettledWordsReplaceTheShownPartialSoNothingIsTypedTwice() async {
        await listen()
        engine.emit(.partial("two so far"))
        engine.emit(.failed("recognizer died", unsettled: ["one", "two so far"]))
        XCTAssertEqual(sink.typed, ["one ", "two so far "])
    }

    func testAReasonThatEndsInAFullStopIsNotGivenASecond() async {
        await listen()
        engine.emit(.failed("The operation couldn't be completed.", unsettled: ["hello"]))
        XCTAssertEqual(errors, ["Dictation failed: The operation couldn't be completed. "
                                + "The last words were typed as heard, unsettled: “hello”."])
    }

    func testAFailureWithNoWordsSaysOnlyWhatFailed() async {
        await listen()
        engine.emit(.failed("recognizer died"))
        XCTAssertEqual(errors, ["Dictation failed: recognizer died"])
    }

    func testAnEngineThatEndsOnItsOwnIsSurfacedAndStillFlushes() async {
        await listen()
        engine.emit(.partial("so far"))
        engine.emit(.ended)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(sink.typed, ["so far "])
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue((errors.first ?? "").contains("stopped"), (errors.first ?? ""))
    }

    func testAnEngineFailureWhileStoppingIsSurfacedToo() async {
        await listen()
        controller.toggle()
        engine.emit(.failed("recognizer died"))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(errors.count, 1)
    }

    // MARK: - Sending

    func testStoppingWithTheToggleSubmitsOnceAfterTheLastWords() async {
        await listen()
        engine.emit(.final("hello there"))
        engine.emit(.partial("how are"))
        controller.toggle()
        XCTAssertEqual(sink.submittedAfter, [], "nothing is sent before the engine settles")
        engine.emit(.final("how are you"))
        engine.emit(.ended)
        XCTAssertEqual(sink.typed, ["hello there ", "how are you "])
        XCTAssertEqual(sink.submittedAfter, [2])
        XCTAssertEqual(errors, [])
    }

    func testStoppingWithTheToggleSubmitsTheWordsStillBeingRevised() async {
        await listen()
        engine.emit(.partial("just this"))
        stopAndEnd()
        XCTAssertEqual(sink.typed, ["just this "])
        XCTAssertEqual(sink.submittedAfter, [1])
    }

    func testAnEmptyDictationSendsNothing() async {
        await listen()
        engine.emit(.partial("   "))
        stopAndEnd()
        XCTAssertEqual(sink.typed, [])
        XCTAssertEqual(sink.submittedAfter, [])
        XCTAssertEqual(errors, [])
    }

    func testEscapeTypesButDoesNotSubmit() async {
        await listen()
        engine.emit(.final("review me"))
        XCTAssertTrue(controller.escape())
        engine.emit(.ended)
        XCTAssertEqual(sink.typed, ["review me "])
        XCTAssertEqual(sink.submittedAfter, [])
    }

    func testStopIfListeningDoesNotSubmit() async {
        await listen()
        engine.emit(.final("not yet"))
        controller.stopIfListening()
        engine.emit(.ended)
        XCTAssertEqual(sink.typed, ["not yet "])
        XCTAssertEqual(sink.submittedAfter, [])
    }

    func testAnEngineThatStopsOnItsOwnDoesNotSubmit() async {
        await listen()
        engine.emit(.final("halfway"))
        engine.emit(.ended)
        XCTAssertEqual(sink.typed, ["halfway "])
        XCTAssertEqual(sink.submittedAfter, [])
        XCTAssertEqual(errors.count, 1)
    }

    func testAFailedEngineDoesNotSubmitEvenAfterTheToggle() async {
        await listen()
        engine.emit(.final("some words"))
        controller.toggle()
        engine.emit(.failed("no audio", unsettled: ["more"]))
        XCTAssertEqual(sink.typed, ["some words ", "more "])
        XCTAssertEqual(sink.submittedAfter, [])
        XCTAssertEqual(errors.count, 1)
    }

    func testAWordThatCouldNotBeTypedStopsTheSubmit() async {
        await listen()
        sink.failure = DictationError.targetEnded
        engine.emit(.final("lost words"))
        sink.failure = nil
        engine.emit(.final("kept words"))
        stopAndEnd()
        XCTAssertEqual(sink.typed, ["kept words "])
        XCTAssertEqual(sink.submittedAfter, [], "a message missing words is not sent")
        XCTAssertEqual(errors.count, 1)
    }

    func testAFailedSubmitIsSurfaced() async {
        await listen()
        engine.emit(.final("send me"))
        sink.submitFailure = DictationError.targetEnded
        stopAndEnd()
        XCTAssertEqual(sink.typed, ["send me "])
        XCTAssertEqual(errors, [DictationError.targetEnded.message()])
        XCTAssertEqual(controller.state, .idle)
    }

    func testTheNextDictationStartsClean() async {
        await listen()
        sink.failure = DictationError.targetEnded
        engine.emit(.final("lost"))
        sink.failure = nil
        stopAndEnd()
        await listen()
        engine.emit(.final("second try"))
        stopAndEnd()
        XCTAssertEqual(sink.typed, ["second try "])
        XCTAssertEqual(sink.submittedAfter, [1])
    }

    func testAnEmptySecondDictationDoesNotSendTheFirstOneAgain() async {
        await listen()
        engine.emit(.final("first"))
        XCTAssertTrue(controller.escape())
        engine.emit(.ended)
        await listen()
        stopAndEnd()
        XCTAssertEqual(sink.submittedAfter, [])
    }
}
