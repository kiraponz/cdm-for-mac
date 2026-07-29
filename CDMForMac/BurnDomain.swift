import Foundation

enum BurnInputKind: String, Sendable {
    case cue = "CUE/IMG"
    case iso = "ISO"
    case advanced = "CDM高度イメージ"
}

struct CDTextTrack: Codable, Equatable, Sendable {
    var title: String
    var performer: String
    var songwriter: String = ""
    var composer: String = ""
    var arranger: String = ""
    var isrc: String = ""
}

struct CDTextMetadata: Codable, Equatable, Sendable {
    var language = "ja"
    var discTitle: String
    var discPerformer: String
    var songwriter: String = ""
    var composer: String = ""
    var arranger: String = ""
    var message: String = ""
    var mcn: String = ""
    var tracks: [CDTextTrack]

    var isEmpty: Bool {
        [discTitle, discPerformer, songwriter, composer, arranger, message, mcn].allSatisfy(\.isEmpty)
            && tracks.allSatisfy {
                [$0.title, $0.performer, $0.songwriter, $0.composer, $0.arranger, $0.isrc].allSatisfy(\.isEmpty)
            }
    }
}

struct CueIndex: Equatable, Sendable {
    let number: Int
    let frameOffset: Int64
}

struct CueTrackEntry: Equatable, Sendable {
    let number: Int
    let mode: TrackMode
    let indices: [CueIndex]

    var index01: Int64? { indices.first(where: { $0.number == 1 })?.frameOffset }
}

struct CueDocument: Equatable, Sendable {
    let dataFileName: String
    let tracks: [CueTrackEntry]

    static func parse(_ text: String) throws -> CueDocument {
        var dataFileName: String?
        var tracks: [CueTrackEntry] = []
        var currentNumber: Int?
        var currentMode: TrackMode?
        var currentIndices: [CueIndex] = []

        func finishTrack() throws {
            guard let number = currentNumber, let mode = currentMode else { return }
            guard currentIndices.contains(where: { $0.number == 1 }) else {
                throw CDMError.invalidCue("Track \(number) にINDEX 01がありません")
            }
            let indexNumbers = currentIndices.map(\.number)
            guard Set(indexNumbers).count == indexNumbers.count, indexNumbers == indexNumbers.sorted() else {
                throw CDMError.invalidCue("Track \(number) のINDEX順序または重複が不正です")
            }
            tracks.append(CueTrackEntry(number: number, mode: mode, indices: currentIndices))
            currentNumber = nil
            currentMode = nil
            currentIndices = []
        }

        for (lineNumber, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            if line.isEmpty || line.uppercased().hasPrefix("REM ") { continue }
            let upper = line.uppercased()
            if upper.hasPrefix("FILE ") {
                guard dataFileName == nil, currentNumber == nil, tracks.isEmpty else {
                    throw CDMError.invalidCue("FILEは1つだけ使用できます（\(lineNumber + 1)行）")
                }
                dataFileName = try parseFile(line, lineNumber: lineNumber + 1)
            } else if upper.hasPrefix("TRACK ") {
                try finishTrack()
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count == 3, let number = Int(parts[1]), (1...99).contains(number) else {
                    throw CDMError.invalidCue("TRACK指定が不正です（\(lineNumber + 1)行）")
                }
                currentNumber = number
                switch parts[2].uppercased() {
                case "AUDIO": currentMode = .audio
                case "MODE1/2352": currentMode = .mode1
                case "MODE2/2352": currentMode = .mode2
                default: throw CDMError.invalidCue("未対応のTRACK形式です（\(parts[2])）")
                }
            } else if upper.hasPrefix("INDEX ") {
                guard currentNumber != nil else {
                    throw CDMError.invalidCue("TRACKより前にINDEXがあります（\(lineNumber + 1)行）")
                }
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count == 3, let number = Int(parts[1]), number == 0 || number == 1 else {
                    throw CDMError.invalidCue("INDEX指定が不正です（\(lineNumber + 1)行）")
                }
                currentIndices.append(CueIndex(number: number, frameOffset: try parseMSF(String(parts[2]), lineNumber: lineNumber + 1)))
            } else {
                throw CDMError.invalidCue("未対応の命令です（\(lineNumber + 1)行: \(line)）")
            }
        }
        try finishTrack()
        guard let dataFileName else { throw CDMError.invalidCue("FILEがありません") }
        guard !tracks.isEmpty else { throw CDMError.invalidCue("TRACKがありません") }
        for (offset, track) in tracks.enumerated() {
            guard track.number == offset + 1 else { throw CDMError.invalidCue("TRACK番号が連番ではありません") }
            if let index00 = track.indices.first(where: { $0.number == 0 })?.frameOffset,
               let index01 = track.index01, index00 > index01 {
                throw CDMError.invalidCue("Track \(track.number) のINDEX 00がINDEX 01より後です")
            }
        }
        let starts = try tracks.map { try unwrap($0.index01, error: CDMError.invalidCue("INDEX 01がありません")) }
        guard starts == starts.sorted(), Set(starts).count == starts.count else {
            throw CDMError.invalidCue("INDEX 01が昇順ではありません")
        }
        return CueDocument(dataFileName: dataFileName, tracks: tracks)
    }

