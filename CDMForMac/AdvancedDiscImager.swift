import Darwin
import Foundation

struct AdvancedImageOutput: Equatable, Sendable {
    let imageURL: URL
    let subchannelURL: URL?
    let c2URL: URL?
    let metadataURL: URL
    let cueURL: URL?
    let errorsURL: URL

    var allURLs: [URL] {
        [imageURL, subchannelURL, c2URL, metadataURL, cueURL, errorsURL].compactMap { $0 }
    }

    static func make(baseImageURL: URL, snapshot: DiscSnapshot, settings: ReadSettings) -> AdvancedImageOutput {
        let base = baseImageURL.deletingPathExtension()
        let subURL: URL?
        switch settings.subchannelMode {
        case .none: subURL = nil
        case .q: subURL = base.appendingPathExtension("subq")
        case .rawPW: subURL = base.appendingPathExtension("sub")
        }
        let canCue = snapshot.sessionCount == 1 && !snapshot.tracks.contains { $0.mode == .dataUnknown }
        return AdvancedImageOutput(
            imageURL: base.appendingPathExtension("img"),
            subchannelURL: subURL,
            c2URL: settings.useC2Pointers ? base.appendingPathExtension("c2") : nil,
            metadataURL: base.appendingPathExtension("cdm.json"),
            cueURL: canCue ? base.appendingPathExtension("cue") : nil,
            errorsURL: base.appendingPathExtension("errors.txt")
        )
    }
}

struct AdvancedImageManifest: Codable, Equatable, Sendable {
    struct Track: Codable, Equatable, Sendable {
        let session: Int
        let number: Int
        let mode: String
        let startLBA: Int64
        let endLBA: Int64
    }

    let formatVersion: Int
    let application: String
    let createdAt: String
    let mediaType: String
    let bsdName: String
    let fingerprint: String
    let sessionCount: Int
    let leadOutLBA: Int64
    let mainChannelBytesPerSector: Int
    let subchannelFormat: String
    let subchannelBytesPerSector: Int
    let c2BytesPerSector: Int
    let tocHex: String
    let tracks: [Track]
}

struct AdvancedImageSet: Equatable, Sendable {
    let manifest: AdvancedImageManifest
    let metadataURL: URL
    let imageURL: URL
    let subchannelURL: URL?
    let c2URL: URL?

    var textDescription: String {
        """
        CDM advanced image set
          metadata: \(metadataURL.path)
          image: \(imageURL.lastPathComponent)
          subchannel: \(subchannelURL?.lastPathComponent ?? "----")
          C2: \(c2URL?.lastPathComponent ?? "----")
          sessions: \(manifest.sessionCount)
          tracks: \(manifest.tracks.count)
          lead-out LBA: \(manifest.leadOutLBA)
          main sector: \(manifest.mainChannelBytesPerSector) bytes
          subchannel: \(manifest.subchannelFormat) / \(manifest.subchannelBytesPerSector) bytes
          C2 sector: \(manifest.c2BytesPerSector) bytes
          fingerprint: \(manifest.fingerprint)
        """
    }

