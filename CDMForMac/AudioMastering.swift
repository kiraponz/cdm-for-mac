import Foundation

enum AudioMasteringInputKind: String, Codable, Sendable {
    case wave
    case rawCDDA
}

struct AudioMasteringTrack: Equatable, Sendable {
    let sourceURL: URL
    let kind: AudioMasteringInputKind
    var title: String
    var performer: String
}

struct AudioMasteringRequest: Equatable, Sendable {
    let tracks: [AudioMasteringTrack]
    let destinationImage: URL
    var discTitle: String
    var discPerformer: String
}

struct AudioMasteringOutput: Equatable, Sendable {
    let imageURL: URL
    let cueURL: URL
    let cdTextURL: URL

    var allURLs: [URL] { [imageURL, cueURL, cdTextURL] }

    static func make(destinationImage: URL) -> AudioMasteringOutput {
        let base = destinationImage.deletingPathExtension()
        return AudioMasteringOutput(
            imageURL: base.appendingPathExtension("img"),
            cueURL: base.appendingPathExtension("cue"),
            cdTextURL: base.appendingPathExtension("cdtext.json")
        )
    }
}

struct WavePCMDescriptor: Equatable, Sendable {
    let dataOffset: UInt64
    let dataByteCount: Int64
    let sampleRate: Int
    let channels: Int
    let bitsPerSample: Int
}

enum WavePCMParser {
    static func inspect(url: URL) throws -> WavePCMDescriptor {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw CDMError.invalidAudioMastering("\(url.lastPathComponent)を開けません") }
        defer { try? handle.close() }
        let header = try read(handle, offset: 0, count: 12)
        guard header.count == 12,
              String(data: header[0..<4], encoding: .ascii) == "RIFF",
              String(data: header[8..<12], encoding: .ascii) == "WAVE" else {
            throw CDMError.invalidAudioMastering("\(url.lastPathComponent)はRIFF/WAVEではありません")
        }
        let size = try regularFileSize(url)
        var offset: UInt64 = 12
        var format: (code: UInt16, channels: UInt16, rate: UInt32, bits: UInt16)?
        var dataChunk: (offset: UInt64, count: Int64)?
        while offset + 8 <= UInt64(size) {
            let chunkHeader = try read(handle, offset: offset, count: 8)
            guard chunkHeader.count == 8 else { break }
            let id = String(data: chunkHeader[0..<4], encoding: .ascii) ?? ""
            let chunkSize = Int64(littleUInt32(chunkHeader, 4))
            let payloadOffset = offset + 8
            guard chunkSize >= 0, payloadOffset + UInt64(chunkSize) <= UInt64(size) else {
                throw CDMError.invalidAudioMastering("\(url.lastPathComponent)のchunkサイズが不正です")
            }
            if id == "fmt " {
                let bytes = try read(handle, offset: payloadOffset, count: Int(min(chunkSize, 40)))
                guard bytes.count >= 16 else {
                    throw CDMError.invalidAudioMastering("\(url.lastPathComponent)のfmt chunkが短すぎます")
                }
                format = (littleUInt16(bytes, 0), littleUInt16(bytes, 2), littleUInt32(bytes, 4), littleUInt16(bytes, 14))
            } else if id == "data", dataChunk == nil {
                dataChunk = (payloadOffset, chunkSize)
            }
            offset = payloadOffset + UInt64(chunkSize + (chunkSize & 1))
        }
        guard let format, format.code == 1, format.channels == 2,
              format.rate == 44_100, format.bits == 16 else {
            throw CDMError.invalidAudioMastering("\(url.lastPathComponent)は44.1 kHz／16 bit／stereo PCMではありません")
        }
        guard let dataChunk, dataChunk.count > 0, dataChunk.count % 4 == 0 else {
            throw CDMError.invalidAudioMastering("\(url.lastPathComponent)のPCM data chunkが不正です")
        }
        return WavePCMDescriptor(
            dataOffset: dataChunk.offset, dataByteCount: dataChunk.count,
            sampleRate: Int(format.rate), channels: Int(format.channels), bitsPerSample: Int(format.bits)
        )
    }

    private static func read(_ handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }

    private static func regularFileSize(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw CDMError.invalidAudioMastering("\(url.lastPathComponent)は通常ファイルではありません")
        }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func littleUInt16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    private static func littleUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
}

