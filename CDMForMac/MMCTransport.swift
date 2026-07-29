import Darwin
import Foundation

enum MMCReadMethod: String, CaseIterable, Sendable {
    case automatic
    case bsdMMC
    case posixRaw

    var displayName: String {
        switch self {
        case .automatic: "自動"
        case .bsdMMC: "IOKit READ CD"
        case .posixRaw: "POSIX raw"
        }
    }
}

enum SubchannelReadMode: String, CaseIterable, Sendable {
    case none
    case q
    case rawPW

    var displayName: String {
        switch self {
        case .none: "なし"
        case .q: "Qのみ（16 bytes/sector）"
        case .rawPW: "raw P-W（96 bytes/sector）"
        }
    }

    var bytesPerSector: Int {
        switch self {
        case .none: 0
        case .q: 16
        case .rawPW: 96
        }
    }
}

enum CDReadSpeed: Int, CaseIterable, Sendable {
    case automatic = 0
    case x1 = 1
    case x2 = 2
    case x4 = 4
    case x8 = 8
    case x16 = 16
    case maximum = -1

    var displayName: String {
        switch self {
        case .automatic: "自動"
        case .maximum: "最高速度"
        default: "\(rawValue)x"
        }
    }

    var kilobytesPerSecond: UInt16? {
        switch self {
        case .automatic: nil
        case .maximum: UInt16.max
        default: UInt16(rawValue * 176)
        }
    }
}

struct MMCCapabilities: Equatable, Sendable {
    let canReadMainChannel: Bool
    let canReadSubchannelQ: Bool
    let canReadRawSubchannel: Bool
    let canReadC2Pointers: Bool
    let canSetReadSpeed: Bool
    let currentReadSpeedKB: UInt16?
    let maximumTransferSectors: Int
    let diagnostic: String

    static let unavailable = MMCCapabilities(
        canReadMainChannel: false, canReadSubchannelQ: false,
        canReadRawSubchannel: false, canReadC2Pointers: false,
        canSetReadSpeed: false, currentReadSpeedKB: nil,
        maximumTransferSectors: 1, diagnostic: "IOKit READ CDを利用できません"
    )
}

protocol MMCTransport: Sendable {
    func probe(snapshot: DiscSnapshot) -> MMCCapabilities
    func readMainChannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data
    func readSubchannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int, mode: SubchannelReadMode) throws -> Data
    func readC2Pointers(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data
    func currentReadSpeed(snapshot: DiscSnapshot) throws -> UInt16
    func setReadSpeed(_ speed: CDReadSpeed, snapshot: DiscSnapshot) throws
    func readMCN(snapshot: DiscSnapshot) throws -> String?
    func readISRC(track: Int, snapshot: DiscSnapshot) throws -> String?
    func readTOC(format: UInt8, snapshot: DiscSnapshot) throws -> Data
}

final class BSDMMCTransport: MMCTransport, @unchecked Sendable {
    // IOCDTypes.h: all main-channel areas, raw P-W, Q-only, C2 error flags.
    private let mainAreas: UInt8 = 0xF8
    private let rawSubchannelArea: UInt8 = 0x01
    private let subchannelQArea: UInt8 = 0x04
    private let errorFlagsArea: UInt8 = 0x02
    private let unknownSectorType: UInt8 = 0x00

    func probe(snapshot: DiscSnapshot) -> MMCCapabilities {
        var messages: [String] = []
        let main = probeRead(snapshot: snapshot, area: mainAreas, bytesPerSector: 2_352)
        let q = probeAuxiliary(snapshot: snapshot, area: subchannelQArea, bytesPerSector: 16)
        let raw = probeAuxiliary(snapshot: snapshot, area: rawSubchannelArea, bytesPerSector: 96)
        let c2 = probeAuxiliary(snapshot: snapshot, area: errorFlagsArea, bytesPerSector: 294)
        var speed: UInt16?
        for _ in 0..<3 where speed == nil {
            speed = try? currentReadSpeed(snapshot: snapshot)
            if speed == nil { usleep(50_000) }
        }
        messages.append("main=\(main ? "yes" : "no")")
        messages.append("Q=\(q ? "yes" : "no")")
        messages.append("P-W=\(raw ? "yes" : "no")")
        messages.append("C2=\(c2 ? "yes" : "no")")
        if let speed { messages.append("speed=\(speed)KB/s") }
        return MMCCapabilities(
            canReadMainChannel: main,
            canReadSubchannelQ: q,
            canReadRawSubchannel: raw,
            canReadC2Pointers: c2,
            canSetReadSpeed: speed != nil,
            currentReadSpeedKB: speed,
            maximumTransferSectors: main ? 64 : 1,
            diagnostic: messages.joined(separator: ", ")
        )
    }

    func readMainChannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data {
        try read(snapshot: snapshot, startSector: startSector, sectorCount: sectorCount,
                 area: mainAreas, bytesPerSector: 2_352)
    }

    func readSubchannel(
        snapshot: DiscSnapshot,
        startSector: Int64,
        sectorCount: Int,
        mode: SubchannelReadMode
    ) throws -> Data {
        switch mode {
        case .none: return Data()
        case .q:
            return try readAuxiliary(snapshot: snapshot, startSector: startSector, sectorCount: sectorCount,
                                     area: subchannelQArea, auxiliaryBytesPerSector: 16)
        case .rawPW:
            return try readAuxiliary(snapshot: snapshot, startSector: startSector, sectorCount: sectorCount,
                                     area: rawSubchannelArea, auxiliaryBytesPerSector: 96)
        }
    }