    private static func parseFile(_ line: String, lineNumber: Int) throws -> String {
        let afterCommand = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
        guard afterCommand.first == "\"" else {
            throw CDMError.invalidCue("FILE名は引用符で囲んでください（\(lineNumber)行）")
        }
        guard let firstQuote = line.firstIndex(of: "\""),
              let lastQuote = line.lastIndex(of: "\""), firstQuote != lastQuote else {
            throw CDMError.invalidCue("FILE名は引用符で囲んでください（\(lineNumber)行）")
        }
        let suffix = line[line.index(after: lastQuote)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard suffix.uppercased() == "BINARY" else {
            throw CDMError.invalidCue("FILEはBINARYのみ対応しています（\(lineNumber)行）")
        }
        let name = String(line[line.index(after: firstQuote)..<lastQuote])
        guard !name.isEmpty, !name.contains("\""), !name.contains("\n"), !name.contains("\r") else {
            throw CDMError.invalidCue("FILE名が不正です（\(lineNumber)行）")
        }
        let path = NSString(string: name)
        guard !path.isAbsolutePath, !path.pathComponents.contains(".."), !name.contains(":") else {
            throw CDMError.invalidCue("FILEはCUEと同じフォルダ内の相対パスにしてください")
        }
        return name
    }

    private static func parseMSF(_ value: String, lineNumber: Int) throws -> Int64 {
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let minute = Int64(parts[0]), let second = Int64(parts[1]), let frame = Int64(parts[2]),
              minute >= 0, (0..<60).contains(second), (0..<75).contains(frame) else {
            throw CDMError.invalidCue("MSFが不正です（\(lineNumber)行）")
        }
        return (minute * 60 + second) * CDConstants.framesPerSecond + frame
    }

    private static func unwrap<T>(_ value: T?, error: Error) throws -> T {
        guard let value else { throw error }
        return value
    }
}

struct BurnImagePlan: Equatable, Sendable {
    let layoutURL: URL
    let dataURL: URL
    let kind: BurnInputKind
    let trackCount: Int
    let dataByteCount: Int64
    let requiredBlocks: Int64
    let trackModes: [TrackMode]
    let advancedImage: AdvancedImageSet?
    let cdText: CDTextMetadata?

    static func inspect(url: URL, fileManager: FileManager = .default) throws -> BurnImagePlan {
        switch url.pathExtension.lowercased() {
        case "cue":
            let text: String
            do { text = try String(contentsOf: url, encoding: .utf8) }
            catch { throw CDMError.invalidCue(error.localizedDescription) }
            let document = try CueDocument.parse(text)
            let dataURL = url.deletingLastPathComponent().appendingPathComponent(document.dataFileName)
            let size = try regularFileSize(dataURL, fileManager: fileManager)
            guard size > 0 else { throw CDMError.invalidCue("参照イメージが空です") }
            guard size % CDConstants.rawSectorSize == 0 else { throw CDMError.invalidSectorAlignment(size) }
            let blocks = size / CDConstants.rawSectorSize
            guard document.tracks.allSatisfy({ ($0.index01 ?? blocks) < blocks }) else {
                throw CDMError.invalidCue("INDEX 01がイメージ末尾以降です")
            }
            return BurnImagePlan(
                layoutURL: url, dataURL: dataURL, kind: .cue, trackCount: document.tracks.count,
                dataByteCount: size, requiredBlocks: blocks, trackModes: document.tracks.map(\.mode),
                advancedImage: nil, cdText: try loadCDText(beside: url, trackCount: document.tracks.count, fileManager: fileManager)
            )
        case "iso":
            let size = try regularFileSize(url, fileManager: fileManager)
            guard size > 0, size % 2_048 == 0 else {
                throw CDMError.unsupportedBurnInput("ISOサイズが2048-byte sectorに整列していません")
            }
            return BurnImagePlan(
                layoutURL: url, dataURL: url, kind: .iso, trackCount: 1,
                dataByteCount: size, requiredBlocks: size / 2_048, trackModes: [.mode1],
                advancedImage: nil, cdText: nil
            )
        case "json" where url.lastPathComponent.hasSuffix(".cdm.json"):
            let imageSet = try AdvancedImageSet.inspect(metadataURL: url, fileManager: fileManager)
            guard imageSet.subchannelURL?.pathExtension.lowercased() == "sub",
                  imageSet.manifest.subchannelBytesPerSector == 96 else {
                throw CDMError.invalidAdvancedImage("raw P-Wの.subを含む高度イメージだけを書戻せます")
            }
            let modes = try imageSet.manifest.tracks.map { track -> TrackMode in
                switch track.mode.lowercased() {
                case "audio": return .audio
                case "mode 1": return .mode1
                case "mode 2": return .mode2
                default: throw CDMError.invalidAdvancedImage("Track \(track.number)のmodeを解釈できません")
                }
            }
            return BurnImagePlan(
                layoutURL: url, dataURL: imageSet.imageURL, kind: .advanced,
                trackCount: imageSet.manifest.tracks.count,
                dataByteCount: imageSet.manifest.leadOutLBA * CDConstants.rawSectorSize,
                requiredBlocks: imageSet.manifest.leadOutLBA,
                trackModes: modes, advancedImage: imageSet,
                cdText: try loadCDText(beside: url, trackCount: imageSet.manifest.tracks.count, fileManager: fileManager)
            )
        default:
            throw CDMError.unsupportedBurnInput(url.pathExtension.isEmpty ? "拡張子なし" : url.pathExtension)
        }
    }

