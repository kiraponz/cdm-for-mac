import Foundation

struct DriveInspection: Equatable, Sendable {
    let drive: OpticalDrive
    let supportLevel: String
    let interconnectLocation: String
    let writeBufferBytes: Int64
    let canOpenTray: Bool
    let canCloseTray: Bool
    let isBusy: Bool
    let isTrayOpen: Bool
    let mediaState: String
    let maximumWriteSpeedKB: Double?
    let currentWriteSpeedKB: Double?
    let mediaType: String?
    let mediaIsBlank: Bool?
    let mediaIsAppendable: Bool?
    let mediaIsErasable: Bool?
    let mediaIsOverwritable: Bool?
    let mediaBlocksFree: Int64?
    let mediaBlocksUsed: Int64?
    let mediaTrackCount: Int?
    let mediaSessionCount: Int?
    let canWriteCDText: Bool
    let canWriteIndexPoints: Bool
    let canWriteISRC: Bool
    let canUnderrunProtectCD: Bool

    var textDescription: String {
        let none = "----"
        func yesNo(_ value: Bool) -> String { value ? "対応" : "非対応" }
        func optionalFlag(_ value: Bool?) -> String { value.map { $0 ? "はい" : "いいえ" } ?? none }
        func speed(_ value: Double?) -> String {
            guard let value, value > 0 else { return none }
            return String(format: "%.0f KB/s (%.1fx)", value, value / 176.4)
        }
        func blocks(_ value: Int64?) -> String {
            guard let value else { return none }
            return "\(value) blocks"
        }

        return """
        ドライブ
          ベンダー: \(drive.vendor)
          製品名: \(drive.product)
          firmware: \(drive.revision)
          接続: \(drive.interconnect) / \(interconnectLocation)
          support level: \(supportLevel)
          write buffer: \(ByteCountFormatter.string(fromByteCount: writeBufferBytes, countStyle: .memory))
          busy: \(isBusy ? "はい" : "いいえ")
          tray: \(isTrayOpen ? "開" : "閉")

        CD書込み能力
          CD-R: \(yesNo(drive.writeCapabilities.canWriteCDR))
          CD-RW: \(yesNo(drive.writeCapabilities.canWriteCDRW))
          TAO: \(yesNo(drive.writeCapabilities.canWriteTAO))
          SAO: \(yesNo(drive.writeCapabilities.canWriteSAO))
          Raw: \(yesNo(drive.writeCapabilities.canWriteRaw))
          Test write: \(yesNo(drive.writeCapabilities.canTestWriteCD))
          Underrun protection: \(yesNo(canUnderrunProtectCD))
          CD-TEXT: \(yesNo(canWriteCDText))
          Index points: \(yesNo(canWriteIndexPoints))
          ISRC: \(yesNo(canWriteISRC))
          最大書込み速度: \(speed(maximumWriteSpeedKB))
          現在の書込み速度: \(speed(currentWriteSpeedKB))

        メディア
          state: \(mediaState)
          type: \(mediaType ?? none)
          blank: \(optionalFlag(mediaIsBlank))
          appendable: \(optionalFlag(mediaIsAppendable))
          erasable: \(optionalFlag(mediaIsErasable))
          overwritable: \(optionalFlag(mediaIsOverwritable))
          free: \(blocks(mediaBlocksFree))
          used: \(blocks(mediaBlocksUsed))
          sessions: \(mediaSessionCount.map(String.init) ?? none)
          tracks: \(mediaTrackCount.map(String.init) ?? none)

        トレイ操作
          open/eject: \(yesNo(canOpenTray || drive.writeCapabilities.canEject))
          close/inject: \(yesNo(canCloseTray))
        """
    }
}

enum RawTOCFormatter {
    static func hexDump(_ data: Data, bytesPerLine: Int = 16) -> String {
        guard !data.isEmpty else { return "" }
        var lines: [String] = []
        for offset in stride(from: 0, to: data.count, by: bytesPerLine) {
            let end = min(offset + bytesPerLine, data.count)
            let chunk = data[offset..<end]
            let hex = chunk.map { String(format: "%02X", $0) }.joined(separator: " ")
            let paddedHex = hex.padding(toLength: max(0, bytesPerLine * 3 - 1), withPad: " ", startingAt: 0)
            let ascii = chunk.map { byte in
                (0x20...0x7E).contains(byte) ? String(UnicodeScalar(byte)) : "."
            }.joined()
            lines.append(String(format: "%04X  %@  %@", offset, paddedHex as NSString, ascii as NSString))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
