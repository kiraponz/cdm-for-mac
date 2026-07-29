import Darwin
import Foundation

protocol SectorSource: Sendable {
    func read(startSector: Int64, sectorCount: Int) throws -> Data
}

struct SectorFallbackEvent: Sendable {
    let startSector: Int64
    let sectorCount: Int
    let primaryError: String
}

/// Uses the raw block device when READ CD fails after capability probing.
/// Some USB bridges accept ordinary READ CD requests but reject the request
/// that ends immediately before lead-out. The block device can still return
/// those same 2352-byte sectors, so automatic mode keeps it as a live fallback.
final class RecoveringSectorSource: SectorSource, @unchecked Sendable {
    private let primary: any SectorSource
    private let fallback: any SectorSource
    private let lock = NSLock()
    private var events: [SectorFallbackEvent] = []

    init(primary: any SectorSource, fallback: any SectorSource) {
        self.primary = primary
        self.fallback = fallback
    }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        do {
            return try primary.read(startSector: startSector, sectorCount: sectorCount)
        } catch {
            let primaryDescription = error.localizedDescription
            do {
                let data = try fallback.read(startSector: startSector, sectorCount: sectorCount)
                lock.withLock {
                    events.append(SectorFallbackEvent(
                        startSector: startSector,
                        sectorCount: sectorCount,
                        primaryError: primaryDescription
                    ))
                }
                return data
            } catch {
                throw SectorFallbackFailure(
                    startSector: startSector,
                    sectorCount: sectorCount,
                    primaryError: primaryDescription,
                    fallbackError: error.localizedDescription
                )
            }
        }
    }

    func takeEvents() -> [SectorFallbackEvent] {
        lock.withLock {
            defer { events.removeAll(keepingCapacity: true) }
            return events
        }
    }
}

private struct SectorFallbackFailure: LocalizedError {
    let startSector: Int64
    let sectorCount: Int
    let primaryError: String
    let fallbackError: String

    var errorDescription: String? {
        "LBA \(startSector)（\(sectorCount) sectors）のMMC読取りとPOSIX raw救済に失敗しました" +
            "（MMC: \(primaryError) / POSIX: \(fallbackError)）。"
    }
}

struct SectorSourceSelection: Sendable {
    let source: any SectorSource
    let usesMMC: Bool
    let hasAutomaticFallback: Bool
}

enum SectorSourceSelector {
    typealias SourceFactory = @Sendable (DiscSnapshot) throws -> any SectorSource

    static func select(
        method: MMCReadMethod,
        snapshot: DiscSnapshot,
        capabilities: MMCCapabilities,
        mmcTransport: any MMCTransport,
        posixFactory: SourceFactory
    ) throws -> SectorSourceSelection {
        switch method {
        case .posixRaw:
            return SectorSourceSelection(
                source: try posixFactory(snapshot), usesMMC: false, hasAutomaticFallback: false
            )
        case .bsdMMC:
            guard capabilities.canReadMainChannel else {
                throw CDMError.mmcCommandFailed(command: "READ CD capability probe", code: ENOTSUP)
            }
            return SectorSourceSelection(
                source: MMCRawSectorSource(snapshot: snapshot, transport: mmcTransport),
                usesMMC: true,
                hasAutomaticFallback: false
            )
        case .automatic:
            guard capabilities.canReadMainChannel else {
                return SectorSourceSelection(
                    source: try posixFactory(snapshot), usesMMC: false, hasAutomaticFallback: false
                )
            }
            let primary = MMCRawSectorSource(snapshot: snapshot, transport: mmcTransport)
            guard let fallback = try? posixFactory(snapshot) else {
                return SectorSourceSelection(
                    source: primary, usesMMC: true, hasAutomaticFallback: false
                )
            }
            return SectorSourceSelection(
                source: RecoveringSectorSource(primary: primary, fallback: fallback),
                usesMMC: true,
                hasAutomaticFallback: true
            )
        }
    }
}

final class POSIXRawSectorSource: SectorSource, @unchecked Sendable {
    private var descriptor: Int32
    private let path: String
    private let lock = NSLock()

    init(url: URL) throws {
        path = url.path
        descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { throw CDMError.sourceUnavailable(path) }
    }

    deinit {
        close(descriptor)
    }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        let byteCount = sectorCount * Int(CDConstants.rawSectorSize)
        var bytes = [UInt8](repeating: 0, count: byteCount)
        var completedBytes = 0
        var didReopen = false
        let baseOffset = startSector * CDConstants.rawSectorSize

