import XCTest
@testable import DialPilotCore

/// The Studio handover must not depend on workspace notifications: on
/// 2026-11-23 a real Studio exit delivered no didTerminate callback and the
/// listener stayed down. These pin the observation-based diff that every
/// refreshUI now runs.
final class DialVendorPresenceTests: XCTestCase {
    func testFirstObservationIsNotATransition() {
        var presence = DialVendorPresence()
        XCTAssertEqual(presence.observe(running: true), .unchanged)
        var other = DialVendorPresence()
        XCTAssertEqual(other.observe(running: false), .unchanged)
    }

    func testExitAfterRunningIsDetected() {
        var presence = DialVendorPresence()
        _ = presence.observe(running: true)
        XCTAssertEqual(presence.observe(running: false), .exited)
    }

    func testLaunchAfterAbsentIsDetected() {
        var presence = DialVendorPresence()
        _ = presence.observe(running: false)
        XCTAssertEqual(presence.observe(running: true), .appeared)
    }

    func testStablePresenceNeverRetriggers() {
        var presence = DialVendorPresence()
        _ = presence.observe(running: true)
        for _ in 0..<5 {
            XCTAssertEqual(presence.observe(running: true), .unchanged)
        }
        XCTAssertEqual(presence.observe(running: false), .exited)
        for _ in 0..<5 {
            XCTAssertEqual(presence.observe(running: false), .unchanged)
        }
    }

    func testFullHandoverCycle() {
        var presence = DialVendorPresence()
        XCTAssertEqual(presence.observe(running: false), .unchanged) // launch, no Studio
        XCTAssertEqual(presence.observe(running: true), .appeared)   // Studio opens
        XCTAssertEqual(presence.observe(running: true), .unchanged)  // still there
        XCTAssertEqual(presence.observe(running: false), .exited)    // user quits it
        XCTAssertEqual(presence.observe(running: true), .appeared)   // opens again
        XCTAssertEqual(presence.observe(running: false), .exited)    // quits again
    }

    // MARK: - Exit recovery (2026-12-05 deadlock)
    //
    // With a pending device backup (needsHardwareSync=true), every listener
    // recovery path guarded on the flag being false, while the backup write
    // itself waited for a connected device — a circular wait that left the
    // AU05 "not connected" forever after Studio exited. The exit decision
    // must route a pending backup to the write path (which opens its own
    // HID session and starts the listener on success), not to the guarded
    // listener resume.

    func testPendingBackupRoutesToSyncNotListenerResume() {
        XCTAssertEqual(
            DialVendorPresence.exitRecovery(
                needsHardwareSync: true,
                listenerActive: false,
                hardwareSyncInProgress: false
            ),
            .completeBackupThenResume
        )
    }

    func testNoPendingBackupResumesListener() {
        XCTAssertEqual(
            DialVendorPresence.exitRecovery(
                needsHardwareSync: false,
                listenerActive: false,
                hardwareSyncInProgress: false
            ),
            .resumeListener
        )
    }

    func testInFlightSyncIsLeftAlone() {
        // Its completion handler already clears the flag and restarts the
        // listener; a second sync or resume would race it.
        for needsSync in [true, false] {
            for listener in [true, false] {
                XCTAssertEqual(
                    DialVendorPresence.exitRecovery(
                        needsHardwareSync: needsSync,
                        listenerActive: listener,
                        hardwareSyncInProgress: true
                    ),
                    .wait
                )
            }
        }
    }

    func testActiveListenerWithoutPendingBackupNeedsNoAction() {
        XCTAssertEqual(
            DialVendorPresence.exitRecovery(
                needsHardwareSync: false,
                listenerActive: true,
                hardwareSyncInProgress: false
            ),
            .wait
        )
    }

    func testPendingBackupWinsOverActiveListener() {
        // A mapping edit while online leaves the flag set; the write path
        // suspends, writes, and resumes by itself.
        XCTAssertEqual(
            DialVendorPresence.exitRecovery(
                needsHardwareSync: true,
                listenerActive: true,
                hardwareSyncInProgress: false
            ),
            .completeBackupThenResume
        )
    }
}
