import XCTest
@testable import DialPilotCore

/// AU05 auto-power-off (sleep time, command 0x42) SET protocol, live-verified
/// 2026-12-05: plaintext `01 01 42 04 <u32le seconds>`, ack `81 01 42 14 <echo>`.
/// SET acks use status 0x14 (GET responses use 0x11) — same convention as LED SET.
final class DialSleepTimeTests: XCTestCase {
    override func tearDown() {
        L10n.language = .system
        super.tearDown()
    }

    // MARK: SET plaintext / report

    func testSetPlaintextExactBytes() {
        let pt = DialPacketCodec.sleepTimeSetPlaintext(seconds: 1800)
        XCTAssertEqual(pt.count, 64)
        XCTAssertEqual(Array(pt.prefix(8)), [0x01, 0x01, 0x42, 0x04, 0x08, 0x07, 0x00, 0x00])
        XCTAssertTrue(pt.dropFirst(8).allSatisfy { $0 == 0 })

        let pt3h = DialPacketCodec.sleepTimeSetPlaintext(seconds: 10800)
        XCTAssertEqual(Array(pt3h.prefix(8)), [0x01, 0x01, 0x42, 0x04, 0x30, 0x2A, 0x00, 0x00])
    }

    func testSetReportRoundTripsThroughCodec() throws {
        let report = try DialPacketCodec.sleepTimeSetReport(seconds: 1800)
        XCTAssertEqual(report.first, DialPacketCodec.reportID)
        // 64-byte report: ID byte + 63 ciphertext bytes (codec convention).
        XCTAssertEqual(report.count, 64)
        let decrypted = try DialPacketCodec.decryptInputReport(report)
        // Only complete TEA blocks survive the 63-byte payload: 56 bytes.
        XCTAssertEqual(decrypted, Array(DialPacketCodec.sleepTimeSetPlaintext(seconds: 1800).prefix(56)))
    }

    // MARK: SET ack parser

    func testAckParserReturnsEchoedSeconds() {
        // Observed live ack for SET 1800.
        let ack: [UInt8] = [0x81, 0x01, 0x42, 0x14, 0x08, 0x07, 0x00, 0x00]
        XCTAssertEqual(DialPowerResponseParser.parseSleepSetAck(plaintext: ack), 1800)
        let ack3h: [UInt8] = [0x81, 0x01, 0x42, 0x14, 0x30, 0x2A, 0x00, 0x00]
        XCTAssertEqual(DialPowerResponseParser.parseSleepSetAck(plaintext: ack3h), 10800)
    }

    func testAckParserRejectsNonAcks() {
        // GET-style status 0x11 is not a SET ack.
        XCTAssertNil(DialPowerResponseParser.parseSleepSetAck(
            plaintext: [0x81, 0x01, 0x42, 0x11, 0x08, 0x07, 0x00, 0x00]))
        // Standby command 0x2C is a different parameter.
        XCTAssertNil(DialPowerResponseParser.parseSleepSetAck(
            plaintext: [0x81, 0x01, 0x2C, 0x14, 0x08, 0x07, 0x00, 0x00]))
        // LED group 0x0B is not power.
        XCTAssertNil(DialPowerResponseParser.parseSleepSetAck(
            plaintext: [0x81, 0x0B, 0x42, 0x14, 0x08, 0x07, 0x00, 0x00]))
        // Request-class byte, not a response.
        XCTAssertNil(DialPowerResponseParser.parseSleepSetAck(
            plaintext: [0x01, 0x01, 0x42, 0x14, 0x08, 0x07, 0x00, 0x00]))
        // Too short to carry the echo.
        XCTAssertNil(DialPowerResponseParser.parseSleepSetAck(plaintext: [0x81, 0x01, 0x42]))
        XCTAssertNil(DialPowerResponseParser.parseSleepSetAck(plaintext: []))
    }

    // MARK: Presets

    func testPresetValues() {
        XCTAssertEqual(DialSleepTimePreset.allCases.map(\.seconds),
                       [1800, 3600, 7200, 10800, 14400])
    }

    func testPresetMatching() {
        XCTAssertEqual(DialSleepTimePreset.preset(matching: 10800), .hour3)
        XCTAssertEqual(DialSleepTimePreset.preset(matching: 1800), .min30)
        XCTAssertNil(DialSleepTimePreset.preset(matching: 999))
        XCTAssertNil(DialSleepTimePreset.preset(matching: 0))
    }

    func testPresetDisplayNames() {
        L10n.language = .chinese
        XCTAssertEqual(DialSleepTimePreset.min30.displayName, "30 分钟")
        XCTAssertEqual(DialSleepTimePreset.hour3.displayName, "3 小时")
        L10n.language = .english
        XCTAssertEqual(DialSleepTimePreset.min30.displayName, "30 minutes")
        XCTAssertEqual(DialSleepTimePreset.hour3.displayName, "3 hours")
    }

    func testDisplayNameForNonPresetValues() {
        // A device value outside the presets (e.g. set via Studio) must
        // still render readably in the popup.
        L10n.language = .chinese
        XCTAssertEqual(DialSleepTimePreset.displayName(forSeconds: 10800), "3 小时")
        XCTAssertEqual(DialSleepTimePreset.displayName(forSeconds: 5400), "90 分钟")
        XCTAssertEqual(DialSleepTimePreset.displayName(forSeconds: 7200), "2 小时")
        L10n.language = .english
        XCTAssertEqual(DialSleepTimePreset.displayName(forSeconds: 5400), "90 minutes")
        XCTAssertEqual(DialSleepTimePreset.displayName(forSeconds: 3600), "1 hour")
        XCTAssertEqual(DialSleepTimePreset.displayName(forSeconds: 60), "1 minute")
    }

    // MARK: Persistence + startup reapply (owner request 2026-12-05)

    func testSleepTimeSecondsRoundTripsThroughConfig() throws {
        var config = AppConfiguration.default
        config.sleepTimeSeconds = 1800
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: data)
        XCTAssertEqual(decoded.sleepTimeSeconds, 1800)
    }

    func testOldConfigWithoutSleepTimeDecodesNil() throws {
        let json = """
        {
          "activeProfile": "a",
          "profileA": {}, "profileB": {},
          "needsHardwareSync": false, "offlineProfile": "a"
        }
        """
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: Data(json.utf8))
        XCTAssertNil(decoded.sleepTimeSeconds)
        // nil must not write the key back (keeps old files clean).
        let encoded = try JSONEncoder().encode(decoded)
        let obj = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        XCTAssertNil(obj?["sleepTimeSeconds"])
    }

    func testReapplyDecision() {
        // Never configured: nothing to restore.
        XCTAssertEqual(DialSleepTimeReapply.decide(configured: nil, deviceRead: 10800), .none)
        XCTAssertEqual(DialSleepTimeReapply.decide(configured: nil, deviceRead: nil), .none)
        // Configured but device value not read yet: wait for the GET.
        XCTAssertEqual(DialSleepTimeReapply.decide(configured: 1800, deviceRead: nil), .wait)
        // Already matches: no flash write.
        XCTAssertEqual(DialSleepTimeReapply.decide(configured: 1800, deviceRead: 1800), .none)
        // Drifted (e.g. changed in Studio): config wins, re-flash it.
        XCTAssertEqual(DialSleepTimeReapply.decide(configured: 1800, deviceRead: 10800), .write(1800))
    }
}