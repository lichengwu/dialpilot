import Foundation

public enum DialPowerQuery: CaseIterable, Equatable, Sendable {
    case battery
    case standbyStatus
    case standbyTime
    case sleepTime

    var commandGroup: UInt8 {
        switch self {
        case .battery, .standbyStatus, .standbyTime, .sleepTime:
            0x01
        }
    }

    var commandID: UInt8 {
        switch self {
        case .battery: 0x02
        case .standbyStatus: 0x0D
        case .standbyTime: 0x2C
        case .sleepTime: 0x42
        }
    }
}

public struct DialBatteryStatus: Equatable, Sendable {
    public let percent: UInt16
    public let voltageMillivolts: UInt16
    public let isCharging: Bool
    public let isFullyCharged: Bool
    public let lowBatteryLevel: UInt8
    public let isPoweredOff: Bool

    public init(
        percent: UInt16,
        voltageMillivolts: UInt16,
        isCharging: Bool,
        isFullyCharged: Bool,
        lowBatteryLevel: UInt8,
        isPoweredOff: Bool
    ) {
        self.percent = percent
        self.voltageMillivolts = voltageMillivolts
        self.isCharging = isCharging
        self.isFullyCharged = isFullyCharged
        self.lowBatteryLevel = lowBatteryLevel
        self.isPoweredOff = isPoweredOff
    }
}

public enum DialPowerResponse: Equatable, Sendable {
    case battery(DialBatteryStatus)
    case standbyStatus(isStandby: Bool)
    case standbyTime(seconds: UInt32)
    case sleepTime(seconds: UInt32)
}

/// Runtime-only values read from the AU05. This is deliberately separate from
/// AppConfiguration so a stale battery reading is never persisted to disk.
public struct DialPowerSnapshot: Equatable, Sendable {
    public var battery: DialBatteryStatus?
    public var isStandby: Bool?
    public var standbyTimeSeconds: UInt32?
    public var sleepTimeSeconds: UInt32?

    public init(
        battery: DialBatteryStatus? = nil,
        isStandby: Bool? = nil,
        standbyTimeSeconds: UInt32? = nil,
        sleepTimeSeconds: UInt32? = nil
    ) {
        self.battery = battery
        self.isStandby = isStandby
        self.standbyTimeSeconds = standbyTimeSeconds
        self.sleepTimeSeconds = sleepTimeSeconds
    }

    public mutating func apply(_ response: DialPowerResponse) {
        switch response {
        case let .battery(status):
            battery = status
        case let .standbyStatus(isStandby):
            self.isStandby = isStandby
        case let .standbyTime(seconds):
            standbyTimeSeconds = seconds
        case let .sleepTime(seconds):
            sleepTimeSeconds = seconds
        }
    }
}

public enum DialPowerResponseParser {
    public static func parse(reportID: UInt32, report: [UInt8]) -> DialPowerResponse? {
        let carriesReportID = reportID == UInt32(DialPacketCodec.reportID)
            || (reportID == 0 && report.first == DialPacketCodec.reportID)
        guard carriesReportID,
              let plaintext = try? DialPacketCodec.decryptInputReport(report) else {
            return nil
        }
        return parse(plaintext: plaintext)
    }

    public static func parse(plaintext: [UInt8]) -> DialPowerResponse? {
        guard plaintext.count >= 5,
              (plaintext[0] & 0x1F) == 0x01,
              plaintext[1] == 0x01,
              (plaintext[3] & 0x11) == 0x11 else {
            return nil
        }

        switch plaintext[2] {
        case 0x02:
            guard plaintext.count >= 12 else { return nil }
            let percent = readLittleEndianUInt16(plaintext, offset: 6)
            guard percent <= 100 else { return nil }
            let flags = plaintext[11]
            return .battery(DialBatteryStatus(
                percent: percent,
                voltageMillivolts: readLittleEndianUInt16(plaintext, offset: 4),
                isCharging: plaintext[10] != 0,
                isFullyCharged: (flags & 0x08) != 0,
                lowBatteryLevel: flags & 0x03,
                isPoweredOff: (flags & 0x04) != 0
            ))

        case 0x0D:
            guard plaintext[4] <= 1 else { return nil }
            return .standbyStatus(isStandby: plaintext[4] == 1)

        case 0x2C:
            guard plaintext.count >= 8 else { return nil }
            return .standbyTime(seconds: readLittleEndianUInt32(plaintext, offset: 4))

        case 0x42:
            guard plaintext.count >= 8 else { return nil }
            return .sleepTime(seconds: readLittleEndianUInt32(plaintext, offset: 4))

        default:
            return nil
        }
    }

