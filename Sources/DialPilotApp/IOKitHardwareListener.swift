import Foundation
import IOKit.hid
import Darwin
import OSLog
import DialPilotCore

enum IOKitHardwareListenerError: LocalizedError {
    case managerOpenFailed(code: IOReturn)
    case heartbeatWriteFailed(code: IOReturn)
    case offlineWriteFailed(code: IOReturn)
    case onlinePrerequisiteLost
    case invalidPowerSavingTransition
    case ledBusy
    case ledTimeout
    case ledWriteFailed(code: IOReturn)
    case sleepSetBusy
    case sleepSetTimeout
    case sleepSetMismatch
    case sleepSetWriteFailed(code: IOReturn)

    var errorDescription: String? {
        let zh = L10n.language == .chinese
        let close = zh ? "）。" : ")."
        switch self {
        case let .managerOpenFailed(code):
            return L10n.text(.errListenerOpen) + Self.hex(code) + close
        case let .heartbeatWriteFailed(code):
            return L10n.text(.errHeartbeat) + Self.hex(code) + close
        case let .offlineWriteFailed(code):
            return L10n.text(.errListenerOffline) + Self.hex(code) + close
        case .onlinePrerequisiteLost:
            return L10n.text(.errOnlineLost)
        case .invalidPowerSavingTransition:
            return L10n.text(.errPowerTransition)
        case .ledBusy:
            return L10n.text(.errLedBusy)
        case .ledTimeout:
            return L10n.text(.errLedTimeout)
        case let .ledWriteFailed(code):
            return L10n.text(.errLedWrite) + Self.hex(code) + close
        case .sleepSetBusy:
            return L10n.text(.errSleepSetBusy)
        case .sleepSetTimeout:
            return L10n.text(.errSleepSetTimeout)
        case .sleepSetMismatch:
            return L10n.text(.errSleepSetMismatch)
        case let .sleepSetWriteFailed(code):
            return L10n.text(.errSleepSetWrite) + Self.hex(code) + close
        }
    }

    private static func hex(_ code: IOReturn) -> String {
        String(format: "0x%08X", UInt32(bitPattern: code))
    }
}

/// Runs AU05's software-online protocol. The firmware suppresses its native
/// output while online reports continue. A normal stop explicitly sends the
/// offline report; firmware timeout is the crash-only fallback.
final class IOKitHardwareListener {
    private let eventHandler: (DeviceEvent, TimeInterval) -> Void
    private let powerResponseHandler: (DialPowerResponse) -> Void
    private let noticeHandler: (DialDeviceNotice) -> Void
    private let powerSavingWakeHandler: () -> Void
    private let connectionHandler: (Bool) -> Void
    /// Fires when the device stops/starts answering power queries while its
    /// USB interface stays enumerated (knob switched off).
    private let responsivenessHandler: (Bool) -> Void
    private let failureHandler: (Error) -> Void
    private let deviceRemovalHandler: () -> Void
    private let shouldRemainOnline: () -> Bool
    private var manager: IOHIDManager?
    private var inputDevice: IOHIDDevice?
    private var inputReportBuffer: UnsafeMutablePointer<UInt8>?
    private var inputReportCapacity = 0
    private var wakeDevice: IOHIDDevice?
    private var wakeReportBuffer: UnsafeMutablePointer<UInt8>?
    private var wakeReportCapacity = 0
    private var heartbeatTimer: Timer?
    private var heartbeatFailureReported = false
    private var heartbeatInFlight = false
    private var heartbeatCount: UInt64 = 0
    /// Piggyback a battery GET on every Nth heartbeat. 3 while the panel is
    /// open (~2.4 s, live feel), 30 while closed (~24 s: two silent polls
    /// then answer "powered off?" within a minute). 0 disables. The AU05 never pushes charge changes, so
    /// without this the badge only updated when the user clicked the panel.
    var powerPollEveryNHeartbeats: UInt64 = 30
    private var pendingLedAcks: [DialLedControl.Write] = []
    private var ledWriteCompletion: ((Error?) -> Void)?
    private var ledReadCompletion: ((DialLedState?, Error?) -> Void)?
    private var ledTimeoutWorkItem: DispatchWorkItem?
    private var sleepSetCompletion: ((Error?) -> Void)?
    private var sleepSetExpected: UInt32?
    private var sleepSetAwaitingReadback = false
    private var sleepSetTimeoutWorkItem: DispatchWorkItem?
    private var onlineGeneration: UInt64 = 0
    private var pressedControls: Set<InputControl> = []
    private var connected = false
    private var liveness = DialDeviceLiveness()
    private var lastPollSentAt: TimeInterval = 0
    private var isRunning = false
    private var parkedForPowerSaving = false
    private var wakeRequestDelivered = false
    private var nativeWakeReportID: UInt32?
    private let heartbeatInterval: TimeInterval
    private let startupResetDelay: TimeInterval
    private let logger = Logger(
        subsystem: "dev.lichengwu.dialpilot",
        category: "HID"
    )