    static func inspect(metadataURL: URL, fileManager: FileManager = .default) throws -> AdvancedImageSet {
        guard metadataURL.lastPathComponent.hasSuffix(".cdm.json") else {
            throw CDMError.invalidAdvancedImage("メタデータ拡張子は.cdm.jsonである必要があります")
        }
        let manifest: AdvancedImageManifest
        do { manifest = try JSONDecoder().decode(AdvancedImageManifest.self, from: Data(contentsOf: metadataURL)) }
        catch { throw CDMError.invalidAdvancedImage(error.localizedDescription) }
        guard manifest.formatVersion == 1, manifest.mainChannelBytesPerSector == 2_352,
              manifest.leadOutLBA > 0 else {
            throw CDMError.invalidAdvancedImage("format versionまたはsector情報が不正です")
        }
        let base = metadataURL.deletingPathExtension().deletingPathExtension()
        let imageURL = base.appendingPathExtension("img")
        try validateSize(imageURL, expected: manifest.leadOutLBA * 2_352, fileManager: fileManager)
        guard let subchannelMode = SubchannelReadMode(rawValue: manifest.subchannelFormat) else {
            throw CDMError.invalidAdvancedImage("Subchannel形式が不明です")
        }
        let subURL: URL?
        switch subchannelMode {
        case .none: subURL = nil
        case .q:
            subURL = base.appendingPathExtension("subq")
            try validateSize(subURL!, expected: manifest.leadOutLBA * 16, fileManager: fileManager)
        case .rawPW:
            subURL = base.appendingPathExtension("sub")
            try validateSize(subURL!, expected: manifest.leadOutLBA * 96, fileManager: fileManager)
        }
        let c2URL: URL?
        if manifest.c2BytesPerSector > 0 {
            guard manifest.c2BytesPerSector == 294 else { throw CDMError.invalidAdvancedImage("C2 sector sizeが不正です") }
            c2URL = base.appendingPathExtension("c2")
            try validateSize(c2URL!, expected: manifest.leadOutLBA * 294, fileManager: fileManager)
        } else {
            c2URL = nil
        }
        return AdvancedImageSet(
            manifest: manifest, metadataURL: metadataURL, imageURL: imageURL,
            subchannelURL: subURL, c2URL: c2URL
        )
    }

    private static func validateSize(_ url: URL, expected: Int64, fileManager: FileManager) throws {
        guard let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
            throw CDMError.invalidAdvancedImage("\(url.lastPathComponent)がありません")
        }
        guard size == expected else {
            throw CDMError.invalidAdvancedImage("\(url.lastPathComponent)のサイズが不正です（expected \(expected), actual \(size)）")
        }
    }
}

