import Foundation

enum DataTrackOutput: String, CaseIterable, Sendable {
    case iso2048
    case raw2352

    var displayName: String {
        switch self {
        case .iso2048: "ISO（2048-byte user data）"
        case .raw2352: "Raw（2352-byte sector）"
        }
    }

    var pathExtension: String {
        switch self {
        case .iso2048: "iso"
        case .raw2352: "bin"
        }
    }
}

enum ReadErrorPolicy: String, CaseIterable, Sendable {
    case stop
    case zeroFill

    var displayName: String {
        switch self {
        case .stop: "中止（推奨）"
        case .zeroFill: "欠損sectorをゼロ埋めして継続"
        }
    }
}

struct ReadSettings: Equatable, Sendable {
    var retryCount: Int = 3
    var retryDelayMilliseconds: Int = 250
    var chunkSectorCount: Int = 64
    var dataTrackOutput: DataTrackOutput = .iso2048
    var errorPolicy: ReadErrorPolicy = .stop
    var readMethod: MMCReadMethod = .automatic
    var readSpeed: CDReadSpeed = .automatic
    var subchannelMode: SubchannelReadMode = .none
    var useC2Pointers = false
    var swapAudioChannels = false
    var verboseLogging = false

    var normalized: ReadSettings {
        var value = self
        value.retryCount = min(max(retryCount, 0), 10)
        value.retryDelayMilliseconds = min(max(retryDelayMilliseconds, 0), 5_000)
        value.chunkSectorCount = [16, 32, 64, 128].contains(chunkSectorCount) ? chunkSectorCount : 64
        return value
    }
}

@MainActor
final class ReadSettingsStore {
    private enum Key {
        static let retryCount = "ReadRetryCount"
        static let retryDelay = "ReadRetryDelayMilliseconds"
        static let chunkSectors = "ReadChunkSectorCount"
        static let dataOutput = "ReadDataTrackOutput"
        static let errorPolicy = "ReadErrorPolicy"
        static let readMethod = "MMCReadMethod"
        static let readSpeed = "CDReadSpeed"
        static let subchannelMode = "SubchannelReadMode"
        static let useC2Pointers = "UseC2Pointers"
        static let swapChannels = "ReadSwapAudioChannels"
        static let verboseLogging = "ReadVerboseLogging"
    }

    private let defaults: UserDefaults
    private(set) var settings: ReadSettings

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let registered = ReadSettings()
        settings = ReadSettings(
            retryCount: defaults.object(forKey: Key.retryCount) == nil ? registered.retryCount : defaults.integer(forKey: Key.retryCount),
            retryDelayMilliseconds: defaults.object(forKey: Key.retryDelay) == nil ? registered.retryDelayMilliseconds : defaults.integer(forKey: Key.retryDelay),
            chunkSectorCount: defaults.object(forKey: Key.chunkSectors) == nil ? registered.chunkSectorCount : defaults.integer(forKey: Key.chunkSectors),
            dataTrackOutput: defaults.string(forKey: Key.dataOutput).flatMap(DataTrackOutput.init(rawValue:)) ?? registered.dataTrackOutput,
            errorPolicy: defaults.string(forKey: Key.errorPolicy).flatMap(ReadErrorPolicy.init(rawValue:)) ?? registered.errorPolicy,
            readMethod: defaults.string(forKey: Key.readMethod).flatMap(MMCReadMethod.init(rawValue:)) ?? registered.readMethod,
            readSpeed: defaults.object(forKey: Key.readSpeed) == nil ? registered.readSpeed : CDReadSpeed(rawValue: defaults.integer(forKey: Key.readSpeed)) ?? registered.readSpeed,
            subchannelMode: defaults.string(forKey: Key.subchannelMode).flatMap(SubchannelReadMode.init(rawValue:)) ?? registered.subchannelMode,
            useC2Pointers: defaults.bool(forKey: Key.useC2Pointers),
            swapAudioChannels: defaults.bool(forKey: Key.swapChannels),
            verboseLogging: defaults.bool(forKey: Key.verboseLogging)
        ).normalized
    }

    func save(_ value: ReadSettings) {
        settings = value.normalized
        defaults.set(settings.retryCount, forKey: Key.retryCount)
        defaults.set(settings.retryDelayMilliseconds, forKey: Key.retryDelay)
        defaults.set(settings.chunkSectorCount, forKey: Key.chunkSectors)
        defaults.set(settings.dataTrackOutput.rawValue, forKey: Key.dataOutput)
        defaults.set(settings.errorPolicy.rawValue, forKey: Key.errorPolicy)
        defaults.set(settings.readMethod.rawValue, forKey: Key.readMethod)
        defaults.set(settings.readSpeed.rawValue, forKey: Key.readSpeed)
        defaults.set(settings.subchannelMode.rawValue, forKey: Key.subchannelMode)
        defaults.set(settings.useC2Pointers, forKey: Key.useC2Pointers)
        defaults.set(settings.swapAudioChannels, forKey: Key.swapChannels)
        defaults.set(settings.verboseLogging, forKey: Key.verboseLogging)
    }
}

enum SyntheticRawSector {
    static func make(mode: TrackMode, lba: Int64) -> Data {
        guard mode != .audio else { return Data(repeating: 0, count: Int(CDConstants.rawSectorSize)) }
        var bytes = [UInt8](repeating: 0, count: Int(CDConstants.rawSectorSize))
        bytes[0] = 0x00
        for index in 1...10 { bytes[index] = 0xff }
        bytes[11] = 0x00
        let address = MSFAddress(lba: lba)
        bytes[12] = bcd(address.minute)
        bytes[13] = bcd(address.second)
        bytes[14] = bcd(address.frame)
        bytes[15] = mode == .mode2 ? 2 : 1
        // Mode 2 Form 1のsubheaderは二重化される。全ゼロなら両者も一致する。
        return Data(bytes)
    }

    private static func bcd(_ value: Int) -> UInt8 {
        UInt8(((value / 10) << 4) | (value % 10))
    }
}
