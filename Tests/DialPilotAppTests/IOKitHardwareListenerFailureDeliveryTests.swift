import XCTest
@testable import DialPilotApp

/// 2026-12-05 SIGSEGV (pc=0x0, __IOHIDManagerDeviceApplier): when the AU05
/// attached with a pending hardware sync, deviceMatched delivered its
/// failure handler inline on the main thread. The handler stopped the
/// listener, which nils the IOHIDManager matching callback — while IOKit
/// was still inside CFSetApplyFunction iterating the matched devices
/// (AU05 matches both the custom and the consumer-page interface). The
/// next device then called a NULL callback. Failure delivery from the
/// attach path must therefore ALWAYS be deferred, never inline.
final class IOKitHardwareListenerFailureDeliveryTests: XCTestCase {
    func testAttachFailureDeliveryNeverRunsInlineOnMain() {
        var ran = false
        IOKitHardwareListener.deliverAttachFailure { ran = true }
        XCTAssertFalse(ran, "attach failure delivery ran inline — reentrant stop() inside enumeration crashes IOKit")

        let delivered = expectation(description: "failure block delivered on main")
        DispatchQueue.main.async { delivered.fulfill() } // queued after the failure block
        wait(for: [delivered], timeout: 2)
        XCTAssertTrue(ran)
    }
}