        while completedBytes < byteCount {
            let bytesIntoSector = completedBytes % Int(CDConstants.rawSectorSize)
            let requestBytes = min(
                byteCount - completedBytes,
                Int(CDConstants.rawSectorSize) - bytesIntoSector
            )
            let requestedOffset = off_t(baseOffset + Int64(completedBytes))
            guard lseek(descriptor, requestedOffset, SEEK_SET) == requestedOffset else {
                let code = errno
                if !didReopen {
                    close(descriptor)
                    descriptor = open(path, O_RDONLY)
                    didReopen = true
                    if descriptor >= 0 { continue }
                }
                let failedSector = startSector + Int64(completedBytes / Int(CDConstants.rawSectorSize))
                throw CDMError.readFailed(sector: failedSector, code: code)
            }
            let result = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(
                    descriptor,
                    buffer.baseAddress?.advanced(by: completedBytes),
                    requestBytes
                )
            }
            if result > 0 {
                completedBytes += result
                continue
            }

            let code = result < 0 ? errno : EIO
            if code == EINTR { continue }

            // Long optical-media reads can leave a USB bridge descriptor stale
            // after a transient error. Reopen once and resume at the first byte
            // that has not been returned instead of discarding a short read.
            if !didReopen {
                close(descriptor)
                descriptor = open(path, O_RDONLY)
                didReopen = true
                if descriptor >= 0 { continue }
            }

            let failedSector = startSector + Int64(completedBytes / Int(CDConstants.rawSectorSize))
            throw CDMError.readFailed(sector: failedSector, code: code)
        }
        return Data(bytes)
    }
}

