import Foundation

struct SubQPosition: Equatable, Sendable {
    let lba: Int64
    let control: Int
    let adr: Int
    let track: Int
    let index: Int
    let relativeMSF: MSFAddress
    let absoluteMSF: MSFAddress
    let crcValid: Bool
}

struct SubQAnalysisResult: Equatable, Sendable {
    let mode: SubchannelReadMode
    let transitions: [SubQPosition]
    let sectorCount: Int64
    let crcErrorCount: Int64
    let timeDiscontinuityCount: Int64
    let mediaCatalogNumber: String?
    let isrcByTrack: [Int: String]

    var textDescription: String {
        var lines = [
            "SubQ native analysis",
            "  mode: \(mode.displayName)",
            "  scanned: \(sectorCount) sectors",
            "  CRC errors: \(crcErrorCount)",
            "  time discontinuities: \(timeDiscontinuityCount)",
            "  MCN: \(mediaCatalogNumber ?? "----")",
            "",
            "ISRC"
        ]
        if isrcByTrack.isEmpty {
            lines.append("  ----")
        } else {
            for track in isrcByTrack.keys.sorted() {
                lines.append(String(format: "  Track %02d: %@", track, isrcByTrack[track]!))
            }
        }
        lines += ["", "Track / Index transitions", "  LBA       Track Index ADR CTRL Relative  Absolute  CRC"]
        for row in transitions {
            lines.append(String(
                format: "  %8lld  %02d    %02d    %d   %X    %@  %@  %@",
                row.lba, row.track, row.index, row.adr, row.control,
                row.relativeMSF.description, row.absoluteMSF.description,
                row.crcValid ? "OK" : "NG"
            ))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    var csvDescription: String {
        var lines = ["\"LBA\",\"Track\",\"Index\",\"ADR\",\"Control\",\"Relative MSF\",\"Absolute MSF\",\"CRC\""]
        lines += transitions.map {
            "\($0.lba),\($0.track),\($0.index),\($0.adr),\($0.control),\"\($0.relativeMSF.description)\",\"\($0.absoluteMSF.description)\",\($0.crcValid ? "OK" : "NG")"
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

enum SubQParser {
    static func parse(sectorData: Data, mode: SubchannelReadMode, lba: Int64) -> SubQPosition? {
        guard let packet = qPacket(from: sectorData, mode: mode), packet.count == 12 else { return nil }
        let bytes = [UInt8](packet)
        let adr = Int(bytes[0] & 0x0f)
        guard adr == 1 else { return nil }
        let control = Int(bytes[0] >> 4)
        let track = decodeBCD(bytes[1])
        let index = decodeBCD(bytes[2])
        let relative = MSFAddress(
            minute: decodeBCD(bytes[3]), second: decodeBCD(bytes[4]), frame: decodeBCD(bytes[5])
        )
        let absolute = MSFAddress(
            minute: decodeBCD(bytes[7]), second: decodeBCD(bytes[8]), frame: decodeBCD(bytes[9])
        )
        let expected = UInt16(bytes[10]) << 8 | UInt16(bytes[11])
        return SubQPosition(
            lba: lba, control: control, adr: adr, track: track, index: index,
            relativeMSF: relative, absoluteMSF: absolute,
            crcValid: crc(bytes.prefix(10)) == expected
        )
    }

    static func qPacket(from sectorData: Data, mode: SubchannelReadMode) -> Data? {
        switch mode {
        case .none:
            return nil
        case .q:
            guard sectorData.count == 16 else { return nil }
            return sectorData.prefix(12)
        case .rawPW:
            guard sectorData.count == 96 else { return nil }
            let raw = [UInt8](sectorData)
            var q = [UInt8](repeating: 0, count: 12)
            for byteIndex in 0..<12 {
                for bitIndex in 0..<8 {
                    let qBit = (raw[byteIndex * 8 + bitIndex] >> 6) & 1
                    q[byteIndex] |= qBit << (7 - bitIndex)
                }
            }
            return Data(q)
        }
    }

    static func crc<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var value: UInt16 = 0
        for byte in bytes {
            value ^= UInt16(byte) << 8
            for _ in 0..<8 {
                value = (value & 0x8000) != 0 ? (value << 1) ^ 0x1021 : value << 1
            }
        }
        return ~value
    }

    static func encodeBCD(_ value: Int) -> UInt8 {
        UInt8(((value / 10) << 4) | (value % 10))
    }

    private static func decodeBCD(_ value: UInt8) -> Int {
        let upper = Int(value >> 4)
        let lower = Int(value & 0x0f)
        return upper <= 9 && lower <= 9 ? upper * 10 + lower : Int(value)
    }
}

actor SubQAnalyzer {
    typealias ProgressHandler = @Sendable (_ completed: Int64, _ total: Int64) async -> Void
    private let transport: any MMCTransport

    init(transport: any MMCTransport = BSDMMCTransport()) {
        self.transport = transport
    }

    func analyze(
        snapshot: DiscSnapshot,
        preferredMode: SubchannelReadMode,
        progress: @escaping ProgressHandler
    ) async throws -> SubQAnalysisResult {
        let capabilities = transport.probe(snapshot: snapshot)
        let mode: SubchannelReadMode
        if preferredMode == .rawPW, capabilities.canReadRawSubchannel {
            mode = .rawPW
        } else if capabilities.canReadSubchannelQ {
            mode = .q
        } else if capabilities.canReadRawSubchannel {
            mode = .rawPW
        } else {
            throw CDMError.mmcCommandFailed(command: "READ CD Subchannel capability probe", code: ENOTSUP)
        }

        var transitions: [SubQPosition] = []
        var crcErrors: Int64 = 0
        var discontinuities: Int64 = 0
        var previous: SubQPosition?
        let chunkSize = 64
        var completed: Int64 = 0
        await progress(0, snapshot.totalFrames)
        while completed < snapshot.totalFrames {
            try Task.checkCancellation()
            let count = min(chunkSize, Int(snapshot.totalFrames - completed))
            let data = try transport.readSubchannel(
                snapshot: snapshot, startSector: completed, sectorCount: count, mode: mode
            )
            let stride = mode.bytesPerSector
            for index in 0..<count {
                let start = index * stride
                let sectorData = data.subdata(in: start..<(start + stride))
                guard let row = SubQParser.parse(sectorData: sectorData, mode: mode, lba: completed + Int64(index)) else { continue }
                if !row.crcValid { crcErrors += 1 }
                if let previous,
                   row.absoluteMSF.lba != previous.absoluteMSF.lba + 1 {
                    discontinuities += 1
                }
                if previous == nil || previous!.track != row.track || previous!.index != row.index || previous!.adr != row.adr || previous!.control != row.control {
                    transitions.append(row)
                }
                previous = row
            }
            completed += Int64(count)
            await progress(completed, snapshot.totalFrames)
        }

        let mcn = try? transport.readMCN(snapshot: snapshot)
        var isrc: [Int: String] = [:]
        for track in snapshot.tracks {
            if let value = try? transport.readISRC(track: track.number, snapshot: snapshot) {
                isrc[track.number] = value
            }
        }
        return SubQAnalysisResult(
            mode: mode, transitions: transitions, sectorCount: snapshot.totalFrames,
            crcErrorCount: crcErrors, timeDiscontinuityCount: discontinuities,
            mediaCatalogNumber: mcn, isrcByTrack: isrc
        )
    }
}