    func readC2Pointers(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data {
        try readAuxiliary(snapshot: snapshot, startSector: startSector, sectorCount: sectorCount,
                          area: errorFlagsArea, auxiliaryBytesPerSector: 294)
    }

    func currentReadSpeed(snapshot: DiscSnapshot) throws -> UInt16 {
        var speed: UInt16 = 0
        let code = snapshot.rawDeviceURL.path.withCString { CDMGetCDSpeed($0, &speed) }
        guard code == 0 else { throw CDMError.mmcCommandFailed(command: "GET SPEED", code: code) }
        return speed
    }

    func setReadSpeed(_ speed: CDReadSpeed, snapshot: DiscSnapshot) throws {
        guard let value = speed.kilobytesPerSecond else { return }
        let code = snapshot.rawDeviceURL.path.withCString { CDMSetCDSpeed($0, value) }
        guard code == 0 else { throw CDMError.mmcCommandFailed(command: "SET CD SPEED", code: code) }
    }

    func readMCN(snapshot: DiscSnapshot) throws -> String? {
        var buffer = [CChar](repeating: 0, count: 14)
        let code = snapshot.rawDeviceURL.path.withCString { path in
            CDMReadMCN(path, &buffer, UInt32(buffer.count))
        }
        guard code == 0 else {
            if Self.isNoMetadata(code) { return nil }
            throw CDMError.mmcCommandFailed(command: "READ MCN", code: code)
        }
        let value = decodeCString(buffer)
        return value.isEmpty ? nil : value
    }

    func readISRC(track: Int, snapshot: DiscSnapshot) throws -> String? {
        guard (1...99).contains(track) else { return nil }
        var buffer = [CChar](repeating: 0, count: 13)
        let code = snapshot.rawDeviceURL.path.withCString { path in
            CDMReadISRC(path, UInt8(track), &buffer, UInt32(buffer.count))
        }
        guard code == 0 else {
            if Self.isNoMetadata(code) { return nil }
            throw CDMError.mmcCommandFailed(command: "READ ISRC Track \(track)", code: code)
        }
        let value = decodeCString(buffer)
        return value.isEmpty ? nil : value
    }

    func readTOC(format: UInt8, snapshot: DiscSnapshot) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 8_192)
        var length = UInt16(bytes.count)
        let code = snapshot.rawDeviceURL.path.withCString { path in
            CDMReadTOCFormat(path, format, 1, 0, &bytes, &length)
        }
        guard code == 0 else { throw CDMError.mmcCommandFailed(command: "READ TOC format 0x\(String(format: "%02X", format))", code: code) }
        return Data(bytes.prefix(Int(length)))
    }

    private func probeRead(snapshot: DiscSnapshot, area: UInt8, bytesPerSector: Int) -> Bool {
        for _ in 0..<3 {
            if (try? read(snapshot: snapshot, startSector: 0, sectorCount: 1,
                          area: area, bytesPerSector: bytesPerSector)) != nil { return true }
            usleep(50_000)
        }
        return false
    }

    private func probeAuxiliary(snapshot: DiscSnapshot, area: UInt8, bytesPerSector: Int) -> Bool {
        for _ in 0..<3 {
            if (try? readAuxiliary(
                snapshot: snapshot, startSector: 0, sectorCount: 1,
                area: area, auxiliaryBytesPerSector: bytesPerSector
            )) != nil { return true }
            usleep(50_000)
        }
        return false
    }

    private func readAuxiliary(
        snapshot: DiscSnapshot,
        startSector: Int64,
        sectorCount: Int,
        area: UInt8,
        auxiliaryBytesPerSector: Int
    ) throws -> Data {
        let combinedBytes = 2_352 + auxiliaryBytesPerSector
        let combined = try read(
            snapshot: snapshot, startSector: startSector, sectorCount: sectorCount,
            area: mainAreas | area, bytesPerSector: combinedBytes
        )
        var result = Data()
        result.reserveCapacity(sectorCount * auxiliaryBytesPerSector)
        for sector in 0..<sectorCount {
            let start = sector * combinedBytes + 2_352
            result.append(combined.subdata(in: start..<(start + auxiliaryBytesPerSector)))
        }
        return result
    }

    private func read(
        snapshot: DiscSnapshot,
        startSector: Int64,
        sectorCount: Int,
        area: UInt8,
        bytesPerSector: Int
    ) throws -> Data {
        guard startSector >= 0, sectorCount > 0,
              sectorCount <= 128,
              startSector + Int64(sectorCount) <= snapshot.leadOutLBA else {
            throw CDMError.invalidTOC("MMC読取り範囲が不正です")
        }
        var bytes = [UInt8](repeating: 0, count: sectorCount * bytesPerSector)
        var length = UInt32(bytes.count)
        let code = snapshot.rawDeviceURL.path.withCString { path in
            bytes.withUnsafeMutableBytes { buffer in
                CDMReadCD(path, UInt64(startSector), UInt32(sectorCount), area,
                          unknownSectorType, buffer.baseAddress, &length)
            }
        }
        guard code == 0, length == bytes.count else {
            throw CDMError.mmcCommandFailed(command: "READ CD LBA \(startSector), \(sectorCount) sectors", code: code == 0 ? EIO : code)
        }
        return Data(bytes)
    }

    private static func isNoMetadata(_ code: Int32) -> Bool {
        code == ENOENT || code == ENODATA || code == EINVAL || code == EIO
    }

    private func decodeCString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class MMCRawSectorSource: SectorSource, @unchecked Sendable {
    private let snapshot: DiscSnapshot
    private let transport: any MMCTransport

    init(snapshot: DiscSnapshot, transport: any MMCTransport) {
        self.snapshot = snapshot
        self.transport = transport
    }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        try transport.readMainChannel(snapshot: snapshot, startSector: startSector, sectorCount: sectorCount)
    }
}