    /// Sleep-time SET ack: `81 01 42 14 <echo u32le>`. SET responses use
    /// status 0x14 (GET uses 0x11); returns the echoed seconds only for a
    /// well-formed ack. Live-verified 2026-12-05.
    public static func parseSleepSetAck(plaintext: [UInt8]) -> UInt32? {
        guard plaintext.count >= 8,
              plaintext[0] == 0x81,
              plaintext[1] == 0x01,
              plaintext[2] == 0x42,
              plaintext[3] == 0x14 else {
            return nil
        }
        return readLittleEndianUInt32(plaintext, offset: 4)
    }

    private static func readLittleEndianUInt16(_ bytes: [UInt8], offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readLittleEndianUInt32(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// Panel presets for the AU05 auto-power-off delay. The device flash is the
/// source of truth; these are just the offered choices (a non-preset device
/// value is shown as-is by the UI).
public enum DialSleepTimePreset: CaseIterable, Equatable, Sendable {
    case min30, hour1, hour2, hour3, hour4

    public var seconds: UInt32 {
        switch self {
        case .min30: 1800
        case .hour1: 3600
        case .hour2: 7200
        case .hour3: 10800
        case .hour4: 14400
        }
    }

    public var displayName: String {
        let zh = L10n.language == .chinese
        switch self {
        case .min30: return zh ? "30 分钟" : "30 minutes"
        case .hour1: return zh ? "1 小时" : "1 hour"
        case .hour2: return zh ? "2 小时" : "2 hours"
        case .hour3: return zh ? "3 小时" : "3 hours"
        case .hour4: return zh ? "4 小时" : "4 hours"
        }
    }

    public static func preset(matching seconds: UInt32) -> DialSleepTimePreset? {
        allCases.first { $0.seconds == seconds }
    }

    /// Readable name for any device value, preset or not (a value set via
    /// Ulanzi Studio outside the presets must still render in the popup).
    public static func displayName(forSeconds seconds: UInt32) -> String {
        if let preset = preset(matching: seconds) { return preset.displayName }
        let zh = L10n.language == .chinese
        if seconds > 0, seconds % 3600 == 0 {
            let hours = seconds / 3600
            return zh ? "\(hours) 小时" : "\(hours) hour\(hours == 1 ? "" : "s")"
        }
        let minutes = max(1, seconds / 60)
        return zh ? "\(minutes) 分钟" : "\(minutes) minute\(minutes == 1 ? "" : "s")"
    }
}

/// Startup/connect reapply decision for the persisted auto power-off delay.
/// Config wins over drift (e.g. a value changed in Ulanzi Studio while
/// DialPilot was down). Pure and non-blocking: the listener never waits on
/// this — the write happens when a device GET reveals the drift.
public enum DialSleepTimeReapply {
    public enum Action: Equatable, Sendable {
        /// Nothing configured, or the device already matches.
        case none
        /// Configured, but the device value has not been read yet.
        case wait
        /// Device drifted from the persisted value: re-flash it.
        case write(UInt32)
    }

    public static func decide(configured: UInt32?, deviceRead: UInt32?) -> Action {
        guard let configured else { return .none }
        guard let deviceRead else { return .wait }
        return deviceRead == configured ? .none : .write(configured)
    }
}
