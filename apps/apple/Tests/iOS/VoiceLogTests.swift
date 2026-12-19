#if DEBUG && MADEGOOD_VOYAGES  // uses Debug-only demo fixtures
    import AVFAudio
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The voice log flow with a fake transcriber and the real grammar (#292).
    @MainActor
    final class VoiceLogTests: XCTestCase {
        private let knot = 1852.0 / 3600
        /// The safety monitor and cues of the composer `composer(_:)` made last.
        private var safety = FakeVoiceLogSafety()
        private var cues = FakeVoiceLogCues()

        private func composer(
            _ transcript: String, state: SpeechReadiness = .ready
        ) -> (VoiceLogComposer, FakeVoiceLogTranscriber) {
            let transcriber = FakeVoiceLogTranscriber(state: state, transcript: transcript)
            let fix = VoyagePosition(
                timestamp: 990, latitude: 0, longitude: 0, horizontalAccuracy: 5, speed: 3, course: 90)
            safety = FakeVoiceLogSafety()
            cues = FakeVoiceLogCues()
            let composer = VoiceLogComposer(
                transcriber: transcriber, safety: safety, cues: cues, now: { 1_000 },
                position: { fix })
            return (composer, transcriber)
        }

        private func speak(_ composer: VoiceLogComposer) async {
            await composer.holdBegan()
            await composer.holdEnded()
        }

        private func waitUntil(
            _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
        ) async {
            for _ in 0..<2_000 {
                if condition() { return }
                await Task.yield()
            }
            XCTFail("Timed out", file: file, line: line)
        }

        /// Lets pending tasks run.
        private func settle() async {
            for _ in 0..<200 { await Task.yield() }
        }

        func testSpokenEntryFillsFieldsForReviewAndMarksThemUnconfirmed() async throws {
            let transcript = "Wind 15 knots from southwest. Barometer 1012. Saw dolphins, crew fine"
            let (composer, _) = composer(transcript)
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, transcript)
            XCTAssertEqual(entry.time, 1_000)
            XCTAssertEqual(entry.position?.timestamp, 990)
            XCTAssertEqual(try XCTUnwrap(entry.fields.windSpeed), 15 * knot, accuracy: 1e-9)
            XCTAssertEqual(entry.fields.windDirection, 225)
            XCTAssertEqual(entry.fields.barometer, 101_200)
            XCTAssertNil(entry.fields.sails)
            // Nothing spoken is lost: the note starts as the transcript.
            XCTAssertEqual(entry.text, transcript)
            XCTAssertEqual(entry.unconfirmed, [.windSpeed, .windDirection, .barometer])
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertNil(composer.message)
        }

        func testAmbiguousUnitLeavesTheFieldEmptyAndKeepsTheWords() async throws {
            let (composer, _) = composer("Wind 15 from 220. Engine on")
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertNil(entry.fields.windSpeed)
            XCTAssertNil(entry.fields.windDirection)
            XCTAssertEqual(entry.fields.engineOn, true)
            XCTAssertEqual(entry.text, "Wind 15 from 220. Engine on")
            XCTAssertEqual(entry.unconfirmed, [.engine])
        }

        func testAnEntryWithoutAFixedPhraseKeepsOnlyTheTranscript() async throws {
            let (composer, _) = composer("Saw dolphins off the bow, wind about 15 knots")
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, "Saw dolphins off the bow, wind about 15 knots")
            XCTAssertEqual(entry.fields, VoyageLogFields())
            XCTAssertTrue(entry.unconfirmed.isEmpty)
            XCTAssertEqual(entry.text, "Saw dolphins off the bow, wind about 15 knots")
            XCTAssertNil(composer.message)
        }

        func testWithoutMicrophoneFallsBackToTyping() async throws {
            let (composer, _) = composer("ignored", state: .microphoneDenied)
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertNil(entry.transcript)
            XCTAssertTrue(entry.isEmpty)
            XCTAssertEqual(composer.message, VoiceLogComposer.microphoneOff)
        }

        func testAskingForTheMicrophoneNeedsANewHold() async throws {
            let (composer, transcriber) = composer("engine off", state: .needsMicrophone)
            await speak(composer)
            XCTAssertNil(composer.review)
            XCTAssertEqual(transcriber.state, .ready)
            await speak(composer)
            XCTAssertEqual(composer.review?.fields.engineOn, false)

            let (denied, deniedTranscriber) = self.composer("engine off", state: .needsMicrophone)
            deniedTranscriber.microphoneGranted = false
            await speak(denied)
            XCTAssertEqual(denied.review?.transcript, nil)
            XCTAssertEqual(denied.message, VoiceLogComposer.microphoneOff)
        }

        func testMissingSpeechAssetsOfferTheDownload() async throws {
            let (composer, _) = composer("engine on", state: .needsDownload)
            await composer.holdBegan()
            XCTAssertEqual(composer.phase, .offerDownload)
            await composer.holdEnded()
            XCTAssertNil(composer.review)
            await composer.downloadSpeech()
            XCTAssertEqual(composer.phase, .idle)
            await speak(composer)
            XCTAssertEqual(composer.review?.fields.engineOn, true)
        }

        func testUnsupportedSpeechFallsBackToTyping() async throws {
            for state in [SpeechReadiness.unsupportedLocale, .unavailable] {
                let (composer, _) = composer("engine on", state: state)
                await speak(composer)
                XCTAssertEqual(composer.review?.isEmpty, true, "\(state)")
                XCTAssertNotNil(composer.message)
            }
            let (failing, transcriber) = composer("engine on")
            transcriber.failToStart = true
            await speak(failing)
            XCTAssertEqual(failing.review?.isEmpty, true)
        }

        // MARK: Leaving, backgrounding and interruptions

        /// The screen goes away while speech is getting ready: capture never starts.
        func testCancelWhileSpeechGetsReadyNeverStartsCapture() async {
            let (composer, transcriber) = composer("engine on")
            transcriber.suspendReadiness = true
            let hold = Task { await composer.holdBegan() }
            await waitUntil { transcriber.isSuspended }
            await composer.cancel()
            transcriber.resume()
            await hold.value
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertFalse(transcriber.isCapturing)
            XCTAssertNil(composer.review)
        }

        /// VoiceOver's double-tap starts listening with no release to follow. Leaving while
        /// capture starts stops it and forgets the hold, so it can't run to the time limit.
        func testLeavingWhileCaptureStartsStopsItAndForgetsTheHold() async {
            let (composer, transcriber) = composer("engine on")
            transcriber.suspendStart = true
            composer.press(true)
            await waitUntil { transcriber.isSuspended }
            await composer.cancel()
            transcriber.resume()
            await settle()
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertFalse(transcriber.isCapturing)

            // Back on the screen, a new hold works as usual.
            transcriber.suspendStart = false
            await speak(composer)
            XCTAssertEqual(composer.review?.fields.engineOn, true)
        }

        /// An interruption (a call, another app, a route change) ends listening and keeps what
        /// was heard for the editor (#310 re-check).
        func testAnInterruptionEndsListeningAndKeepsWhatWasHeard() async throws {
            let (composer, transcriber) = composer("engine on")
            await composer.holdBegan()
            XCTAssertTrue(composer.isListening)
            transcriber.interrupt?()
            await waitUntil { composer.phase == .idle }
            XCTAssertFalse(transcriber.isCapturing)
            XCTAssertEqual(cues.holds, 0)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, "engine on")
            XCTAssertEqual(entry.fields, VoyageLogFields())
            XCTAssertEqual(composer.message, VoiceLogComposer.interruptedKeeping)
            // The finger lifts afterwards: nothing more happens.
            await composer.holdEnded()
            XCTAssertEqual(composer.review?.id, entry.id)

            // Interrupted before anything was heard: just say why.
            let (silent, silentTranscriber) = self.composer("")
            await silent.holdBegan()
            silentTranscriber.interrupt?()
            await waitUntil { silent.phase == .idle }
            XCTAssertNil(silent.review)
            XCTAssertEqual(silent.message, VoiceLogComposer.interruptedNothingHeard)
        }

        /// The anchor alarm or man overboard can take the audio before the safety watch hears
        /// of it. Whichever arrives first, what was heard is kept (#310 re-check).
        func testAnInterruptionAndASafetyEventKeepWhatWasHeardInEitherOrder() async throws {
            // The interruption first, with the safety state not yet set; the alert follows.
            let (first, firstTranscriber) = composer("Wind 15 knots from southwest")
            await first.holdBegan()
            firstTranscriber.interrupt?()
            await waitUntil { first.phase == .idle }
            let kept = try XCTUnwrap(first.review)
            XCTAssertEqual(kept.transcript, "Wind 15 knots from southwest")
            XCTAssertFalse(safety.isWatching)
            safety.trigger()
            await settle()
            XCTAssertEqual(first.review?.id, kept.id)
            XCTAssertEqual(cues.holds, 0)

            // The interruption first, with the safety state already set: it says why.
            let (second, secondTranscriber) = composer("Wind 15 knots from southwest")
            await second.holdBegan()
            safety.isActive = true
            secondTranscriber.interrupt?()
            await waitUntil { second.phase == .idle }
            XCTAssertEqual(second.review?.transcript, "Wind 15 knots from southwest")
            XCTAssertEqual(second.message, VoiceLogComposer.safetyStopped)

            // The safety event first, then the interruption.
            let (third, thirdTranscriber) = composer("Wind 15 knots from southwest")
            await third.holdBegan()
            safety.trigger()
            thirdTranscriber.interrupt?()
            await waitUntil { third.phase == .idle }
            await settle()
            let safe = try XCTUnwrap(third.review)
            XCTAssertEqual(safe.transcript, "Wind 15 knots from southwest")
            XCTAssertEqual(third.message, VoiceLogComposer.safetyStopped)
            XCTAssertFalse(thirdTranscriber.isCapturing)
            XCTAssertEqual(cues.holds, 0)
        }

        /// A transcription that fails at the end keeps what was heard so far (#310 re-check).
        func testAFailedTranscriptionKeepsWhatWasHeard() async throws {
            let (composer, transcriber) = composer("Wind 15 knots from southwest")
            await composer.holdBegan()
            transcriber.failToFinish = true
            await composer.holdEnded()
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, "Wind 15 knots from southwest")
            XCTAssertEqual(composer.message, VoiceLogComposer.transcribeFailed)
            XCTAssertEqual(cues.holds, 0)
            XCTAssertEqual(composer.phase, .idle)
        }

        /// An interruption queued by one attempt runs after the user left and held again:
        /// it must not stop the new attempt (#310 re-check).
        func testAStaleInterruptionDoesNotStopARetry() async {
            let (composer, transcriber) = composer("engine on")
            await composer.holdBegan()
            XCTAssertTrue(composer.isListening)
            transcriber.interrupt?()  // queued while the first attempt is current
            await composer.cancel()
            let cancels = transcriber.cancelCount
            transcriber.suspendReadiness = true
            let resume = Task {
                await waitUntil { transcriber.isSuspended }
                transcriber.resume()
            }
            await composer.holdBegan()  // the queued interruption runs while this one gets ready
            await resume.value
            XCTAssertTrue(composer.isListening)
            XCTAssertTrue(transcriber.isCapturing)
            XCTAssertNil(composer.message)
            XCTAssertEqual(transcriber.cancelCount, cancels)
        }

        func testLeavingWhileTranscribingSavesNothing() async {
            let (composer, transcriber) = composer("engine on")
            await composer.holdBegan()
            transcriber.suspendFinish = true
            let release = Task { await composer.holdEnded() }
            await waitUntil { transcriber.isSuspended }
            await composer.cancel()
            transcriber.resume()
            await release.value
            XCTAssertNil(composer.review)
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertEqual(cues.holds, 0)
        }

        // MARK: Safety and cues

        func testListeningCantStartDuringManOverboardOrTheAnchorAlarm() async {
            let (composer, transcriber) = composer("engine on")
            safety.isActive = true
            await speak(composer)
            XCTAssertFalse(transcriber.isCapturing)
            XCTAssertEqual(cues.begun, 0)
            XCTAssertNil(composer.review)
            XCTAssertEqual(composer.message, VoiceLogComposer.safetyActive)
        }

        func testASafetyEventEndsListeningAtOnceAndKeepsWhatWasHeard() async throws {
            let (composer, transcriber) = composer("Wind 15 knots from southwest")
            await composer.holdBegan()
            XCTAssertTrue(transcriber.isCapturing)
            XCTAssertTrue(safety.isWatching)
            safety.trigger()
            await waitUntil { composer.phase == .idle && !transcriber.isCapturing }
            XCTAssertEqual(cues.holds, 0)
            XCTAssertFalse(safety.isWatching)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, "Wind 15 knots from southwest")
            XCTAssertEqual(entry.fields, VoyageLogFields())
            XCTAssertEqual(composer.message, VoiceLogComposer.safetyStopped)
            // The finger lifts afterwards: nothing more happens.
            await composer.holdEnded()
            XCTAssertEqual(composer.review?.id, entry.id)
        }

        func testASafetyEventWhileCaptureStartsStopsIt() async {
            let (composer, transcriber) = composer("engine on")
            transcriber.suspendStart = true
            let hold = Task { await composer.holdBegan() }
            await waitUntil { transcriber.isSuspended }
            safety.trigger()
            await waitUntil { composer.phase == .idle }
            transcriber.resume()
            await hold.value
            await settle()
            XCTAssertFalse(transcriber.isCapturing)
            XCTAssertEqual(cues.holds, 0)
            XCTAssertEqual(composer.review?.isEmpty, true)
            XCTAssertEqual(composer.message, VoiceLogComposer.safetyStoppedNothingHeard)
        }

        /// The anchor alarm starts while capture gets ready, before any alert reaches the
        /// composer: the capture refuses to take the audio, and the composer says why
        /// (#310 re-check).
        func testAnAlarmWhileCaptureGetsReadyIsReportedAsSafety() async {
            let (composer, transcriber) = composer("engine on")
            transcriber.suspendStart = true
            let hold = Task { await composer.holdBegan() }
            await waitUntil { transcriber.isSuspended }
            safety.isActive = true
            transcriber.failToStart = true
            transcriber.resume()
            await hold.value
            XCTAssertFalse(transcriber.isCapturing)
            XCTAssertEqual(cues.holds, 0)
            XCTAssertFalse(safety.isWatching)
            XCTAssertEqual(composer.review?.isEmpty, true)
            XCTAssertEqual(composer.message, VoiceLogComposer.safetyStoppedNothingHeard)
        }

        func testCuesAreHeldOnlyWhileListening() async {
            let (composer, transcriber) = composer("engine on")
            await composer.holdBegan()
            XCTAssertEqual(cues.holds, 1)
            await composer.holdEnded()
            XCTAssertEqual(cues.holds, 0)
            XCTAssertEqual(composer.review?.fields.engineOn, true)

            composer.endReview()
            await composer.holdBegan()
            XCTAssertEqual(cues.holds, 1)
            await composer.cancel()
            XCTAssertEqual(cues.holds, 0)

            transcriber.failToStart = true
            await speak(composer)
            XCTAssertEqual(cues.holds, 0)
        }

        func testASafetyCueSpeakingDelaysListening() async {
            let (composer, transcriber) = composer("engine on")
            cues.speakingSafetyCue = true
            await speak(composer)
            XCTAssertFalse(transcriber.isCapturing)
            XCTAssertNil(composer.review)
            XCTAssertNotNil(composer.message)
        }

        func testCaptureUsesASupportedAudioSession() throws {
            let capture = VoiceLogAudioSession.capture
            XCTAssertTrue(capture.isSupported)
            XCTAssertEqual(capture.category, .playAndRecord)
            // Ducking other audio isn't allowed with the record category: iOS rejects it.
            XCTAssertFalse(
                VoiceLogAudioSession(category: .record, mode: .measurement, options: [.duckOthers]).isSupported)
            XCTAssertFalse(VoiceLogAudioSession(category: .playback, mode: .default, options: []).isSupported)
            XCTAssertNoThrow(try capture.apply())
        }

        func testSilenceSavesNothing() async {
            let (composer, _) = composer("   ")
            await speak(composer)
            XCTAssertNil(composer.review)
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertNotNil(composer.message)
        }

        // MARK: Review form

        func testEditingOrClearingAFieldConfirmsIt() throws {
            let entry = VoyageLogExtraction.draft(
                transcript: "Wind 15 knots from southwest. Barometer 1012", time: 1_000)
            var form = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(form.windSpeed, "15")
            XCTAssertEqual(form.windDirection, "225")
            XCTAssertEqual(form.barometer, "1012")
            XCTAssertEqual(form.unconfirmed, [.windSpeed, .windDirection, .barometer])

            form.windSpeed = "16"
            form.clear(.barometer)
            XCTAssertEqual(form.unconfirmed, [.windDirection])
            form.confirm(.windDirection)
            let saved = try form.entry().get()
            XCTAssertEqual(try XCTUnwrap(saved.fields.windSpeed), 16 * knot, accuracy: 1e-9)
            XCTAssertEqual(saved.fields.windDirection, 225)
            XCTAssertNil(saved.fields.barometer)
            XCTAssertTrue(saved.unconfirmed.isEmpty)
            XCTAssertEqual(saved.transcript, entry.transcript)
        }

        /// #122: editing a one-tap entry keeps its event, and clearing its readings still
        /// leaves an entry worth saving.
        func testEditingAOneTapEntryKeepsItsKind() throws {
            let entry = VoyageQuickLog.entry(.engineOn, at: 1_000, recent: [], log: [], barometer: nil)
            var form = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(form.kind, .engineOn)
            form.text = "Motoring through the gap"
            let saved = try form.entry().get()
            XCTAssertEqual(saved.kind, .engineOn)
            XCTAssertEqual(saved.fields.engineOn, true)
            XCTAssertEqual(saved.text, "Motoring through the gap")
            form.clear(.engine)
            form.text = ""
            XCTAssertEqual(try form.entry().get().kind, .engineOn)
        }

        /// #122 review: an Engine On entry edited to Off becomes an Engine Off entry, so its
        /// title and the engine button agree with it.
        func testEditingAnEngineEntryToTheOtherStateChangesItsKind() throws {
            let entry = VoyageQuickLog.entry(.engineOn, at: 1_000, recent: [], log: [], barometer: nil)
            var form = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            form.engineOn = false
            let saved = try form.entry().get()
            XCTAssertEqual(saved.kind, .engineOff)
            XCTAssertEqual(saved.fields.engineOn, false)
            XCTAssertFalse(VoyageQuickLog.engineRunning([saved], at: 2_000))
        }

        /// #292: readings read from speech are confirmed, edited or cleared before saving.
        func testUnconfirmedReadingsMustBeCheckedBeforeSaving() throws {
            let entry = VoyageLogExtraction.draft(
                transcript: "Wind 15 knots from southwest. Barometer 1012", time: 1_000)
            var form = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(form.entry(), .failure(.unconfirmed))
            form.confirm(.windSpeed)
            form.windDirection = "230"
            XCTAssertEqual(form.entry(), .failure(.unconfirmed))
            form.clear(.barometer)
            let saved = try form.entry().get()
            XCTAssertEqual(saved.fields.windSpeed, entry.fields.windSpeed)
            XCTAssertEqual(saved.fields.windDirection, 230)
            XCTAssertNil(saved.fields.barometer)
            XCTAssertTrue(saved.unconfirmed.isEmpty)

            var all = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            all.confirmAll()
            let confirmed = try all.entry().get()
            XCTAssertEqual(confirmed.fields, entry.fields)
            XCTAssertTrue(confirmed.unconfirmed.isEmpty)
        }

        /// Putting back the text first shown is not a change: the reading stays unconfirmed
        /// and keeps its exact stored value.
        func testPuttingBackTheShownTextKeepsAReadingUnconfirmedAndExact() throws {
            let entry = VoyageLogExtraction.draft(transcript: "wind from the north northeast", time: 1_000)
            XCTAssertEqual(entry.fields.windDirection, 22.5)
            var form = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(form.windDirection, "22")
            form.windDirection = "23"
            XCTAssertFalse(form.isUnconfirmed(.windDirection))
            form.windDirection = "2"
            form.windDirection = "22"
            XCTAssertTrue(form.isUnconfirmed(.windDirection))
            XCTAssertEqual(form.entry(), .failure(.unconfirmed))
            form.confirm(.windDirection)
            XCTAssertEqual(try form.entry().get().fields.windDirection, 22.5)
        }

        /// Clearing a reading drops the spoken value, so what is typed afterwards is the
        /// user's own, even after Confirm All; and Confirm All confirms only readings that
        /// hold spoken values now (#310 re-check).
        func testClearingAReadingDropsTheModelsValue() throws {
            let entry = VoyageLogExtraction.draft(transcript: "wind from the north northeast. engine on", time: 1_000)
            XCTAssertEqual(entry.unconfirmed, [.windDirection, .engine])
            let posix = Locale(identifier: "en_US_POSIX")

            // Clear, Confirm All, then type the shown text again: the user's 22, not 22.5.
            var cleared = VoyageLogForm(entry, speedUnit: .knots, locale: posix)
            cleared.clear(.windDirection)
            cleared.confirmAll()
            cleared.windDirection = "22"
            XCTAssertFalse(cleared.isUnconfirmed(.windDirection))
            let saved = try cleared.entry().get()
            XCTAssertEqual(saved.fields.windDirection, 22)
            XCTAssertEqual(saved.fields.engineOn, true)

            // Deleting the text by hand is clearing too.
            var deleted = VoyageLogForm(entry, speedUnit: .knots, locale: posix)
            deleted.windDirection = ""
            deleted.windDirection = "22"
            deleted.confirm(.engine)
            XCTAssertEqual(try deleted.entry().get().fields.windDirection, 22)

            // Changed, Confirm All, then put back: the spoken value again, still unconfirmed.
            var restored = VoyageLogForm(entry, speedUnit: .knots, locale: posix)
            restored.windDirection = "23"
            restored.confirmAll()
            restored.windDirection = "22"
            XCTAssertTrue(restored.isUnconfirmed(.windDirection))
            XCTAssertEqual(restored.entry(), .failure(.unconfirmed))
            restored.confirmAll()
            XCTAssertEqual(try restored.entry().get().fields.windDirection, 22.5)
        }

        /// Editing only the note keeps every stored value exactly, not as rounded for display.
        func testANoteEditLeavesEveryOtherReadingUntouched() throws {
            let fields = VoyageLogFields(
                windSpeed: 7.716_666_666_7, windDirection: 22.5, barometer: 101_234.56, sails: "Main and jib",
                reefs: 2, engineOn: true, course: 123.456, speed: 2.345_678, seaState: .moderate)
            let fix = VoyagePosition(
                timestamp: 990, latitude: 0, longitude: 0, horizontalAccuracy: 5, speed: 3, course: 90)
            let entry = VoyageLogEntry(
                time: 1_000.123_456_789, position: fix, text: "Dolphins", transcript: "dolphins", fields: fields)
            for unit in SpeedUnit.allCases {
                var form = VoyageLogForm(entry, speedUnit: unit, locale: Locale(identifier: "en_US_POSIX"))
                form.text = "Dolphins off the bow"
                let saved = try form.entry().get()
                XCTAssertEqual(saved.fields, entry.fields, "\(unit)")
                XCTAssertEqual(saved.time.bitPattern, entry.time.bitPattern, "\(unit)")
                XCTAssertEqual(saved.position, entry.position)
                XCTAssertEqual(saved.id, entry.id)
                XCTAssertEqual(saved.text, "Dolphins off the bow")
            }
            let beaufort = VoyageLogEntry(
                time: 1_000, fields: VoyageLogFields(windSpeed: VoyageLogUnits.beaufortMidpoint(5), windBeaufort: 5))
            var form = VoyageLogForm(beaufort, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            form.text = "Reefing"
            XCTAssertEqual(try form.entry().get().fields, beaufort.fields)
        }

        func testTypedEntryConvertsUnitsToSI() throws {
            var form = VoyageLogForm(
                VoyageLogEntry(time: 1_000), speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(form.entry(), .failure(.empty))
            form.text = "Anchored"
            form.windUnit = .beaufort
            form.windSpeed = "5"
            form.windDirection = "360"
            form.barometer = "1009.5"
            form.speedUnit = .kilometresPerHour
            form.speed = "18"
            form.course = "90"
            let saved = try form.entry().get()
            XCTAssertEqual(saved.fields.windBeaufort, 5)
            XCTAssertEqual(try XCTUnwrap(saved.fields.windSpeed), VoyageLogUnits.beaufortMidpoint(5), accuracy: 1e-9)
            XCTAssertEqual(saved.fields.windDirection, 0)
            XCTAssertEqual(saved.fields.barometer, 100_950)
            XCTAssertEqual(try XCTUnwrap(saved.fields.speed), 5, accuracy: 1e-9)
            XCTAssertEqual(saved.fields.course, 90)
            XCTAssertTrue(saved.unconfirmed.isEmpty)
            XCTAssertNil(saved.transcript)

            form.windSpeed = "13"
            XCTAssertEqual(form.entry(), .failure(.windSpeed))
            form.windSpeed = "5"
            form.barometer = "29.9"
            XCTAssertEqual(form.entry(), .failure(.barometer))
            form.barometer = ""
            form.course = "400"
            XCTAssertEqual(form.entry(), .failure(.course))
        }

        func testReadingsReadBackInTheUsersUnits() {
            let fields = VoyageLogFields(
                windSpeed: 15 * knot, windDirection: 225, barometer: 101_200, reefs: 1, engineOn: false)
            XCTAssertEqual(
                VoyageLogText.readings(fields, speedUnit: .knots),
                ["Wind 15.0 kn from SW (225°T)", "1012 hPa", "1 reef", "Engine off"])
            let beaufort = VoyageLogFields(windSpeed: VoyageLogUnits.beaufortMidpoint(5), windBeaufort: 5)
            XCTAssertEqual(VoyageLogText.readings(beaufort, speedUnit: .knots), ["Wind force 5 (≈18.2 kn)"])
        }

        // MARK: Permissions

        func testDebugBuildsDescribeTheMicrophoneAndSpeechUse() {
            let info = Bundle.main.infoDictionary ?? [:]
            let microphone = info["NSMicrophoneUsageDescription"] as? String
            XCTAssertTrue(microphone?.contains("voyage log entry") == true)
            XCTAssertTrue(microphone?.contains("isn’t saved") == true)
            let speech = info["NSSpeechRecognitionUsageDescription"] as? String
            XCTAssertTrue(speech?.contains("on this iPhone") == true)
        }
    }
#endif