    var hasAttachedDevice: Bool {
        inputDevice != nil
    }

    /// Refreshes runtime-only power information. This performs GET requests
    /// only and never changes the device's saved timers.
    func refreshPowerStatus() {
        guard !parkedForPowerSaving else { return }
        sendPowerQueriesAsynchronously()
    }

    /// Stops host-online traffic without closing either HID interface. The
    /// AU05 immediately regains its native mapping and can use its own saved
    /// standby and power-off timers.
    func enterPowerSavingMode() -> Error? {
        guard inputDevice != nil, connected, !parkedForPowerSaving else {
            return IOKitHardwareListenerError.invalidPowerSavingTransition
        }
        let error = leaveOnlineMode()
        guard error == nil else { return error }
        parkedForPowerSaving = true
        wakeRequestDelivered = false
        nativeWakeReportID = nil
        pressedControls.removeAll(keepingCapacity: true)
        logger.notice("AU05 handed back to native power saving")
        return nil
    }

    /// Re-enters host-online mode after a controller wake notice or the
    /// standard-HID fallback detects the first native input.
    func resumeFromPowerSaving() -> Error? {
        guard parkedForPowerSaving, let device = inputDevice else {
            return IOKitHardwareListenerError.invalidPowerSavingTransition
        }
        guard shouldRemainOnline() else {
            return IOKitHardwareListenerError.onlinePrerequisiteLost
        }
        if let error = enterOnlineModeSynchronously(on: device) {
            return error
        }

        parkedForPowerSaving = false
        wakeRequestDelivered = false
        nativeWakeReportID = nil
        heartbeatFailureReported = false
        onlineGeneration &+= 1
        startHeartbeat()
        refreshPowerStatus()
        logger.notice("AU05 resumed host-online mode after controller wake")
        return nil
    }

    init(
        heartbeatInterval: TimeInterval = 0.8,
        startupResetDelay: TimeInterval = 0.08,
        eventHandler: @escaping (DeviceEvent, TimeInterval) -> Void,
        powerResponseHandler: @escaping (DialPowerResponse) -> Void,
        noticeHandler: @escaping (DialDeviceNotice) -> Void,
        powerSavingWakeHandler: @escaping () -> Void,
        connectionHandler: @escaping (Bool) -> Void,
        responsivenessHandler: @escaping (Bool) -> Void,
        failureHandler: @escaping (Error) -> Void,
        deviceRemovalHandler: @escaping () -> Void,
        shouldRemainOnline: @escaping () -> Bool
    ) {
        self.heartbeatInterval = heartbeatInterval
        self.startupResetDelay = startupResetDelay
        self.eventHandler = eventHandler
        self.powerResponseHandler = powerResponseHandler
        self.noticeHandler = noticeHandler
        self.powerSavingWakeHandler = powerSavingWakeHandler
        self.connectionHandler = connectionHandler
        self.responsivenessHandler = responsivenessHandler
        self.failureHandler = failureHandler
        self.deviceRemovalHandler = deviceRemovalHandler
        self.shouldRemainOnline = shouldRemainOnline
    }

    deinit {
        _ = stop()
    }

