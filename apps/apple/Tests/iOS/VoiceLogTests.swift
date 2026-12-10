#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The voice log flow with a fake transcriber and a deterministic fake model (#292).
    @MainActor
    final class VoiceLogTests: XCTestCase {
        private let knot = 1852.0 / 3600

        private func composer(
            _ transcript: String, state: SpeechReadiness = .ready, model: Bool = true
        ) -> (VoiceLogComposer, FakeVoiceLogTranscriber, FakeVoiceLogExtractor) {
            let transcriber = FakeVoiceLogTranscriber(state: state, transcript: transcript)
            let extractor = FakeVoiceLogExtractor(isAvailable: model)
            let fix = VoyagePosition(
                timestamp: 990, latitude: 0, longitude: 0, horizontalAccuracy: 5, speed: 3, course: 90)
            let composer = VoiceLogComposer(
                transcriber: transcriber, extractor: extractor, now: { 1_000 }, position: { fix })
            return (composer, transcriber, extractor)
        }

        private func speak(_ composer: VoiceLogComposer) async {
            await composer.holdBegan()
            await composer.holdEnded()
        }

        func testSpokenEntryFillsFieldsForReviewAndMarksThemUnconfirmed() async throws {
            let transcript = "Wind 15 knots southwest, barometer 1012, reefed the main, saw dolphins"
            let (composer, _, _) = composer(transcript)
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, transcript)
            XCTAssertEqual(entry.time, 1_000)
            XCTAssertEqual(entry.position?.timestamp, 990)
            XCTAssertEqual(try XCTUnwrap(entry.fields.windSpeed), 15 * knot, accuracy: 1e-9)
            XCTAssertEqual(entry.fields.windDirection, 225)
            XCTAssertEqual(entry.fields.barometer, 101_200)
            XCTAssertEqual(entry.fields.sails, "reefed the main")
            XCTAssertEqual(entry.text, "saw dolphins")
            XCTAssertEqual(entry.unconfirmed, [.windSpeed, .windDirection, .barometer, .sails, .note])
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertNil(composer.message)
        }

        func testAmbiguousUnitLeavesTheFieldEmptyAndKeepsTheWords() async throws {
            let (composer, _, _) = composer("Wind 15 from 220, engine on")
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertNil(entry.fields.windSpeed)
            XCTAssertNil(entry.fields.windDirection)
            XCTAssertEqual(entry.fields.engineOn, true)
            XCTAssertEqual(entry.text, "Wind 15 from 220")
            XCTAssertEqual(entry.unconfirmed, [.engine, .note])
        }

        func testWithoutAppleIntelligenceSavesTheTranscriptOnly() async throws {
            let (composer, _, _) = composer("Wind 15 knots southwest", model: false)
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, "Wind 15 knots southwest")
            XCTAssertEqual(entry.fields, VoyageLogFields())
            XCTAssertTrue(entry.unconfirmed.isEmpty)
            XCTAssertEqual(entry.text, "")
            XCTAssertNotNil(composer.message)
        }

        func testAModelErrorSavesTheTranscriptOnly() async throws {
            let (composer, _, extractor) = composer("Wind 15 knots southwest")
            extractor.fail = true
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertEqual(entry.transcript, "Wind 15 knots southwest")
            XCTAssertEqual(entry.fields, VoyageLogFields())
            XCTAssertNotNil(composer.message)
        }

        func testWithoutMicrophoneFallsBackToTyping() async throws {
            let (composer, _, _) = composer("ignored", state: .microphoneDenied)
            await speak(composer)
            let entry = try XCTUnwrap(composer.review)
            XCTAssertNil(entry.transcript)
            XCTAssertTrue(entry.isEmpty)
            XCTAssertEqual(composer.message, VoiceLogComposer.microphoneOff)
        }

        func testAskingForTheMicrophoneNeedsANewHold() async throws {
            let (composer, transcriber, _) = composer("engine off", state: .needsMicrophone)
            await speak(composer)
            XCTAssertNil(composer.review)
            XCTAssertEqual(transcriber.state, .ready)
            await speak(composer)
            XCTAssertEqual(composer.review?.fields.engineOn, false)

            let (denied, deniedTranscriber, _) = self.composer("engine off", state: .needsMicrophone)
            deniedTranscriber.microphoneGranted = false
            await speak(denied)
            XCTAssertEqual(denied.review?.transcript, nil)
            XCTAssertEqual(denied.message, VoiceLogComposer.microphoneOff)
        }

        func testMissingSpeechAssetsOfferTheDownload() async throws {
            let (composer, _, _) = composer("engine on", state: .needsDownload)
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
                let (composer, _, _) = composer("engine on", state: state)
                await speak(composer)
                XCTAssertEqual(composer.review?.isEmpty, true, "\(state)")
                XCTAssertNotNil(composer.message)
            }
            let (failing, transcriber, _) = composer("engine on")
            transcriber.failToStart = true
            await speak(failing)
            XCTAssertEqual(failing.review?.isEmpty, true)
        }

        func testSilenceSavesNothing() async {
            let (composer, _, _) = composer("   ")
            await speak(composer)
            XCTAssertNil(composer.review)
            XCTAssertEqual(composer.phase, .idle)
            XCTAssertNotNil(composer.message)
        }

        // MARK: Review form

        func testEditingOrClearingAFieldConfirmsIt() throws {
            let entry = VoyageLogExtraction.draft(
                transcript: "wind 15 knots southwest, barometer 1012",
                spans: VoyageLogSpans(
                    windSpeed: "wind 15 knots", windDirection: "southwest", barometer: "barometer 1012"),
                time: 1_000)
            var form = VoyageLogForm(entry, speedUnit: .knots, locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(form.windSpeed, "15")
            XCTAssertEqual(form.windDirection, "225")
            XCTAssertEqual(form.barometer, "1012")
            XCTAssertEqual(form.unconfirmed, [.windSpeed, .windDirection, .barometer])

            form.windSpeed = "16"
            form.clear(.barometer)
            XCTAssertEqual(form.unconfirmed, [.windDirection])
            let saved = try form.entry().get()
            XCTAssertEqual(try XCTUnwrap(saved.fields.windSpeed), 16 * knot, accuracy: 1e-9)
            XCTAssertNil(saved.fields.barometer)
            XCTAssertEqual(saved.unconfirmed, [.windDirection])
            XCTAssertEqual(saved.transcript, entry.transcript)

            form.confirmAll()
            XCTAssertTrue(try form.entry().get().unconfirmed.isEmpty)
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
