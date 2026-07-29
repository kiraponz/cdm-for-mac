import Foundation

enum SectorModeDetector {
    private static let sync: [UInt8] = [0x00] + Array(repeating: 0xFF, count: 10) + [0x00]

    static func detect(in sector: Data, isDataTrack: Bool) -> TrackMode {
        guard isDataTrack else { return .audio }
        guard sector.count >= Int(CDConstants.rawSectorSize),
              Array(sector.prefix(sync.count)) == sync else {
            return .dataUnknown
        }
        switch sector[15] {
        case 1: return .mode1
        case 2: return .mode2
        default: return .dataUnknown
        }
    }
}

struct ParsedTOC: Equatable, Sendable {
    let sessionCount: Int
    let tracks: [DiscTrack]
    let leadOutLBA: Int64
}

enum CDTOCParser {
    private struct Descriptor {
        let session: Int
        let control: UInt8
        let adr: UInt8
        let point: UInt8
        let pMSF: MSFAddress
    }

    static func parse(_ data: Data) throws -> ParsedTOC {
        guard data.count >= 4 else { throw CDMError.invalidTOC("headerが短すぎます") }
        let declaredSize = Int(data[0]) << 8 | Int(data[1])
        let totalSize = declaredSize + 2
        guard totalSize <= data.count, totalSize >= 4 else {
            throw CDMError.invalidTOC("lengthが不正です")
        }
        guard (totalSize - 4) % 11 == 0 else {
            throw CDMError.invalidTOC("descriptor sizeが不正です")
        }

        let firstSession = Int(data[2])
        let lastSession = Int(data[3])
        guard firstSession > 0, lastSession >= firstSession else {
            throw CDMError.invalidTOC("session番号が不正です")
        }

        var descriptors: [Descriptor] = []
        var offset = 4
        while offset + 11 <= totalSize {
            let controlAndADR = data[offset + 1]
            descriptors.append(
                Descriptor(
                    session: Int(data[offset]),
                    control: controlAndADR & 0x0F,
                    adr: (controlAndADR >> 4) & 0x0F,
                    point: data[offset + 3],
                    pMSF: MSFAddress(
                        minute: Int(data[offset + 8]),
                        second: Int(data[offset + 9]),
                        frame: Int(data[offset + 10])
                    )
                )
            )
            offset += 11
        }

        let trackDescriptors = descriptors
            .filter { $0.adr == 1 && (1...99).contains(Int($0.point)) }
            .sorted {
                if $0.session != $1.session { return $0.session < $1.session }
                return $0.point < $1.point
            }
        guard !trackDescriptors.isEmpty else {
            throw CDMError.invalidTOC("track descriptorがありません")
        }

        var leadOutBySession: [Int: Int64] = [:]
        for descriptor in descriptors where descriptor.adr == 1 && descriptor.point == 0xA2 {
            leadOutBySession[descriptor.session] = descriptor.pMSF.lba
        }

        var tracks: [DiscTrack] = []
        for (index, descriptor) in trackDescriptors.enumerated() {
            let next = trackDescriptors.indices.contains(index + 1) ? trackDescriptors[index + 1] : nil
            let endLBA: Int64
            if let next, next.session == descriptor.session {
                endLBA = next.pMSF.lba
            } else if let sessionLeadOut = leadOutBySession[descriptor.session] {
                endLBA = sessionLeadOut
            } else {
                throw CDMError.invalidTOC("session \(descriptor.session) のlead-outがありません")
            }
            let startLBA = descriptor.pMSF.lba
            guard startLBA >= 0, endLBA >= startLBA else {
                throw CDMError.invalidTOC("track範囲が不正です")
            }
            let isData = descriptor.control & 0x04 != 0
            tracks.append(
                DiscTrack(
                    session: descriptor.session,
                    number: Int(descriptor.point),
                    mode: isData ? .dataUnknown : .audio,
                    startLBA: startLBA,
                    endLBA: endLBA,
                    digitalCopyPermitted: isData ? nil : descriptor.control & 0x02 != 0,
                    preEmphasis: isData ? nil : descriptor.control & 0x01 != 0
                )
            )
        }

        guard let finalLeadOut = leadOutBySession[lastSession] ?? tracks.last?.endLBA else {
            throw CDMError.invalidTOC("最終lead-outがありません")
        }
        return ParsedTOC(sessionCount: lastSession - firstSession + 1, tracks: tracks, leadOutLBA: finalLeadOut)
    }
}

enum CueSheetGenerator {
    static func make(snapshot: DiscSnapshot, imageFileName: String) throws -> String {
        guard !imageFileName.contains("\"") && !imageFileName.contains("\n") && !imageFileName.contains("\r") else {
            throw CDMError.invalidImageName
        }
        guard snapshot.sessionCount == 1 else {
            throw CDMError.multiSessionUnsupported(snapshot.sessionCount)
        }

        var lines = ["FILE \"\(imageFileName)\" BINARY"]
        for track in snapshot.tracks {
            guard let cueName = track.mode.cueName else {
                throw CDMError.trackModeUnknown(track.number)
            }
            let relative = MSFAddress(durationFrames: track.startLBA)
            lines.append(String(format: "  TRACK %02d %@", track.number, cueName))
            lines.append("    INDEX 01 \(relative.description)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