actor AdvancedDiscImager {
    typealias Verifier = @Sendable () async throws -> String
    typealias ProgressHandler = @Sendable (ImageProgress) async -> Void
    typealias DiagnosticHandler = @Sendable (LogSeverity, String) async -> Void

    private let transport: any MMCTransport
    private let mainChannelFallbackFactory: SectorSourceSelector.SourceFactory
    private let fileManager: FileManager
    private let availableCapacityOverride: Int64?

    init(
        transport: any MMCTransport = BSDMMCTransport(),
        mainChannelFallbackFactory: @escaping SectorSourceSelector.SourceFactory = {
            try POSIXRawSectorSource(url: $0.rawDeviceURL)
        },
        fileManager: FileManager = .default,
        availableCapacityOverride: Int64? = nil
    ) {
        self.transport = transport
        self.mainChannelFallbackFactory = mainChannelFallbackFactory
        self.fileManager = fileManager
        self.availableCapacityOverride = availableCapacityOverride
    }

    func createImage(
        snapshot: DiscSnapshot,
        destination imageURL: URL,
        settings: ReadSettings,
        verifyFingerprint: @escaping Verifier,
        progress: @escaping ProgressHandler,
        diagnostic: @escaping DiagnosticHandler = { _, _ in }
    ) async throws {
        let settings = settings.normalized
        let capabilities = transport.probe(snapshot: snapshot)
        let mainSelection = try SectorSourceSelector.select(
            method: settings.readMethod,
            snapshot: snapshot,
            capabilities: capabilities,
            mmcTransport: transport,
            posixFactory: mainChannelFallbackFactory
        )
        switch settings.subchannelMode {
        case .none:
            if snapshot.sessionCount > 1 {
                throw CDMError.mmcCommandFailed(command: "マルチセッション保存にはSubchannelが必要です", code: ENOTSUP)
            }
        case .q:
            guard capabilities.canReadSubchannelQ else {
                throw CDMError.mmcCommandFailed(command: "Q Subchannel capability probe", code: ENOTSUP)
            }
        case .rawPW:
            guard capabilities.canReadRawSubchannel else {
                throw CDMError.mmcCommandFailed(command: "raw P-W Subchannel capability probe", code: ENOTSUP)
            }
        }
        if settings.useC2Pointers, !capabilities.canReadC2Pointers {
            throw CDMError.mmcCommandFailed(command: "C2 pointer capability probe", code: ENOTSUP)
        }
        if mainSelection.usesMMC, settings.readSpeed != .automatic {
            try transport.setReadSpeed(settings.readSpeed, snapshot: snapshot)
            await diagnostic(.info, "読取り速度を\(settings.readSpeed.displayName)に設定しました")
        }

        let outputs = AdvancedImageOutput.make(baseImageURL: imageURL, snapshot: snapshot, settings: settings)
        try validateOutputNames(outputs.allURLs)
        let subBytes = Int64(settings.subchannelMode.bytesPerSector) * snapshot.totalFrames
        let c2Bytes = settings.useC2Pointers ? Int64(294) * snapshot.totalFrames : 0
        let required = snapshot.totalBytes + subBytes + c2Bytes + max(32 * 1_024 * 1_024, snapshot.totalBytes / 100)
        let available = try availableCapacity(at: outputs.imageURL.deletingLastPathComponent())
        guard available >= required else { throw CDMError.insufficientSpace(required: required, available: available) }

        let token = UUID().uuidString
        let temporaryURLs = Dictionary(uniqueKeysWithValues: outputs.allURLs.map { output in
            (output, output.deletingLastPathComponent().appendingPathComponent(".\(output.lastPathComponent).\(token).partial"))
        })
        defer { temporaryURLs.values.forEach { try? fileManager.removeItem(at: $0) } }

        let imageHandle = try makeHandle(temporaryURLs[outputs.imageURL]!)
        let subHandle = try outputs.subchannelURL.map { try makeHandle(temporaryURLs[$0]!) }
        let c2Handle = try outputs.c2URL.map { try makeHandle(temporaryURLs[$0]!) }
        var handles = [imageHandle, subHandle, c2Handle].compactMap { $0 }
        defer { handles.forEach { try? $0.close() } }

        var errorLines: [String] = []
        var completed: Int64 = 0
        let chunk = min(settings.chunkSectorCount, capabilities.maximumTransferSectors)
        await diagnostic(.info, "高度イメージ読取り: \(capabilities.diagnostic)")
        if mainSelection.hasAutomaticFallback {
            await diagnostic(.info, "自動読取り: main channelのMMC失敗時はPOSIX rawで該当sectorを救済します")
        }
        await progress(ImageProgress(completedSectors: 0, totalSectors: snapshot.totalFrames))
        while completed < snapshot.totalFrames {
            try Task.checkCancellation()
            let count = min(chunk, Int(snapshot.totalFrames - completed))
            let main = try await readMainWithRescue(
                source: mainSelection.source, snapshot: snapshot, start: completed, count: count,
                settings: settings, errors: &errorLines, diagnostic: diagnostic
            )
            try imageHandle.write(contentsOf: main)

            if let subHandle {
                let sub = try await readAuxiliaryWithRescue(
                    snapshot: snapshot, start: completed, count: count,
                    bytesPerSector: settings.subchannelMode.bytesPerSector,
                    label: "Subchannel", settings: settings,
                    errors: &errorLines, diagnostic: diagnostic
                ) { start, length in
                    try self.transport.readSubchannel(
                        snapshot: snapshot, startSector: start, sectorCount: length,
                        mode: settings.subchannelMode
                    )
                }
                try subHandle.write(contentsOf: sub)
            }
            if let c2Handle {
                let c2 = try await readAuxiliaryWithRescue(
                    snapshot: snapshot, start: completed, count: count,
                    bytesPerSector: 294, label: "C2", settings: settings,
                    errors: &errorLines, diagnostic: diagnostic
                ) { start, length in
                    try self.transport.readC2Pointers(snapshot: snapshot, startSector: start, sectorCount: length)
                }
                try c2Handle.write(contentsOf: c2)
                if c2.contains(where: { $0 != 0 }) {
                    let message = "LBA \(completed)〜\(completed + Int64(count) - 1): C2 error pointer detected"
                    errorLines.append(message)
                    await diagnostic(.warning, message)
                }
            }
            completed += Int64(count)
            await progress(ImageProgress(completedSectors: completed, totalSectors: snapshot.totalFrames))
        }
        for handle in handles { try handle.synchronize(); try handle.close() }
        handles.removeAll()

        try Task.checkCancellation()
        guard try await verifyFingerprint() == snapshot.fingerprint else { throw CDMError.mediaChanged }
        let manifest = makeManifest(snapshot: snapshot, settings: settings)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: temporaryURLs[outputs.metadataURL]!)
        if let cueURL = outputs.cueURL {
            let cue = try CueSheetGenerator.make(snapshot: snapshot, imageFileName: outputs.imageURL.lastPathComponent)
            try cue.write(to: temporaryURLs[cueURL]!, atomically: false, encoding: .utf8)
        }
        let errorText = errorLines.isEmpty
            ? "CDM for Mac advanced read\nNo read or C2 errors were recorded.\n"
            : "CDM for Mac advanced read errors\n" + errorLines.joined(separator: "\n") + "\n"
        try errorText.write(to: temporaryURLs[outputs.errorsURL]!, atomically: false, encoding: .utf8)
        try Task.checkCancellation()
        try installAtomically(temporaryURLs: temporaryURLs, token: token)
    }

    private func readMainWithRescue(
        source: any SectorSource, snapshot: DiscSnapshot, start: Int64, count: Int, settings: ReadSettings,
        errors: inout [String], diagnostic: @escaping DiagnosticHandler
    ) async throws -> Data {
        do {
            let data = try await retry(start: start, count: count, settings: settings, diagnostic: diagnostic) {
                try source.read(startSector: start, sectorCount: count)
            }
            await reportFallbackEvents(from: source, diagnostic: diagnostic)
            return data
        } catch is CancellationError { throw CancellationError() }
        catch {
            await diagnostic(.warning, "LBA \(start)〜\(start + Int64(count) - 1)をsector単位で再読取りします")
            var result = Data()
            for offset in 0..<count {
                let lba = start + Int64(offset)
                do {
                    result.append(try await retry(start: lba, count: 1, settings: settings, diagnostic: diagnostic) {
                        try source.read(startSector: lba, sectorCount: 1)
                    })
                    await reportFallbackEvents(from: source, diagnostic: diagnostic)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    guard settings.errorPolicy == .zeroFill else { throw error }
                    let mode = snapshot.tracks.first(where: { lba >= $0.startLBA && lba < $0.endLBA })?.mode ?? .audio
                    result.append(SyntheticRawSector.make(mode: mode, lba: lba))
                    let message = "LBA \(lba): main channel zero-filled (\(error.localizedDescription))"
                    errors.append(message)
                    await diagnostic(.error, message)
                }
            }
            return result
        }
    }

    private func reportFallbackEvents(
        from source: any SectorSource,
        diagnostic: @escaping DiagnosticHandler
    ) async {
        guard let recovering = source as? RecoveringSectorSource else { return }
        for event in recovering.takeEvents() {
            await diagnostic(
                .warning,
                "LBA \(event.startSector)〜\(event.startSector + Int64(event.sectorCount) - 1): " +
                    "MMC読取り失敗のためPOSIX rawへ切替えました（\(event.primaryError)）"
            )
        }
    }

    private func readAuxiliaryWithRescue(
        snapshot: DiscSnapshot, start: Int64, count: Int, bytesPerSector: Int,
        label: String, settings: ReadSettings, errors: inout [String],
        diagnostic: @escaping DiagnosticHandler,
        operation: @escaping @Sendable (Int64, Int) throws -> Data
    ) async throws -> Data {
        do {
            return try await retry(start: start, count: count, settings: settings, diagnostic: diagnostic) {
                try operation(start, count)
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            guard settings.errorPolicy == .zeroFill else { throw error }
            var result = Data()
            for offset in 0..<count {
                let lba = start + Int64(offset)
                do {
                    result.append(try await retry(start: lba, count: 1, settings: settings, diagnostic: diagnostic) {
                        try operation(lba, 1)
                    })
                } catch is CancellationError { throw CancellationError() }
                catch {
                    result.append(Data(repeating: 0, count: bytesPerSector))
                    let message = "LBA \(lba): \(label) zero-filled (\(error.localizedDescription))"
                    errors.append(message)
                    await diagnostic(.error, message)
                }
            }
            return result
        }
    }

    private func retry(
        start: Int64, count: Int, settings: ReadSettings,
        diagnostic: @escaping DiagnosticHandler,
        operation: () throws -> Data
    ) async throws -> Data {
        var lastError: Error = CDMError.readFailed(sector: start, code: EIO)
        for attempt in 0...settings.retryCount {
            try Task.checkCancellation()
            do { return try operation() }
            catch {
                lastError = error
                guard attempt < settings.retryCount else { break }
                await diagnostic(.warning, "LBA \(start), \(count) sectors: retry \(attempt + 1)/\(settings.retryCount)")
                if settings.retryDelayMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(settings.retryDelayMilliseconds))
                }
            }
        }
        throw lastError
    }

    private func makeManifest(snapshot: DiscSnapshot, settings: ReadSettings) -> AdvancedImageManifest {
        AdvancedImageManifest(
            formatVersion: 1, application: "CDM for Mac 0.6.0",
            createdAt: ISO8601DateFormatter().string(from: Date()),
            mediaType: snapshot.mediaType, bsdName: snapshot.bsdName,
            fingerprint: snapshot.fingerprint, sessionCount: snapshot.sessionCount,
            leadOutLBA: snapshot.leadOutLBA, mainChannelBytesPerSector: 2_352,
            subchannelFormat: settings.subchannelMode.rawValue,
            subchannelBytesPerSector: settings.subchannelMode.bytesPerSector,
            c2BytesPerSector: settings.useC2Pointers ? 294 : 0,
            tocHex: snapshot.tocData.map { String(format: "%02x", $0) }.joined(),
            tracks: snapshot.tracks.map {
                AdvancedImageManifest.Track(
                    session: $0.session, number: $0.number, mode: $0.mode.displayName,
                    startLBA: $0.startLBA, endLBA: $0.endLBA
                )
            }
        )
    }

    private func makeHandle(_ url: URL) throws -> FileHandle {
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw CDMError.writeFailed("一時ファイルを作成できません: \(url.lastPathComponent)")
        }
        return try FileHandle(forWritingTo: url)
    }

    private func validateOutputNames(_ urls: [URL]) throws {
        for url in urls where url.lastPathComponent.contains("\"") || url.lastPathComponent.contains("\n") || url.lastPathComponent.contains("\r") {
            throw CDMError.invalidImageName
        }
    }

    private func availableCapacity(at directory: URL) throws -> Int64 {
        if let availableCapacityOverride { return availableCapacityOverride }
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let capacity = values.volumeAvailableCapacityForImportantUsage { return capacity }
        let attributes = try fileManager.attributesOfFileSystem(forPath: directory.path)
        return (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    private func installAtomically(temporaryURLs: [URL: URL], token: String) throws {
        let ordered = temporaryURLs.keys.sorted { $0.path < $1.path }
        var backups: [URL: URL] = [:]
        var installed: [URL] = []
        do {
            for destination in ordered where fileManager.fileExists(atPath: destination.path) {
                let backup = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(token).backup")
                try fileManager.moveItem(at: destination, to: backup)
                backups[destination] = backup
            }
            for destination in ordered {
                try fileManager.moveItem(at: temporaryURLs[destination]!, to: destination)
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