    func start(promptForPermission: Bool) throws {
        _ = stop()
        try IOHIDListenAccess.ensure(promptForPermission: promptForPermission)

        let options = IOOptionBits(kIOHIDOptionsTypeNone)
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, options)
        let customMatching: [String: Any] = [
            kIOHIDVendorIDKey: NSNumber(value: DialHIDDescriptor.vibeKey.vendorID),
            kIOHIDProductIDKey: NSNumber(value: DialHIDDescriptor.vibeKey.productID),
            kIOHIDPrimaryUsagePageKey: NSNumber(value: DialHIDDescriptor.vibeKey.usagePage),
            kIOHIDPrimaryUsageKey: NSNumber(value: 1)
        ]
        let nativeWakeMatching: [String: Any] = [
            kIOHIDVendorIDKey: NSNumber(value: DialHIDDescriptor.vibeKey.vendorID),
            kIOHIDProductIDKey: NSNumber(value: DialHIDDescriptor.vibeKey.productID),
            kIOHIDPrimaryUsagePageKey: NSNumber(value: 0x000C),
            kIOHIDPrimaryUsageKey: NSNumber(value: 1)
        ]
        let context = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerSetDeviceMatchingMultiple(
            manager,
            [customMatching as CFDictionary, nativeWakeMatching as CFDictionary] as CFArray
        )
        IOHIDManagerRegisterDeviceMatchingCallback(manager, vibeKeyDeviceMatchingCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, vibeKeyDeviceRemovalCallback, context)
        IOHIDManagerScheduleWithRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )

        self.manager = manager
        isRunning = true
        let result = IOHIDManagerOpen(manager, options)
        guard result == kIOReturnSuccess else {
            isRunning = false
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.commonModes.rawValue
            )
            self.manager = nil
            throw IOKitHardwareListenerError.managerOpenFailed(code: result)
        }
    }

    @discardableResult
    func stop() -> Error? {
        isRunning = false
        if sleepSetCompletion != nil {
            finishSleepSet(error: IOKitHardwareListenerError.onlinePrerequisiteLost)
        }
        let offlineError = leaveOnlineMode()
        guard let manager else {
            detachInputDevice()
            detachWakeDevice()
            setConnected(false)
            parkedForPowerSaving = false
            wakeRequestDelivered = false
            nativeWakeReportID = nil
            return offlineError
        }

        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        detachInputDevice()
        detachWakeDevice()
        IOHIDManagerUnscheduleFromRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
        parkedForPowerSaving = false
        wakeRequestDelivered = false
        nativeWakeReportID = nil
        setConnected(false)
        return offlineError
    }

    fileprivate func receive(
        result: IOReturn,
        reportID: UInt32,
        report: UnsafeMutablePointer<UInt8>,
        reportLength: CFIndex
    ) {
        guard result == kIOReturnSuccess, reportLength > 0 else { return }
        let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))

        if let notice = DialDeviceNoticeParser.parse(reportID: reportID, report: bytes) {
            logger.notice(
                "AU05 notice: \(String(describing: notice), privacy: .public) powerSaving=\(self.parkedForPowerSaving, privacy: .public)"
            )
            deliverOnMain { [noticeHandler] in
                noticeHandler(notice)
            }
            return
        }

        if let powerResponse = DialPowerResponseParser.parse(
            reportID: reportID,
            report: bytes
        ) {
            noteReplyReceived()
            if sleepSetAwaitingReadback, case let .sleepTime(seconds) = powerResponse {
                deliverOnMain { [weak self] in
                    guard let self, self.sleepSetAwaitingReadback else { return }
                    self.finishSleepSet(
                        error: seconds == self.sleepSetExpected
                            ? nil
                            : IOKitHardwareListenerError.sleepSetMismatch
                    )
                }
            }
            deliverOnMain { [powerResponseHandler] in
                powerResponseHandler(powerResponse)
            }
            return
        }
        // Sleep-time SET ack (81 01 42 14 <echo>) only matters while a write
        // is in flight; decrypt lazily to keep the key path cheap.
        if sleepSetCompletion != nil, !sleepSetAwaitingReadback,
           let plaintext = try? DialPacketCodec.decryptInputReport(bytes),
           let echo = DialPowerResponseParser.parseSleepSetAck(plaintext: plaintext) {
            deliverOnMain { [weak self] in
                self?.handleSleepSetAck(echo: echo)
            }
            return
        }

        // Lighting responses (81 0b 88 11/14) only matter while a LED
        // operation is in flight; decrypt lazily to keep the key path cheap.
        if (ledReadCompletion != nil || ledWriteCompletion != nil),
           let plaintext = try? DialPacketCodec.decryptInputReport(bytes),
           plaintext.count >= 4,
           plaintext[0] == 0x81,
           plaintext[1] == DialLedControl.commandGroup,
           plaintext[2] == DialLedControl.commandID {
            deliverOnMain { [weak self] in
                self?.handleLedResponse(plaintext: plaintext)
            }
            return
        }

        guard !parkedForPowerSaving else {
            return
        }

        guard let event = RawDeviceEventParser.parse(reportID: reportID, report: bytes),
              let event = deduplicated(event) else {
            return
        }

        // A real gesture also proves the knob is awake, even if the power
        // replies are still in flight.
        noteReplyReceived()
        logger.notice("Raw AU05 event: \(String(describing: event), privacy: .public)")
        let timestamp = HIDMonotonicClock.now
        deliverOnMain { [eventHandler] in
            eventHandler(event, timestamp)
        }
    }

    fileprivate func deviceMatched(_ device: IOHIDDevice) {
        guard isRunning else { return }
        if primaryUsagePage(for: device) == 0x000C {
            attachWakeDevice(device)
            return
        }

        guard inputDevice == nil else { return }
        attachInputDevice(device)
        DebugLog.log("listener: input device attached")
        resetLiveness()

        guard shouldRemainOnline() else {
            Self.deliverAttachFailure { [failureHandler] in
                failureHandler(IOKitHardwareListenerError.onlinePrerequisiteLost)
            }
            return
        }

        // A host reboot can interrupt the previous process before it sends the
        // offline packet. Always establish a clean native baseline before a
        // fresh app session enters online mode. This does not rewrite any of
        // the six shortcuts stored in device flash.
        if let error = enterOnlineModeSynchronously(on: device, resetFirst: true) {
            DebugLog.log("listener: enterOnlineMode FAILED: \(error.localizedDescription)")
            Self.deliverAttachFailure { [failureHandler] in failureHandler(error) }
            return
        }

        heartbeatFailureReported = false
        parkedForPowerSaving = false
        wakeRequestDelivered = false
        nativeWakeReportID = nil
        onlineGeneration &+= 1
        startHeartbeat()
        setConnected(true)
        refreshPowerStatus()
        logger.notice("AU05 software-online mode active")
    }

    fileprivate func deviceRemoved(_ device: IOHIDDevice) {
        if let wakeDevice, CFEqual(wakeDevice, device) {
            detachWakeDevice()
            return
        }

        guard let inputDevice, CFEqual(inputDevice, device) else { return }
        invalidateHeartbeatTimer()
        parkedForPowerSaving = false
        wakeRequestDelivered = false
        nativeWakeReportID = nil
        detachInputDevice()
        deliverOnMain { [weak self] in
            guard let self else { return }
            self.deviceRemovalHandler()
        }
    }

    private func attachInputDevice(_ device: IOHIDDevice) {
        pressedControls.removeAll(keepingCapacity: true)
        let capacity = maxInputReportSize(for: device)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            capacity,
            vibeKeyInputReportCallback,
            context
        )

        inputDevice = device
        inputReportBuffer = buffer
        inputReportCapacity = capacity
    }

    private func attachWakeDevice(_ device: IOHIDDevice) {
        guard wakeDevice == nil else { return }
        let capacity = maxInputReportSize(for: device)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            capacity,
            vibeKeyNativeWakeInputReportCallback,
            context
        )
        wakeDevice = device
        wakeReportBuffer = buffer
        wakeReportCapacity = capacity
    }

    private func detachInputDevice() {
        guard let device = inputDevice,
              let buffer = inputReportBuffer else {
            inputDevice = nil
            inputReportBuffer = nil
            inputReportCapacity = 0
            setConnected(false)
            return
        }

        let capacity = inputReportCapacity
        IOHIDDeviceRegisterInputReportCallback(device, buffer, capacity, nil, nil)
        buffer.deinitialize(count: capacity)
        buffer.deallocate()
        inputDevice = nil
        inputReportBuffer = nil
        inputReportCapacity = 0
        pressedControls.removeAll(keepingCapacity: true)
        setConnected(false)
        resetLiveness()
    }

    private func detachWakeDevice() {
        guard let device = wakeDevice,
              let buffer = wakeReportBuffer else {
            wakeDevice = nil
            wakeReportBuffer = nil
            wakeReportCapacity = 0
            return
        }

        let capacity = wakeReportCapacity
        IOHIDDeviceRegisterInputReportCallback(device, buffer, capacity, nil, nil)
        buffer.deinitialize(count: capacity)
        buffer.deallocate()
        wakeDevice = nil
        wakeReportBuffer = nil
        wakeReportCapacity = 0
    }

    fileprivate func receiveNativeWake(
        result: IOReturn,
        reportID: UInt32,
        report: UnsafeMutablePointer<UInt8>,
        reportLength: CFIndex
    ) {
        guard result == kIOReturnSuccess, reportLength > 0 else { return }
        var bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
        if reportID != 0, bytes.first == UInt8(truncatingIfNeeded: reportID) {
            bytes.removeFirst()
        }
        guard parkedForPowerSaving, !wakeRequestDelivered else { return }

        let isNeutral = !bytes.contains(where: { $0 != 0 })
        if !isNeutral {
            if nativeWakeReportID == nil {
                nativeWakeReportID = reportID
                logger.notice("Native wake press began id=\(reportID, privacy: .public)")
            }
            return
        }

        // Wait until the same native report becomes neutral. This lets the
        // device finish the complete first shortcut, including key-up, before
        // host-online mode suppresses native output again.
        guard nativeWakeReportID == reportID else { return }
        nativeWakeReportID = nil
        logger.notice("Native wake press completed id=\(reportID, privacy: .public)")
        requestWakeFromPowerSavingIfNeeded()
    }

    private func requestWakeFromPowerSavingIfNeeded() {
        guard parkedForPowerSaving, !wakeRequestDelivered else { return }
        wakeRequestDelivered = true
        deliverOnMain { [powerSavingWakeHandler] in powerSavingWakeHandler() }
    }

    private func deduplicated(_ event: DeviceEvent) -> DeviceEvent? {
        guard case let .key(control, phase) = event,
              control != .knobLeft,
              control != .knobRight else {
            return event
        }

        switch phase {
        case .down:
            return pressedControls.insert(control).inserted ? event : nil
        case .up:
            return pressedControls.remove(control) != nil ? event : nil
        }
    }

    private func startHeartbeat() {
        invalidateHeartbeatTimer()
        // Keep this on the main run loop deliberately. If the UI thread hangs,
        // heartbeats stop and the AU05 firmware can fall back to native keys.
        let timer = Timer(timeInterval: heartbeatInterval, repeats: true) { [weak self] _ in
            self?.sendHeartbeatAsynchronously()
        }
        heartbeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func invalidateHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        heartbeatInFlight = false
        onlineGeneration &+= 1
    }

    // MARK: - LED lighting (0x0B/0x88)

    /// Reads the full four-LED state. Completion runs on the main queue.
    /// Only one LED operation may be in flight at a time.
    func readLedState(completion: @escaping (DialLedState?, Error?) -> Void) {
        guard let device = inputDevice, connected, !parkedForPowerSaving else {
            deliverOnMain { completion(nil, IOKitHardwareListenerError.onlinePrerequisiteLost) }
            return
        }
        guard ledReadCompletion == nil, ledWriteCompletion == nil else {
            deliverOnMain { completion(nil, IOKitHardwareListenerError.ledBusy) }
            return
        }
        guard let report = try? DialLedControl.readReport() else {
            deliverOnMain { completion(nil, IOKitHardwareListenerError.ledWriteFailed(code: kIOReturnError)) }
            return
        }
        ledReadCompletion = completion
        armLedTimeout()
        HIDOutputSerialQueue.queue.async { [logger] in
            let result = Self.write(report: report, to: device)
            guard result == kIOReturnSuccess else {
                logger.error("AU05 LED GET write failed: \(String(format: "0x%08X", UInt32(bitPattern: result)), privacy: .public)")
                return
            }
        }
    }

    /// Applies the desired lighting state as an ordered full-payload write
    /// sequence, waiting for each ACK before sending the next frame.
    /// Completion runs on the main queue.
    /// - Parameter force: when true, an empty diff still re-sends the
    ///   activation fields (workTime + workType per host LED) because the
    ///   firmware only renders on a *new* write (docs/protocol.md).
    func applyLedState(
        _ desired: DialLedState,
        expected: DialLedState,
        force: Bool = false,
        completion: @escaping (Error?) -> Void
    ) {
        guard let device = inputDevice, connected, !parkedForPowerSaving else {
            deliverOnMain { completion(IOKitHardwareListenerError.onlinePrerequisiteLost) }
            return
        }
        guard ledReadCompletion == nil, ledWriteCompletion == nil else {
            deliverOnMain { completion(IOKitHardwareListenerError.ledBusy) }
            return
        }
        var writes: [DialLedControl.Write]
        do {
            writes = try DialLedControl.writes(desired: desired, expected: expected)
        } catch {
            deliverOnMain { completion(error) }
            return
        }
        if writes.isEmpty, force {
            // Re-trigger rendering: workTime first, workType last (activation).
            for led in 1...3 {
                writes.append(DialLedControl.Write(
                    mask: DialLedControl.FieldMask.workTime,
                    focus: UInt8(led), state: desired
                ))
            }
            if desired.mode != expected.mode {
                writes.insert(DialLedControl.Write(
                    mask: DialLedControl.FieldMask.mode, focus: 0, state: desired
                ), at: 0)
            }
            for led in 1...3 {
                writes.append(DialLedControl.Write(
                    mask: DialLedControl.FieldMask.workType,
                    focus: UInt8(led), state: desired
                ))
            }
        }
        guard !writes.isEmpty else {
            deliverOnMain { completion(nil) }
            return
        }
        ledWriteCompletion = completion
        pendingLedAcks = writes
        sendNextPendingLedWrite(on: device)
    }

    private func sendNextPendingLedWrite(on device: IOHIDDevice) {
        guard let next = pendingLedAcks.first else {
            finishLedWrite(error: nil)
            return
        }
        guard let report = try? DialLedControl.setReport(
            mask: next.mask, focus: next.focus, state: next.state
        ) else {
            finishLedWrite(error: IOKitHardwareListenerError.ledWriteFailed(code: kIOReturnError))
            return
        }
        armLedTimeout()
        HIDOutputSerialQueue.queue.async { [weak self, logger] in
            let result = Self.write(report: report, to: device)
            guard result == kIOReturnSuccess else {
                logger.error("AU05 LED SET write failed: \(String(format: "0x%08X", UInt32(bitPattern: result)), privacy: .public)")
                self?.deliverOnMain {
                    self?.finishLedWrite(
                        error: IOKitHardwareListenerError.ledWriteFailed(code: result)
                    )
                }
                return
            }
        }
    }

    private func armLedTimeout() {
        ledTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.ledReadCompletion != nil {
                let completion = self.ledReadCompletion
                self.ledReadCompletion = nil
                completion?(nil, IOKitHardwareListenerError.ledTimeout)
            }
            if self.ledWriteCompletion != nil {
                self.finishLedWrite(error: IOKitHardwareListenerError.ledTimeout)
            }
        }
        ledTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: workItem)
    }

    private func finishLedWrite(error: Error?) {
        ledTimeoutWorkItem?.cancel()
        ledTimeoutWorkItem = nil
        pendingLedAcks.removeAll()
        let completion = ledWriteCompletion
        ledWriteCompletion = nil
        completion?(error)
    }

    // MARK: - Auto power-off delay (0x01/0x42 SET)

    /// Writes the sleep/power-off delay and verifies it: SET ack (status
    /// 0x14 + echoed value) followed by a GET readback. Only possible in a
    /// host-online session with the device awake — the firmware does not
    /// answer power commands in native mode or standby (live-verified
    /// 2026-12-05).
    func setSleepTime(seconds: UInt32, completion: @escaping (Error?) -> Void) {
        guard let device = inputDevice, connected, !parkedForPowerSaving else {
            deliverOnMain { completion(IOKitHardwareListenerError.onlinePrerequisiteLost) }
            return
        }
        guard sleepSetCompletion == nil else {
            deliverOnMain { completion(IOKitHardwareListenerError.sleepSetBusy) }
            return
        }
        guard let report = try? DialPacketCodec.sleepTimeSetReport(seconds: seconds) else {
            deliverOnMain { completion(IOKitHardwareListenerError.sleepSetWriteFailed(code: kIOReturnError)) }
            return
        }
        sleepSetCompletion = completion
        sleepSetExpected = seconds
        sleepSetAwaitingReadback = false
        armSleepSetTimeout()
        HIDOutputSerialQueue.queue.async { [weak self, logger] in
            let result = Self.write(report: report, to: device)
            guard result == kIOReturnSuccess else {
                logger.error("AU05 sleep-time SET write failed: \(String(format: "0x%08X", UInt32(bitPattern: result)), privacy: .public)")
                self?.deliverOnMain {
                    self?.finishSleepSet(error: IOKitHardwareListenerError.sleepSetWriteFailed(code: result))
                }
                return
            }
        }
    }

    private func armSleepSetTimeout() {
        sleepSetTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.sleepSetCompletion != nil else { return }
            self.finishSleepSet(error: IOKitHardwareListenerError.sleepSetTimeout)
        }
        sleepSetTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: workItem)
    }

    private func finishSleepSet(error: Error?) {
        sleepSetTimeoutWorkItem?.cancel()
        sleepSetTimeoutWorkItem = nil
        sleepSetExpected = nil
        sleepSetAwaitingReadback = false
        let completion = sleepSetCompletion
        sleepSetCompletion = nil
        completion?(error)
    }

    /// Called from receive() when a decrypted frame is a sleep-time SET ack.
    private func handleSleepSetAck(echo: UInt32) {
        guard sleepSetCompletion != nil, !sleepSetAwaitingReadback else { return }
        guard echo == sleepSetExpected else {
            finishSleepSet(error: IOKitHardwareListenerError.sleepSetMismatch)
            return
        }
        sleepSetAwaitingReadback = true
        armSleepSetTimeout()
        guard let device = inputDevice,
              let query = try? DialPacketCodec.powerQueryReport(.sleepTime) else {
            finishSleepSet(error: IOKitHardwareListenerError.onlinePrerequisiteLost)
            return
        }
        HIDOutputSerialQueue.queue.async { [weak self, logger] in
            let result = Self.write(report: query, to: device)
            guard result == kIOReturnSuccess else {
                logger.error("AU05 sleep-time readback query failed: \(String(format: "0x%08X", UInt32(bitPattern: result)), privacy: .public)")
                self?.deliverOnMain {
                    self?.finishSleepSet(error: IOKitHardwareListenerError.sleepSetWriteFailed(code: result))
                }
                return
            }
        }
    }

    /// Called from receive() when a decrypted frame matches the lighting group.
    fileprivate func handleLedResponse(plaintext: [UInt8]) {
        if let completion = ledReadCompletion,
           let state = DialLedControl.parseState(fromPlaintext: plaintext) {
            ledTimeoutWorkItem?.cancel()
            ledTimeoutWorkItem = nil
            ledReadCompletion = nil
            completion(state, nil)
            return
        }
        guard ledWriteCompletion != nil, let expected = pendingLedAcks.first else { return }
        guard DialLedControl.isWriteAck(plaintext: plaintext, for: expected) else { return }
        pendingLedAcks.removeFirst()
        guard let device = inputDevice else {
            finishLedWrite(error: IOKitHardwareListenerError.onlinePrerequisiteLost)
            return
        }
        sendNextPendingLedWrite(on: device)
    }

    private func sendPowerQueriesAsynchronously() {
        guard let device = inputDevice else { return }
        notePollSent()
        let reports = DialPowerQuery.allCases.compactMap {
            try? DialPacketCodec.powerQueryReport($0)
        }
        guard reports.count == DialPowerQuery.allCases.count else { return }

        HIDOutputSerialQueue.queue.async { [logger] in
            for report in reports {
                let result = Self.write(report: report, to: device)
                guard result == kIOReturnSuccess else {
                    logger.error(
                        "AU05 power query failed: \(String(format: "0x%08X", UInt32(bitPattern: result)), privacy: .public)"
                    )
                    return
                }
            }
        }
    }

    private func enterOnlineModeSynchronously(
        on device: IOHIDDevice,
        resetFirst: Bool = false
    ) -> Error? {
        let offlineReport: [UInt8]?
        if resetFirst {
            guard let report = try? DialPacketCodec.softwareOnlineReport(false) else {
                return IOKitHardwareListenerError.offlineWriteFailed(code: kIOReturnError)
            }
            offlineReport = report
        } else {
            offlineReport = nil
        }

        guard let onlineReport = try? DialPacketCodec.softwareOnlineReport(true),
              let heartbeatReport = try? DialPacketCodec.heartbeatReport() else {
            return IOKitHardwareListenerError.heartbeatWriteFailed(code: kIOReturnError)
        }

        return HIDOutputSerialQueue.queue.sync {
            if let offlineReport {
                let offlineResult = Self.write(report: offlineReport, to: device)
                guard offlineResult == kIOReturnSuccess else {
                    return IOKitHardwareListenerError.offlineWriteFailed(code: offlineResult)
                }
                logger.notice("AU05 startup reset to native mode")
                Thread.sleep(forTimeInterval: startupResetDelay)
            }

            let onlineResult = Self.write(report: onlineReport, to: device)
            guard onlineResult == kIOReturnSuccess else {
                return IOKitHardwareListenerError.heartbeatWriteFailed(code: onlineResult)
            }
            let heartbeatResult = Self.write(report: heartbeatReport, to: device)
            guard heartbeatResult != kIOReturnSuccess else { return nil }

            guard let offlineReport = try? DialPacketCodec.softwareOnlineReport(false) else {
                return IOKitHardwareListenerError.heartbeatWriteFailed(code: heartbeatResult)
            }
            let offlineResult = Self.write(report: offlineReport, to: device)
            guard offlineResult == kIOReturnSuccess else {
                return IOKitHardwareListenerError.offlineWriteFailed(code: offlineResult)
            }
            return IOKitHardwareListenerError.heartbeatWriteFailed(code: heartbeatResult)
        }
    }

    private func leaveOnlineMode() -> Error? {
        invalidateHeartbeatTimer()
        guard let device = inputDevice,
              let offlineReport = try? DialPacketCodec.softwareOnlineReport(false) else {
            return nil
        }

        // A serial barrier prevents a queued heartbeat from being sent after offline.
        let result = HIDOutputSerialQueue.queue.sync {
            Self.write(report: offlineReport, to: device)
        }
        guard result != kIOReturnSuccess else { return nil }
        logger.error(
            "AU05 offline report failed: \(String(format: "0x%08X", UInt32(bitPattern: result)), privacy: .public)"
        )
        return IOKitHardwareListenerError.offlineWriteFailed(code: result)
    }

    private func sendHeartbeatAsynchronously() {
        guard shouldRemainOnline() else {
            failureHandler(IOKitHardwareListenerError.onlinePrerequisiteLost)
            return
        }

        guard let device = inputDevice,
              let heartbeatReport = try? DialPacketCodec.heartbeatReport(),
              !heartbeatInFlight else { return }

        heartbeatInFlight = true
        let generation = onlineGeneration
        heartbeatCount &+= 1
        let pollEveryN = liveness.pollInterval(whileAlive: powerPollEveryNHeartbeats)
        let pollPower = pollEveryN > 0 && heartbeatCount % pollEveryN == 0
        let powerReports: [[UInt8]] = pollPower
            ? DialPowerQuery.allCases.compactMap { try? DialPacketCodec.powerQueryReport($0) }
            : []
        if pollPower { notePollSent() }

        HIDOutputSerialQueue.queue.async { [weak self] in
            let result = Self.write(report: heartbeatReport, to: device)
            if result == kIOReturnSuccess {
                for report in powerReports {
                    _ = Self.write(report: report, to: device)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.onlineGeneration else { return }
                self.heartbeatInFlight = false
                guard result != kIOReturnSuccess,
                      !self.heartbeatFailureReported else { return }
                self.heartbeatFailureReported = true
                // AppDelegate owns the one authoritative stop/offline attempt so
                // it can remember when native-mode confirmation fails.
                self.failureHandler(
                    IOKitHardwareListenerError.heartbeatWriteFailed(code: result)
                )
            }
        }
    }

    private static func write(report: [UInt8], to device: IOHIDDevice) -> IOReturn {
        report.withUnsafeBufferPointer { buffer in
            IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                CFIndex(DialPacketCodec.reportID),
                buffer.baseAddress!,
                CFIndex(buffer.count)
            )
        }
    }

    private func maxInputReportSize(for device: IOHIDDevice) -> Int {
        guard let value = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString),
              CFGetTypeID(value) == CFNumberGetTypeID() else {
            return DialPacketCodec.packetLength
        }

        var reportedSize: Int32 = 0
        CFNumberGetValue(unsafeBitCast(value, to: CFNumber.self), .sInt32Type, &reportedSize)
        return max(Int(reportedSize), DialPacketCodec.packetLength)
    }

    private func primaryUsagePage(for device: IOHIDDevice) -> Int {
        guard let value = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString),
              CFGetTypeID(value) == CFNumberGetTypeID() else {
            return -1
        }

        var usagePage: Int32 = -1
        CFNumberGetValue(unsafeBitCast(value, to: CFNumber.self), .sInt32Type, &usagePage)
        return Int(usagePage)
    }

    // MARK: - Liveness

    /// The AU05 stays enumerated on USB after the knob is switched off, so
    /// "device attached" is not the same as "device answers". Only the power
    /// query round trip tells them apart — see `DialDeviceLiveness`.
    /// Attaching the device and opening the panel both refresh power status
    /// within the same tick; without this debounce those two batches would
    /// count as "two silent polls" and flash "not responding" for a moment.
    private func notePollSent() {
        let now = Date().timeIntervalSince1970
        guard now - lastPollSentAt > 0.5 else { return }
        lastPollSentAt = now
        let wasResponsive = liveness.isResponsive
        liveness.pollSent()
        publishResponsiveness(wasResponsive)
    }

    private func noteReplyReceived() {
        let wasResponsive = liveness.isResponsive
        liveness.replyReceived()
        publishResponsiveness(wasResponsive)
    }

    private func resetLiveness() {
        lastPollSentAt = 0
        let wasResponsive = liveness.isResponsive
        liveness.reset()
        publishResponsiveness(wasResponsive)
    }

    private func publishResponsiveness(_ wasResponsive: Bool) {
        guard wasResponsive != liveness.isResponsive else { return }
        let responsive = liveness.isResponsive
        DebugLog.log("listener: device \(responsive ? "answers again" : "stopped answering")")
        if responsive {
            rearmOnlineModeIfNeeded()
        }
        deliverOnMain { [responsivenessHandler] in responsivenessHandler(responsive) }
    }

    /// A knob that was switched off can come back with its firmware reset to
    /// native mode, which would leave the host writing reports nobody reads
    /// and the device emitting its own shortcuts. Re-sending the online
    /// report restores the single-writer discipline without touching the
    /// shortcuts stored in flash.
    private func rearmOnlineModeIfNeeded() {
        guard isRunning, connected, let device = inputDevice else { return }
        if let error = enterOnlineModeSynchronously(on: device) {
            DebugLog.log("listener: online re-arm FAILED: \(error.localizedDescription)")
            deliverOnMain { [failureHandler] in failureHandler(error) }
        } else {
            heartbeatFailureReported = false
            DebugLog.log("listener: online mode re-armed")
        }
    }

    private func setConnected(_ newValue: Bool) {
        guard connected != newValue else { return }
        connected = newValue
        deliverOnMain { [connectionHandler] in connectionHandler(newValue) }
    }

    private func deliverOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Failure delivery from the device-matching callback must ALWAYS be
    /// deferred, even on the main thread. The failure handler stops the
    /// listener, which nils the manager's matching callback; doing that
    /// inline while IOKit is still iterating the matched-device set
    /// (AU05 matches two interfaces) makes the applier call a NULL
    /// callback — SIGSEGV at pc=0x0, reproduced 2026-12-05. Deferring lets
    /// the enumeration finish before teardown runs.
    static func deliverAttachFailure(_ work: @escaping () -> Void) {
        DispatchQueue.main.async(execute: work)
    }
}