actor AudioMasteringBuilder {
    typealias ProgressHandler = @Sendable (MasteringProgress) async -> Void

    private let fileManager: FileManager

    init(fileManager: FileManager = .default) { self.fileManager = fileManager }

    func create(request: AudioMasteringRequest, progress: @escaping ProgressHandler) async throws {
        guard !request.tracks.isEmpty, request.tracks.count <= 99 else {
            throw CDMError.invalidAudioMastering("1〜99個のトラックを選択してください")
        }
        let outputs = AudioMasteringOutput.make(destinationImage: request.destinationImage)
        try validateNames(outputs.allURLs)
        let sources = try request.tracks.map { try inspect($0) }
        let sourceBytes = sources.reduce(Int64(0)) { $0 + $1.byteCount }
        try ensureCapacity(for: outputs.imageURL, sourceBytes: sourceBytes)
        await progress(MasteringProgress(phase: .preparing, sourceBytes: sourceBytes))

        let token = UUID().uuidString
        let temporary = Dictionary(uniqueKeysWithValues: outputs.allURLs.map {
            ($0, $0.deletingLastPathComponent().appendingPathComponent(".\($0.lastPathComponent).\(token).partial"))
        })
        defer { temporary.values.forEach { try? fileManager.removeItem(at: $0) } }
        guard fileManager.createFile(atPath: temporary[outputs.imageURL]!.path, contents: nil) else {
            throw CDMError.writeFailed("一時IMGを作成できません")
        }
        let output = try FileHandle(forWritingTo: temporary[outputs.imageURL]!)
        defer { try? output.close() }

        var starts: [Int64] = []
        var currentSector: Int64 = 0
        await progress(MasteringProgress(phase: .building, sourceBytes: sourceBytes))
        for source in sources {
            try Task.checkCancellation()
            starts.append(currentSector)
            try copy(source: source, to: output)
            currentSector += source.sectorCount
        }
        try output.synchronize()
        try output.close()

        let cue = makeCue(imageName: outputs.imageURL.lastPathComponent, starts: starts)
        try cue.write(to: temporary[outputs.cueURL]!, atomically: false, encoding: .utf8)
        let metadata = CDTextMetadata(
            discTitle: request.discTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            discPerformer: request.discPerformer.trimmingCharacters(in: .whitespacesAndNewlines),
            tracks: request.tracks.map {
                CDTextTrack(
                    title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    performer: $0.performer.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(metadata).write(to: temporary[outputs.cdTextURL]!)
        await progress(MasteringProgress(phase: .finalizing, sourceBytes: sourceBytes))
        try Task.checkCancellation()
        try installAtomically(temporary: temporary, token: token)
    }

    private struct Source {
        let url: URL
        let kind: AudioMasteringInputKind
        let dataOffset: UInt64
        let byteCount: Int64
        let sectorCount: Int64
    }

    private func inspect(_ track: AudioMasteringTrack) throws -> Source {
        switch track.kind {
        case .wave:
            let wave = try WavePCMParser.inspect(url: track.sourceURL)
            return Source(
                url: track.sourceURL, kind: .wave, dataOffset: wave.dataOffset,
                byteCount: wave.dataByteCount,
                sectorCount: (wave.dataByteCount + CDConstants.rawSectorSize - 1) / CDConstants.rawSectorSize
            )
        case .rawCDDA:
            let attributes = try fileManager.attributesOfItem(atPath: track.sourceURL.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0, size % CDConstants.rawSectorSize == 0 else {
                throw CDMError.invalidAudioMastering("\(track.sourceURL.lastPathComponent)は2352-byte sectorに整列していません")
            }
            return Source(url: track.sourceURL, kind: .rawCDDA, dataOffset: 0, byteCount: size, sectorCount: size / CDConstants.rawSectorSize)
        }
    }

    private func copy(source: Source, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: source.url)
        defer { try? input.close() }
        try input.seek(toOffset: source.dataOffset)
        var remaining = source.byteCount
        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(min(remaining, 256 * 1_024))
            guard var data = try input.read(upToCount: count), data.count == count else {
                throw CDMError.invalidAudioMastering("\(source.url.lastPathComponent)を最後まで読めません")
            }
            if source.kind == .wave {
                data.withUnsafeMutableBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    for index in stride(from: 0, to: bytes.count, by: 2) {
                        let first = bytes[index]
                        bytes[index] = bytes[index + 1]
                        bytes[index + 1] = first
                    }
                }
            }
            try output.write(contentsOf: data)
            remaining -= Int64(count)
        }
        let padded = source.sectorCount * CDConstants.rawSectorSize - source.byteCount
        if padded > 0 { try output.write(contentsOf: Data(repeating: 0, count: Int(padded))) }
    }

    private func makeCue(imageName: String, starts: [Int64]) -> String {
        var lines = ["FILE \"\(imageName)\" BINARY"]
        for (index, start) in starts.enumerated() {
            lines.append(String(format: "  TRACK %02d AUDIO", index + 1))
            lines.append("    INDEX 01 \(MSFAddress(durationFrames: start).description)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func validateNames(_ urls: [URL]) throws {
        guard !urls.contains(where: { $0.lastPathComponent.contains("\"") || $0.lastPathComponent.contains("\n") || $0.lastPathComponent.contains("\r") }) else {
            throw CDMError.invalidImageName
        }
    }

    private func ensureCapacity(for destination: URL, sourceBytes: Int64) throws {
        let values = try destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let available = values.volumeAvailableCapacityForImportantUsage ?? 0
        let required = sourceBytes + max(32 * 1_024 * 1_024, sourceBytes / 20)
        guard available == 0 || available >= required else {
            throw CDMError.insufficientSpace(required: required, available: available)
        }
    }

    private func installAtomically(temporary: [URL: URL], token: String) throws {
        let destinations = temporary.keys.sorted { $0.path < $1.path }
        var backups: [URL: URL] = [:]
        var installed: [URL] = []
        do {
            for destination in destinations where fileManager.fileExists(atPath: destination.path) {
                let backup = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(token).backup")
                try fileManager.moveItem(at: destination, to: backup)
                backups[destination] = backup
            }
            for destination in destinations {
                try fileManager.moveItem(at: temporary[destination]!, to: destination)
                installed.append(destination)
            }
            backups.values.forEach { try? fileManager.removeItem(at: $0) }
        } catch {
            installed.forEach { try? fileManager.removeItem(at: $0) }
            for (destination, backup) in backups { try? fileManager.moveItem(at: backup, to: destination) }
            throw CDMError.writeFailed(error.localizedDescription)
        }
    }
}
