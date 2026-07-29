import Darwin
import Foundation

enum TrackOutputFormat: Equatable, Sendable {
    case wave
    case iso2048
    case raw2352

    var displayName: String {
        switch self {
        case .wave: "WAV"
        case .iso2048: "ISO (2048-byte)"
        case .raw2352: "Raw (2352-byte)"
        }
    }

    var bytesPerSector: Int64 {
        switch self {
        case .wave, .raw2352: CDConstants.rawSectorSize
        case .iso2048: 2_048
        }
    }
}

struct TrackExtractionProgress: Equatable, Sendable {
    let trackNumber: Int
    let completedSectors: Int64
    let totalSectors: Int64
    let bytesPerSector: Int64

    var fraction: Double {
        totalSectors > 0 ? Double(completedSectors) / Double(totalSectors) : 0
    }

    var completedBytes: Int64 { completedSectors * bytesPerSector }
}

struct TrackExtractionRequest: Equatable, Sendable {
    let track: DiscTrack
    let destination: URL
    let format: TrackOutputFormat
}

actor TrackExtractor {
    typealias SourceFactory = @Sendable (DiscSnapshot) throws -> any SectorSource
    typealias Verifier = @Sendable () async throws -> String
    typealias ProgressHandler = @Sendable (TrackExtractionProgress) async -> Void
    typealias DiagnosticHandler = @Sendable (LogSeverity, String) async -> Void

    private let sourceFactory: SourceFactory
    private let fileManager: FileManager
    private let availableCapacityOverride: Int64?
    private let mmcTransport: any MMCTransport

    init(
        sourceFactory: @escaping SourceFactory = { try POSIXRawSectorSource(url: $0.rawDeviceURL) },
        fileManager: FileManager = .default,
        availableCapacityOverride: Int64? = nil,
        mmcTransport: any MMCTransport = BSDMMCTransport()
    ) {
        self.sourceFactory = sourceFactory
        self.fileManager = fileManager
        self.availableCapacityOverride = availableCapacityOverride
        self.mmcTransport = mmcTransport
    }

    func extract(
        snapshot: DiscSnapshot,
        request: TrackExtractionRequest,
        settings: ReadSettings,
        verifyFingerprint: @escaping Verifier,
        progress: @escaping ProgressHandler,
        diagnostic: @escaping DiagnosticHandler = { _, _ in }
    ) async throws {
        let settings = settings.normalized
        try validate(snapshot: snapshot, request: request)

        let payloadBytes = request.track.lengthFrames * request.format.bytesPerSector
        if request.format == .wave, payloadBytes > Int64(UInt32.max) {
            throw CDMError.waveFileTooLarge(payloadBytes)
        }
        let outputBytes = payloadBytes + (request.format == .wave ? 44 : 0)
        let available = try availableCapacity(at: request.destination.deletingLastPathComponent())
        let required = outputBytes + max(16 * 1_024 * 1_024, outputBytes / 100)
        guard available >= required else {
            throw CDMError.insufficientSpace(required: required, available: available)
        }

        let token = UUID().uuidString
        let temporary = request.destination.deletingLastPathComponent()
            .appendingPathComponent(".\(request.destination.lastPathComponent).\(token).partial")
        defer { try? fileManager.removeItem(at: temporary) }

        guard fileManager.createFile(atPath: temporary.path, contents: nil) else {
            throw CDMError.writeFailed("トラック一時ファイルを作成できません")
        }
        let output: FileHandle
        do {
            output = try FileHandle(forWritingTo: temporary)
        } catch {
            throw CDMError.writeFailed(error.localizedDescription)
        }
        var outputIsOpen = true
        defer { if outputIsOpen { try? output.close() } }

        if request.format == .wave {
            try write(Data(repeating: 0, count: 44), to: output)
        }

        let capabilities = mmcTransport.probe(snapshot: snapshot)
        let selection = try SectorSourceSelector.select(
            method: settings.readMethod,
            snapshot: snapshot,
            capabilities: capabilities,
            mmcTransport: mmcTransport,
            posixFactory: sourceFactory
        )
        let source = selection.source
        if selection.usesMMC {
            await diagnostic(.info, "MMC transport: \(capabilities.diagnostic)")
            if selection.hasAutomaticFallback {
                await diagnostic(.info, "自動読取り: MMC失敗時はPOSIX rawで該当sectorを救済します")
            }
            if settings.readSpeed != .automatic {
                try mmcTransport.setReadSpeed(settings.readSpeed, snapshot: snapshot)
                await diagnostic(.info, "読取り速度を\(settings.readSpeed.displayName)に設定しました")
            }
        } else if settings.readMethod == .automatic {
            await diagnostic(.warning, "IOKit READ CDを利用できないためPOSIX rawへフォールバックします")
        }
        let total = request.track.lengthFrames
        var completed: Int64 = 0
        await diagnostic(
            .info,
            "Track \(request.track.number) 読取り開始: LBA \(request.track.startLBA), \(total) sectors, \(request.format.displayName)"
        )
        await progress(TrackExtractionProgress(
            trackNumber: request.track.number,
            completedSectors: 0,
            totalSectors: total,
            bytesPerSector: request.format.bytesPerSector
        ))

        while completed < total {
            try Task.checkCancellation()
            let startSector = request.track.startLBA + completed
            let count = min(settings.chunkSectorCount, Int(total - completed))
            let raw: Data
            do {
                raw = try await readWithRetry(
                    source: source,
                    startSector: startSector,
                    count: count,
                    settings: settings,
                    diagnostic: diagnostic
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard settings.errorPolicy == .zeroFill else { throw error }
                await diagnostic(.warning, "Track \(request.track.number) LBA \(startSector)のチャンクをsector単位で救済します")
                raw = try await readSectorBySector(
                    source: source, track: request.track, startSector: startSector,
                    count: count, settings: settings, diagnostic: diagnostic
                )
            }
            let converted = try convert(
                raw,
                startSector: startSector,
                count: count,
                track: request.track,
                format: request.format,
                swapAudioChannels: settings.swapAudioChannels
            )
            try write(converted, to: output)
            if selection.usesMMC, settings.useC2Pointers, capabilities.canReadC2Pointers,
               let c2 = try? mmcTransport.readC2Pointers(snapshot: snapshot, startSector: startSector, sectorCount: count),
               c2.contains(where: { $0 != 0 }) {
                await diagnostic(.warning, "Track \(request.track.number) LBA \(startSector)〜\(startSector + Int64(count) - 1)でC2 error pointerを検出しました")
            }
            completed += Int64(count)
            if settings.verboseLogging {
                await diagnostic(
                    .info,
                    "Track \(request.track.number): LBA \(startSector), \(count) sectors, \(converted.count) bytes"
                )
            }
            await progress(TrackExtractionProgress(
                trackNumber: request.track.number,
                completedSectors: completed,
                totalSectors: total,
                bytesPerSector: request.format.bytesPerSector
            ))
        }

        if request.format == .wave {
            do {
                try output.seek(toOffset: 0)
                try output.write(contentsOf: WaveHeader.make(dataByteCount: payloadBytes))
            } catch {
                throw CDMError.writeFailed(error.localizedDescription)
            }
        }
        do {
            try output.synchronize()
            try output.close()
            outputIsOpen = false
        } catch {
            throw CDMError.writeFailed(error.localizedDescription)
        }

        try Task.checkCancellation()
        let fingerprint = try await verifyFingerprint()
        guard fingerprint == snapshot.fingerprint else { throw CDMError.mediaChanged }
        try Task.checkCancellation()
        try installAtomically(temporary: temporary, destination: request.destination, token: token)
        await diagnostic(.success, "Track \(request.track.number) 読取り完了: \(outputBytes) bytes")
    }

    private func validate(snapshot: DiscSnapshot, request: TrackExtractionRequest) throws {
        guard request.track.lengthFrames > 0,
              request.track.startLBA >= 0,
              request.track.endLBA <= snapshot.leadOutLBA else {
            throw CDMError.invalidTOC("トラック範囲が不正です")
        }
        switch (request.track.mode, request.format) {
        case (.audio, .wave), (.mode1, .iso2048), (.mode2, .iso2048), (.mode1, .raw2352), (.mode2, .raw2352), (.dataUnknown, .raw2352):
            break
        case (.dataUnknown, _):
            throw CDMError.trackModeUnknown(request.track.number)
        default:
            throw CDMError.incompatibleTrackFormat(track: request.track.number, format: request.format.displayName)
        }
    }

    private func convert(
        _ raw: Data,
        startSector: Int64,
        count: Int,
        track: DiscTrack,
        format: TrackOutputFormat,
        swapAudioChannels: Bool
    ) throws -> Data {
        let expected = count * Int(CDConstants.rawSectorSize)
        guard raw.count == expected else {
            throw CDMError.readFailed(sector: startSector, code: EIO)
        }
        switch format {
        case .raw2352:
            return raw
        case .wave:
            return swapAudioChannels ? Self.swappingStereoChannels(in: raw) : raw
        case .iso2048:
            var output = Data()
            output.reserveCapacity(count * 2_048)
            for index in 0..<count {
                let sectorLBA = startSector + Int64(index)
                let offset = index * Int(CDConstants.rawSectorSize)
                let sector = raw.subdata(in: offset..<(offset + Int(CDConstants.rawSectorSize)))
                output.append(try Self.userData(from: sector, expectedMode: track.mode, sector: sectorLBA))
            }
            return output
        }
    }

    static func userData(from sectorData: Data, expectedMode: TrackMode, sector lba: Int64) throws -> Data {
        guard sectorData.count == Int(CDConstants.rawSectorSize) else {
            throw CDMError.invalidRawSector(sector: lba)
        }
        let bytes = [UInt8](sectorData)
        let sync: [UInt8] = [0x00] + Array(repeating: 0xff, count: 10) + [0x00]
        guard Array(bytes[0..<12]) == sync else { throw CDMError.invalidRawSector(sector: lba) }

        switch expectedMode {
        case .mode1:
            guard bytes[15] == 1 else { throw CDMError.invalidRawSector(sector: lba) }
            return sectorData.subdata(in: 16..<2_064)
        case .mode2:
            guard bytes[15] == 2 else { throw CDMError.invalidRawSector(sector: lba) }
            guard bytes[16..<20].elementsEqual(bytes[20..<24]) else {
                throw CDMError.invalidRawSector(sector: lba)
            }
            guard bytes[18] & 0x20 == 0 else { throw CDMError.mode2Form2Unsupported(sector: lba) }
            return sectorData.subdata(in: 24..<2_072)
        default:
            throw CDMError.incompatibleTrackFormat(track: 0, format: "ISO")
        }
    }

    static func swappingStereoChannels(in data: Data) -> Data {
        var bytes = [UInt8](data)
        guard bytes.count >= 4 else { return data }
        for offset in stride(from: 0, through: bytes.count - 4, by: 4) {
            bytes.swapAt(offset, offset + 2)
            bytes.swapAt(offset + 1, offset + 3)
        }
        return Data(bytes)
    }

    private func readWithRetry(
        source: any SectorSource,
        startSector: Int64,
        count: Int,
        settings: ReadSettings,
        diagnostic: @escaping DiagnosticHandler
    ) async throws -> Data {
        var lastError: Error = CDMError.readFailed(sector: startSector, code: EIO)
        for attempt in 0...settings.retryCount {
            try Task.checkCancellation()
            do {
                let data = try source.read(startSector: startSector, sectorCount: count)
                if let recovering = source as? RecoveringSectorSource {
                    for event in recovering.takeEvents() {
                        await diagnostic(
                            .warning,
                            "LBA \(event.startSector)〜\(event.startSector + Int64(event.sectorCount) - 1): " +
                                "MMC読取り失敗のためPOSIX rawへ切替えました（\(event.primaryError)）"
                        )
                    }
                }
                return data
            } catch {
                lastError = error
                guard attempt < settings.retryCount else { break }
                await diagnostic(
                    .warning,
                    "LBA \(startSector) 読取り失敗。再試行 \(attempt + 1)/\(settings.retryCount): \(error.localizedDescription)"
                )
                if settings.retryDelayMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(settings.retryDelayMilliseconds))
                }
            }
        }
        if count > 1 {
            let firstCount = count / 2
            let secondCount = count - firstCount
            await diagnostic(
                .warning,
                "LBA \(startSector)〜\(startSector + Int64(count) - 1)を分割して再読取りします（\(lastError.localizedDescription)）"
            )
            let first = try await readWithRetry(
                source: source, startSector: startSector, count: firstCount,
                settings: settings, diagnostic: diagnostic
            )
            let second = try await readWithRetry(
                source: source, startSector: startSector + Int64(firstCount), count: secondCount,
                settings: settings, diagnostic: diagnostic
            )
            var data = Data(capacity: first.count + second.count)
            data.append(first)
            data.append(second)
            return data
        }
        throw lastError
    }

    private func readSectorBySector(
        source: any SectorSource,
        track: DiscTrack,
        startSector: Int64,
        count: Int,
        settings: ReadSettings,
        diagnostic: @escaping DiagnosticHandler
    ) async throws -> Data {
        var result = Data()
        result.reserveCapacity(count * Int(CDConstants.rawSectorSize))
        for offset in 0..<count {
            let lba = startSector + Int64(offset)
            do {
                result.append(try await readWithRetry(
                    source: source, startSector: lba, count: 1,
                    settings: settings, diagnostic: diagnostic
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                await diagnostic(.error, "Track \(track.number) LBA \(lba)をゼロ埋めして継続します: \(error.localizedDescription)")
                result.append(SyntheticRawSector.make(mode: track.mode, lba: lba))
            }
        }
        return result
    }

    private func write(_ data: Data, to output: FileHandle) throws {
        do {
            try output.write(contentsOf: data)
        } catch {
            throw CDMError.writeFailed(error.localizedDescription)
        }
    }

    private func availableCapacity(at directory: URL) throws -> Int64 {
        if let availableCapacityOverride { return availableCapacityOverride }
        do {
            let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let capacity = values.volumeAvailableCapacityForImportantUsage { return capacity }
            let attributes = try fileManager.attributesOfFileSystem(forPath: directory.path)
            if let value = attributes[.systemFreeSize] as? NSNumber { return value.int64Value }
        } catch {
            throw CDMError.writeFailed(error.localizedDescription)
        }
        throw CDMError.writeFailed("保存先の空き容量を取得できません")
    }

    private func installAtomically(temporary: URL, destination: URL, token: String) throws {
        let backup = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(token).backup")
        let existed = fileManager.fileExists(atPath: destination.path)
        var backedUp = false
        do {
            if existed {
                try fileManager.moveItem(at: destination, to: backup)
                backedUp = true
            }
            try fileManager.moveItem(at: temporary, to: destination)
            if backedUp { try? fileManager.removeItem(at: backup) }
        } catch {
            if fileManager.fileExists(atPath: destination.path) { try? fileManager.removeItem(at: destination) }
            if backedUp { try? fileManager.moveItem(at: backup, to: destination) }
            throw CDMError.writeFailed(error.localizedDescription)
        }
    }
}

enum WaveHeader {
    static func make(dataByteCount: Int64) throws -> Data {
        guard dataByteCount >= 0, dataByteCount <= Int64(UInt32.max) - 36 else {
            throw CDMError.waveFileTooLarge(dataByteCount)
        }
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(dataByteCount) + 36, to: &data)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16), to: &data)
        append(UInt16(1), to: &data)
        append(UInt16(2), to: &data)
        append(UInt32(44_100), to: &data)
        append(UInt32(44_100 * 2 * 2), to: &data)
        append(UInt16(4), to: &data)
        append(UInt16(16), to: &data)
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(dataByteCount), to: &data)
        return data
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}