    static func cdTextURL(beside layoutURL: URL) -> URL {
        if layoutURL.lastPathComponent.hasSuffix(".cdm.json") {
            return layoutURL.deletingPathExtension().deletingPathExtension().appendingPathExtension("cdtext.json")
        }
        return layoutURL.deletingPathExtension().appendingPathExtension("cdtext.json")
    }

    private static func loadCDText(beside layoutURL: URL, trackCount: Int, fileManager: FileManager) throws -> CDTextMetadata? {
        let url = cdTextURL(beside: layoutURL)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        do {
            let value = try JSONDecoder().decode(CDTextMetadata.self, from: Data(contentsOf: url))
            guard value.tracks.isEmpty || value.tracks.count == trackCount else {
                throw CDMError.invalidCDText("トラック数がレイアウトと一致しません")
            }
            return value.isEmpty ? nil : value
        } catch let error as CDMError { throw error }
        catch { throw CDMError.invalidCDText(error.localizedDescription) }
    }

    private static func regularFileSize(_ url: URL, fileManager: FileManager) throws -> Int64 {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw CDMError.writeFailed("参照ファイルが見つかりません: \(url.lastPathComponent)")
        }
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}

enum BurnStrategy: String, CaseIterable, Sendable {
    case automatic
    case sao
    case tao

    var displayName: String {
        switch self {
        case .automatic: "自動"
        case .sao: "Session-at-Once"
        case .tao: "Track-at-Once"
        }
    }
}

struct BurnSettings: Equatable, Sendable {
    var requestedSpeedKB: Double? = nil
    var verify = true
    var testWrite = false
    var underrunProtection = true
    var ejectWhenFinished = true
    var strategy: BurnStrategy = .automatic
    var appendSession = false
    var leaveAppendable = false
}

struct BurnMediaSnapshot: Equatable, Sendable {
    let mediaType: String
    let isBlank: Bool
    let isErasable: Bool
    let isOverwritable: Bool
    let isAppendable: Bool
    let freeBlocks: Int64
    let burnSpeedsKB: [Double]
}

enum BurnPhase: String, Equatable, Sendable {
    case preparing, openingSession, openingTrack, writing, closingTrack, closingSession, finishing, verifying, done, failed, erasing

    var displayName: String {
        switch self {
        case .preparing: "準備中"
        case .openingSession: "セッション開始中"
        case .openingTrack: "トラック開始中"
        case .writing: "書込み中"
        case .closingTrack: "トラック終了中"
        case .closingSession: "セッション終了中"
        case .finishing: "仕上げ中"
        case .verifying: "検証中"
        case .done: "完了"
        case .failed: "失敗"
        case .erasing: "消去中"
        }
    }
}

struct BurnProgress: Equatable, Sendable {
    let phase: BurnPhase
    let fraction: Double
    let currentTrack: Int?
    let totalTracks: Int?
    let speedX: Double?
}

enum DiscEraseType: String, Sendable {
    case quick
    case complete

    var displayName: String { self == .quick ? "高速消去" : "完全消去" }
}
