import XCTest
@testable import DialPilotCore

/// 2026-12-05: WeChat IME gained global voice input, so the dedicated
/// "voice input (hold to talk, WeChat IME)" preset — which switched the
/// input source before holding FN — is replaced by a plain Fn key preset:
/// FN down on press, held until release, FN up on release. No IME switch.
/// Existing configs bound to "voiceInput" must migrate to fnKey, not
/// degrade to "do nothing".
final class KeyActionFnKeyTests: XCTestCase {
    func testLegacyVoiceInputDecodesAsFnKey() throws {
        let json = """
        {
          "activeProfile": "a",
          "profileA": { "topButton": "voiceInput", "middleButton": "returnKey" },
          "profileB": {}
        }
        """
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(decoded[.a][.topButton], .preset(.fnKey))
        XCTAssertEqual(decoded[.a][.middleButton], .preset(.returnKey))
    }

    func testFnKeyEncodesAsFnKey() throws {
        let encoded = try JSONEncoder().encode(ControlBinding.preset(.fnKey))
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"fnKey\"")
    }

    func testUnknownActionStillDegradesToNone() throws {
        // The legacy migration must stay narrow: only "voiceInput" maps on.
        let json = """
        {
          "activeProfile": "a",
          "profileA": { "topButton": "bogusAction" },
          "profileB": {}
        }
        """
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(decoded[.a][.topButton], .preset(.none))
    }

    func testVoiceInputRawValueNoLongerExists() {
        XCTAssertNil(KeyAction(rawValue: "voiceInput"))
        XCTAssertFalse(KeyAction.allCases.contains { $0.rawValue == "voiceInput" })
    }

    func testFnKeyIsAppOnlyAndHoldsUntilRelease() {
        // FN is a non-standard USB HID key the AU05 firmware cannot store
        // in its six offline slots; the app must hold it between down/up.
        XCTAssertTrue(KeyAction.fnKey.isAppOnly)
        XCTAssertTrue(KeyAction.fnKey.holdsSyntheticKeyUntilRelease)
        XCTAssertTrue(ControlBinding.preset(.fnKey).holdsSyntheticKey)
    }

    func testFnKeyStaysInBasicCategory() {
        XCTAssertEqual(KeyAction.fnKey.category, .basic)
    }

    func testFnKeyDisplayNameIsPlainFnWithoutWeChat() {
        let name = KeyAction.fnKey.displayName
        XCTAssertTrue(name.contains("Fn"), "display name should name the Fn key: \(name)")
        XCTAssertFalse(name.contains("WeChat"))
        XCTAssertFalse(name.contains("微信"))
        XCTAssertFalse(name.contains("语音"))
        XCTAssertFalse(name.lowercased().contains("voice"))
    }

    func testFnKeyIsUnsupportedInNativeSlots() {
        XCTAssertEqual(PresetNativeShortcutResolver.resolve(.fnKey), .unsupported)
    }
}