enum HIDMonotonicClock {
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        _ = mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    static var now: TimeInterval {
        seconds(fromMachAbsoluteTime: mach_absolute_time())
    }

    static func seconds(fromMachAbsoluteTime ticks: UInt64) -> TimeInterval {
        Double(ticks) * secondsPerTick
    }
}

private func vibeKeyDeviceMatchingCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard result == kIOReturnSuccess, let context else { return }
    let listener = Unmanaged<IOKitHardwareListener>.fromOpaque(context).takeUnretainedValue()
    listener.deviceMatched(device)
}

private func vibeKeyDeviceRemovalCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard result == kIOReturnSuccess, let context else { return }
    let listener = Unmanaged<IOKitHardwareListener>.fromOpaque(context).takeUnretainedValue()
    listener.deviceRemoved(device)
}

private func vibeKeyInputReportCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    type: IOHIDReportType,
    reportID: UInt32,
    report: UnsafeMutablePointer<UInt8>,
    reportLength: CFIndex
) {
    guard let context else { return }
    let listener = Unmanaged<IOKitHardwareListener>.fromOpaque(context).takeUnretainedValue()
    listener.receive(
        result: result,
        reportID: reportID,
        report: report,
        reportLength: reportLength
    )
}

private func vibeKeyNativeWakeInputReportCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    type: IOHIDReportType,
    reportID: UInt32,
    report: UnsafeMutablePointer<UInt8>,
    reportLength: CFIndex
) {
    guard let context else { return }
    let listener = Unmanaged<IOKitHardwareListener>.fromOpaque(context).takeUnretainedValue()
    listener.receiveNativeWake(
        result: result,
        reportID: reportID,
        report: report,
        reportLength: reportLength
    )
}
