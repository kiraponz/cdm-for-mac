import Foundation

enum CDConstants {
    static let framesPerSecond: Int64 = 75
    static let secondsPerMinute: Int64 = 60
    static let leadInFrames: Int64 = 150
    static let rawSectorSize: Int64 = 2_352
}

struct MSFAddress: Equatable, Hashable, Sendable, CustomStringConvertible {
    let minute: Int
    let second: Int
    let frame: Int

    init(minute: Int, second: Int, frame: Int) {
        self.minute = minute
        self.second = second
        self.frame = frame
    }

    init(lba: Int64) {
        let absoluteFrames = lba + CDConstants.leadInFrames
        let minuteFrames = CDConstants.framesPerSecond * CDConstants.secondsPerMinute
        minute = Int(absoluteFrames / minuteFrames)
        second = Int((absoluteFrames % minuteFrames) / CDConstants.framesPerSecond)
        frame = Int(absoluteFrames % CDConstants.framesPerSecond)
    }

    init(durationFrames: Int64) {
        let frames = max(0, durationFrames)
        let minuteFrames = CDConstants.framesPerSecond * CDConstants.secondsPerMinute
        minute = Int(frames / minuteFrames)
        second = Int((frames % minuteFrames) / CDConstants.framesPerSecond)
        frame = Int(frames % CDConstants.framesPerSecond)
    }

    var lba: Int64 {
        (Int64(minute) * CDConstants.secondsPerMinute + Int64(second)) * CDConstants.framesPerSecond
            + Int64(frame) - CDConstants.leadInFrames
    }

    var description: String {
        String(format: "%02d:%02d:%02d", minute, second, frame)
    }

    var dottedDescription: String {
        String(format: "%02d:%02d.%02d", minute, second, frame)
    }
}

enum TrackMode: Equatable, Hashable, Sendable {
    case audio
    case dataUnknown
    case mode1
    case mode2

    var displayName: String {
        switch self {
        case .audio: "Audio"
        case .dataUnknown: "Data"
        case .mode1: "Mode 1"
        case .mode2: "Mode 2"
        }
    }

    var cueName: String? {
        switch self {
        case .audio: "AUDIO"
        case .mode1: "MODE1/2352"
        case .mode2: "MODE2/2352"
        case .dataUnknown: nil
        }
    }
}

struct OpticalDrive: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let vendor: String
    let product: String
    let revision: String
    let interconnect: String
    let registryPath: String
    let writeCapabilities: DriveWriteCapabilities

    init(
        id: String,
        vendor: String,
        product: String,
        revision: String,
        interconnect: String,
        registryPath: String,
        writeCapabilities: DriveWriteCapabilities = .none
    ) {
        self.id = id
        self.vendor = vendor
        self.product = product
        self.revision = revision
        self.interconnect = interconnect
        self.registryPath = registryPath
        self.writeCapabilities = writeCapabilities
    }

    var displayName: String {
        let name = [vendor, product, revision]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return name.isEmpty ? "光学ドライブ" : name
    }
}

struct DriveWriteCapabilities: Equatable, Hashable, Sendable {
    let canWriteCDR: Bool
    let canWriteCDRW: Bool
    let canTestWriteCD: Bool
    let canWriteTAO: Bool
    let canWriteSAO: Bool
    let canWriteRaw: Bool
    let canEject: Bool

    static let none = DriveWriteCapabilities(
        canWriteCDR: false, canWriteCDRW: false, canTestWriteCD: false,
        canWriteTAO: false, canWriteSAO: false, canWriteRaw: false, canEject: false
    )

    var canWriteCD: Bool { canWriteCDR || canWriteCDRW }

    var strategyNames: [String] {
        var result: [String] = []
        if canWriteTAO { result.append("TAO") }
        if canWriteSAO { result.append("SAO") }
        if canWriteRaw { result.append("Raw") }
        return result
    }
}

struct DiscTrack: Equatable, Hashable, Sendable {
    let session: Int
    let number: Int
    var mode: TrackMode
    let startLBA: Int64
    let endLBA: Int64
    let digitalCopyPermitted: Bool?
    let preEmphasis: Bool?

    var lengthFrames: Int64 { max(0, endLBA - startLBA) }
    var startMSF: MSFAddress { MSFAddress(lba: startLBA) }
    var lengthMSF: MSFAddress { MSFAddress(durationFrames: lengthFrames) }
    var byteSize: Int64 { lengthFrames * CDConstants.rawSectorSize }
}

struct DiscSnapshot: Equatable, Sendable {
    let drive: OpticalDrive
    let bsdName: String
    let mediaType: String
    let sessionCount: Int
    let tracks: [DiscTrack]
    let leadOutLBA: Int64
    let mediaByteSize: Int64
    let tocData: Data

    var rawDeviceURL: URL {
        URL(fileURLWithPath: "/dev/r\(bsdName)")
    }

    var fingerprint: String {
        let tocHex = tocData.map { String(format: "%02x", $0) }.joined()
        return "\(bsdName):\(mediaByteSize):\(tocHex)"
    }

    var totalFrames: Int64 { leadOutLBA }
    var totalBytes: Int64 { totalFrames * CDConstants.rawSectorSize }
}