actor DiscImager {
    typealias SourceFactory = @Sendable (DiscSnapshot) throws -> any SectorSource
    typealias Verifier = @Sendable () async throws -> String
    typealias ProgressHandler = @Sendable (ImageProgress) async -> Void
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

    func createImage(
        snapshot: DiscSnapshot,
        destination imageURL: URL,
        settings: ReadSettings = ReadSettings(),
        verifyFingerprint: @escaping Verifier,
        progress: @escaping ProgressHandler,
        diagnostic: @escaping DiagnosticHandler = { _, _ in }
    ) async throws {
        let settings = settings.normalized
        try validate(snapshot: snapshot, imageURL: imageURL)
        let cueURL = imageURL.deletingPathExtension().appendingPathExtension("cue")
        let available = try availableCapacity(at: imageURL.deletingLastPathComponent())
        let required = snapshot.totalBytes + max(16 * 1_024 * 1_024, snapshot.totalBytes / 100)
        guard available >= required else {
            throw CDMError.insufficientSpace(required: required, available: available)
        }

        let token = UUID().uuidString
        let directory = imageURL.deletingLastPathComponent()
        let temporaryImage = directory.appendingPathComponent(".\(imageURL.lastPathComponent).\(token).partial")
        let temporaryCue = directory.appendingPathComponent(".\(cueURL.lastPathComponent).\(token).partial")
        defer {
            try? fileManager.removeItem(at: temporaryImage)
            try? fileManager.removeItem(at: temporaryCue)
        }

        guard fileManager.createFile(atPath: temporaryImage.path, contents: nil) else {
            throw CDMError.writeFailed("一時ファイルを作成できません")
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
        let output: FileHandle
        do {
            output = try FileHandle(forWritingTo: temporaryImage)
        } catch {
            throw CDMError.writeFailed(error.localizedDescription)
        }
        defer { try? output.close() }

        let chunkSectors = settings.chunkSectorCount
        var completed: Int64 = 0
        await diagnostic(.info, "全体イメージ読取り: LBA 0, \(snapshot.totalFrames) sectors, raw 2352-byte")
        await progress(ImageProgress(completedSectors: 0, totalSectors: snapshot.totalFrames))

        while completed < snapshot.totalFrames {
            try Task.checkCancellation()
            let count = min(chunkSectors, Int(snapshot.totalFrames - completed))
            let data: Data
            do {
                data = try await readWithRetry(
                    source: source,
                    startSector: completed,
                    count: count,
                    settings: settings,
                    diagnostic: diagnostic
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard settings.errorPolicy == .zeroFill else { throw error }
                await diagnostic(.warning, "LBA \(completed)のチャンクをsector単位で救済します")
                data = try await readSectorBySector(
                    source: source, snapshot: snapshot, startSector: completed,
                    count: count, settings: settings, diagnostic: diagnostic
                )
            }
            do {
                try output.write(contentsOf: data)
            } catch {
                throw CDMError.writeFailed(error.localizedDescription)
            }
            if selection.usesMMC, settings.useC2Pointers, capabilities.canReadC2Pointers {
                if let c2 = try? mmcTransport.readC2Pointers(snapshot: snapshot, startSector: completed, sectorCount: count),
                   c2.contains(where: { $0 != 0 }) {
                    await diagnostic(.warning, "LBA \(completed)〜\(completed + Int64(count) - 1)でC2 error pointerを検出しました")
                }
            }
            completed += Int64(count)
            if settings.verboseLogging {
                await diagnostic(.info, "全体イメージ: LBA \(completed - Int64(count)), \(count) sectors, \(data.count) bytes")
            }
            await progress(ImageProgress(completedSectors: completed, totalSectors: snapshot.totalFrames))
        }
        try output.synchronize()
        try output.close()

        try Task.checkCancellation()
        let currentFingerprint = try await verifyFingerprint()
        guard currentFingerprint == snapshot.fingerprint else { throw CDMError.mediaChanged }

        let cue = try CueSheetGenerator.make(snapshot: snapshot, imageFileName: imageURL.lastPathComponent)
        do {
            try cue.write(to: temporaryCue, atomically: false, encoding: .utf8)
        } catch {
            throw CDMError.writeFailed(error.localizedDescription)
        }
        try Task.checkCancellation()
        try installAtomically(
            temporaryImage: temporaryImage,
            imageURL: imageURL,
            temporaryCue: temporaryCue,
            cueURL: cueURL,
            token: token
        )
    }

    private func validate(snapshot: DiscSnapshot, imageURL: URL) throws {
        guard snapshot.sessionCount == 1 else {
            throw CDMError.multiSessionUnsupported(snapshot.sessionCount)
        }
        if let track = snapshot.tracks.first(where: { $0.mode == .dataUnknown }) {
            throw CDMError.trackModeUnknown(track.number)
        }
        let name = imageURL.lastPathComponent
        guard !name.contains("\"") && !name.contains("\n") && !name.contains("\r") else {
            throw CDMError.invalidImageName
        }
        guard snapshot.mediaByteSize % CDConstants.rawSectorSize == 0 else {
            throw CDMError.invalidSectorAlignment(snapshot.mediaByteSize)
        }
        let expected = snapshot.totalBytes
        guard expected == snapshot.mediaByteSize else {
            throw CDMError.mediaSizeMismatch(expected: expected, actual: snapshot.mediaByteSize)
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

    private func syntheticSectors(snapshot: DiscSnapshot, startSector: Int64, count: Int) -> Data {
        var data = Data()
        data.reserveCapacity(count * Int(CDConstants.rawSectorSize))
        for offset in 0..<count {
            let lba = startSector + Int64(offset)
            let mode = snapshot.tracks.first(where: { lba >= $0.startLBA && lba < $0.endLBA })?.mode ?? .audio
            data.append(SyntheticRawSector.make(mode: mode, lba: lba))
        }
        return data
    }

    private func readSectorBySector(
        source: any SectorSource,
        snapshot: DiscSnapshot,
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
                await diagnostic(.error, "LBA \(lba)をゼロ埋めして継続します: \(error.localizedDescription)")
                result.append(syntheticSectors(snapshot: snapshot, startSector: lba, count: 1))
            }
        }
        return result
    }

    private func installAtomically(
        temporaryImage: URL,
        imageURL: URL,
        temporaryCue: URL,
        cueURL: URL,
        token: String
    ) throws {
        let imageBackup = imageURL.deletingLastPathComponent()
            .appendingPathComponent(".\(imageURL.lastPathComponent).\(token).backup")
        let cueBackup = cueURL.deletingLastPathComponent()
            .appendingPathComponent(".\(cueURL.lastPathComponent).\(token).backup")
        let imageExisted = fileManager.fileExists(atPath: imageURL.path)
        let cueExisted = fileManager.fileExists(atPath: cueURL.path)
        var imageBackedUp = false
        var cueBackedUp = false
        var imageInstalled = false

        do {
            if imageExisted {
                try fileManager.moveItem(at: imageURL, to: imageBackup)
                imageBackedUp = true
            }
            if cueExisted {
                try fileManager.moveItem(at: cueURL, to: cueBackup)
                cueBackedUp = true
            }
            try fileManager.moveItem(at: temporaryImage, to: imageURL)
            imageInstalled = true
            try fileManager.moveItem(at: temporaryCue, to: cueURL)
            if imageBackedUp { try? fileManager.removeItem(at: imageBackup) }
            if cueBackedUp { try? fileManager.removeItem(at: cueBackup) }
        } catch {
            if imageInstalled { try? fileManager.removeItem(at: imageURL) }
            if imageBackedUp { try? fileManager.moveItem(at: imageBackup, to: imageURL) }
            if cueBackedUp { try? fileManager.moveItem(at: cueBackup, to: cueURL) }
            throw CDMError.writeFailed(error.localizedDescription)
        }
    }
}