enum CDMError: LocalizedError, Equatable {
    case driveNotFound
    case noMedia
    case unsupportedMedia(String)
    case tocUnavailable
    case invalidTOC(String)
    case multiSessionUnsupported(Int)
    case trackModeUnknown(Int)
    case invalidTrackSelection
    case incompatibleTrackFormat(track: Int, format: String)
    case invalidRawSector(sector: Int64)
    case mode2Form2Unsupported(sector: Int64)
    case waveFileTooLarge(Int64)
    case invalidImageName
    case invalidSectorAlignment(Int64)
    case mediaSizeMismatch(expected: Int64, actual: Int64)
    case insufficientSpace(required: Int64, available: Int64)
    case sourceUnavailable(String)
    case readFailed(sector: Int64, code: Int32)
    case writeFailed(String)
    case invalidCue(String)
    case unsupportedBurnInput(String)
    case burnUnsupported
    case blankMediaRequired
    case burnCapacityInsufficient(required: Int64, available: Int64)
    case burnFailed(String)
    case eraseUnsupported
    case eraseFailed(String)
    case deviceControlFailed(String)
    case metadataFailed(String)
    case mmcCommandFailed(command: String, code: Int32)
    case invalidAdvancedImage(String)
    case invalidAudioMastering(String)
    case invalidCDText(String)
    case appendUnsupported
    case rawSubchannelWriteUnsupported
    case mediaChanged
    case cancelled

    var errorDescription: String? {
        switch self {
        case .driveNotFound:
            "選択した光学ドライブが見つかりません。"
        case .noMedia:
            "ドライブにCDが挿入されていません。"
        case .unsupportedMedia(let type):
            "このメディアは0.6の対象外です（\(type)）。"
        case .tocUnavailable:
            "CDのTOCを取得できませんでした。"
        case .invalidTOC(let reason):
            "CDのTOCを解析できませんでした（\(reason)）。"
        case .multiSessionUnsupported(let count):
            "マルチセッションCD（\(count)セッション）を保存するには、読取り設定でQまたはraw P-W Subchannelを選択してください。"
        case .trackModeUnknown(let number):
            "トラック\(number)のデータモードを判定できませんでした。"
        case .invalidTrackSelection:
            "読取るトラックを1つ以上選択してください。"
        case .incompatibleTrackFormat(let track, let format):
            "トラック\(track)は\(format)形式では保存できません。"
        case .invalidRawSector(let sector):
            "sector \(sector) のrawデータ形式を確認できませんでした。"
        case .mode2Form2Unsupported(let sector):
            "sector \(sector) はMode 2 Form 2です。2048-byte ISOには変換できないため、読取り設定でraw 2352-byteを選択してください。"
        case .waveFileTooLarge(let bytes):
            "WAVデータがRIFF/WAVEの上限を超えています（\(Self.formatBytes(bytes))）。"
        case .invalidImageName:
            "ファイル名に引用符または改行は使用できません。"
        case .invalidSectorAlignment(let size):
            "メディアサイズ（\(size) bytes）が2352-byte sectorに整列していません。"
        case .mediaSizeMismatch(let expected, let actual):
            "TOCとメディアサイズが一致しません（TOC: \(expected), media: \(actual) bytes）。"
        case .insufficientSpace(let required, let available):
            "保存先の空き容量が不足しています（必要: \(Self.formatBytes(required))、空き: \(Self.formatBytes(available))）。"
        case .sourceUnavailable(let path):
            "raw deviceを開けませんでした（\(path)）。"
        case .readFailed(let sector, let code):
            "sector \(sector) の読取りに失敗しました（errno \(code)）。"
        case .writeFailed(let message):
            "イメージの保存に失敗しました（\(message)）。"
        case .invalidCue(let reason):
            "CUEを解析できませんでした（\(reason)）。"
        case .unsupportedBurnInput(let type):
            "この書込み入力形式には対応していません（\(type)）。"
        case .burnUnsupported:
            "選択したドライブはCD-R/RW書込みに対応していません。"
        case .blankMediaRequired:
            "空のCD-RまたはCD-RWを挿入してください。使用済みCD-RWは先に消去してください。"
        case .burnCapacityInsufficient(let required, let available):
            "メディア容量が不足しています（必要: \(required) sectors、空き: \(available) sectors）。"
        case .burnFailed(let message):
            "CD書込みに失敗しました（\(message)）。"
        case .eraseUnsupported:
            "挿入されているメディアは消去できません。CD-RWを確認してください。"
        case .eraseFailed(let message):
            "CD-RWの消去に失敗しました（\(message)）。"
        case .deviceControlFailed(let message):
            "ドライブ操作に失敗しました（\(message)）。"
        case .metadataFailed(let message):
            "ディスク情報の取得に失敗しました（\(message)）。"
        case .mmcCommandFailed(let command, let code):
            "MMCコマンドに失敗しました（\(command)、errno \(code): \(String(cString: strerror(code)))）。"
        case .invalidAdvancedImage(let reason):
            "高度イメージを検証できませんでした（\(reason)）。"
        case .invalidAudioMastering(let reason):
            "オーディオCDをマスタリングできません（\(reason)）。"
        case .invalidCDText(let reason):
            "CD-TEXTを生成できません（\(reason)）。"
        case .appendUnsupported:
            "挿入されているCDは追記可能な状態ではありません。"
        case .rawSubchannelWriteUnsupported:
            "選択したドライブはraw subchannel書込みに対応していません。"
        case .mediaChanged:
            "処理中にディスクまたはドライブの状態が変化しました。"
        case .cancelled:
            "イメージ作成を中止しました。"
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct ImageProgress: Equatable, Sendable {
    let completedSectors: Int64
    let totalSectors: Int64

    var fraction: Double {
        totalSectors > 0 ? Double(completedSectors) / Double(totalSectors) : 0
    }

    var completedBytes: Int64 { completedSectors * CDConstants.rawSectorSize }
}

protocol OpticalDriveTransport: Sendable {
    func scanDrives() async -> [OpticalDrive]
    func loadDisc(in drive: OpticalDrive) async throws -> DiscSnapshot
}
