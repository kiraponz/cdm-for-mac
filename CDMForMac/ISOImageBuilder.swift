import Foundation

struct MasteringRequest: Equatable, Sendable {
    let sourceDirectory: URL
    let destinationISO: URL
    let volumeName: String
    var includeJoliet = true
}

struct MasteringProgress: Equatable, Sendable {
    enum Phase: String, Sendable {
        case preparing
        case building
        case finalizing

        var displayName: String {
            switch self {
            case .preparing: "ファイルを確認しています"
            case .building: "ISOイメージを作成しています"
            case .finalizing: "ISOイメージを確定しています"
            }
        }
    }

    let phase: Phase
    let sourceBytes: Int64
}

actor ISOImageBuilder {
    typealias ProgressHandler = @Sendable (MasteringProgress) async -> Void

    private let fileManager: FileManager
    private let executableURL: URL
    private var runningProcess: Process?

    init(
        fileManager: FileManager = .default,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    ) {
        self.fileManager = fileManager
        self.executableURL = executableURL
    }

    func createISO(
        request: MasteringRequest,
        progress: @escaping ProgressHandler
    ) async throws {
        try validate(request)
        let sourceBytes = try directoryByteCount(request.sourceDirectory)
        await progress(MasteringProgress(phase: .preparing, sourceBytes: sourceBytes))
        try ensureCapacity(for: request.destinationISO, sourceBytes: sourceBytes)

        let token = UUID().uuidString
        let directory = request.destinationISO.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".CDMForMac-\(token).iso")
        let backup = directory.appendingPathComponent(".\(request.destinationISO.lastPathComponent).\(token).backup")
        defer {
            try? fileManager.removeItem(at: temporary)
            try? fileManager.removeItem(at: backup)
        }

        await progress(MasteringProgress(phase: .building, sourceBytes: sourceBytes))
        try await runHDIUtil(request: request, output: temporary)
        try Task.checkCancellation()
        guard fileManager.fileExists(atPath: temporary.path) else {
            throw CDMError.writeFailed("hdiutilがISOを生成しませんでした")
        }
        let outputSize = try fileSize(temporary)
        guard outputSize > 0, outputSize % 2_048 == 0 else {
            throw CDMError.unsupportedBurnInput("生成したISOが2048-byte sectorに整列していません")
        }

        await progress(MasteringProgress(phase: .finalizing, sourceBytes: sourceBytes))
        let existed = fileManager.fileExists(atPath: request.destinationISO.path)
        var backedUp = false
        do {
            if existed {
                try fileManager.moveItem(at: request.destinationISO, to: backup)
                backedUp = true
            }
            try fileManager.moveItem(at: temporary, to: request.destinationISO)
            if backedUp { try? fileManager.removeItem(at: backup) }
        } catch {
            if fileManager.fileExists(atPath: request.destinationISO.path) {
                try? fileManager.removeItem(at: request.destinationISO)
            }
            if backedUp { try? fileManager.moveItem(at: backup, to: request.destinationISO) }
            throw CDMError.writeFailed(error.localizedDescription)
        }
    }

    func cancel() {
        runningProcess?.terminate()
    }

    private func validate(_ request: MasteringRequest) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: request.sourceDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw CDMError.writeFailed("マスタリング元フォルダが見つかりません")
        }
        let volume = request.volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !volume.isEmpty, volume.count <= 32,
              !volume.contains("/"), !volume.contains(":"),
              !volume.contains("\n"), !volume.contains("\r") else {
            throw CDMError.writeFailed("ボリューム名は1〜32文字で、/、:、改行を含めないでください")
        }
    }

    private func runHDIUtil(request: MasteringRequest, output: URL) async throws {
        let process = Process()
        process.executableURL = executableURL
        var arguments = [
            "makehybrid", "-o", output.path, request.sourceDirectory.path,
            "-iso", "-iso-volume-name", request.volumeName,
            "-application", "CDM for Mac", "-ov", "-quiet"
        ]
        if request.includeJoliet {
            arguments += ["-joliet", "-joliet-volume-name", request.volumeName]
        }
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        runningProcess = process
        defer { runningProcess = nil }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { completed in
                    let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                    let errorText = String(data: errorData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if completed.terminationStatus == 0 {
                        continuation.resume()
                    } else if completed.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: CDMError.writeFailed(
                            errorText.isEmpty ? "hdiutil終了コード \(completed.terminationStatus)" : errorText
                        ))
                    }
                }
                do { try process.run() }
                catch { continuation.resume(throwing: CDMError.writeFailed(error.localizedDescription)) }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
        try Task.checkCancellation()
    }

    private func directoryByteCount(_ directory: URL) throws -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants],
            errorHandler: { _, _ in false }
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == true { total += Int64(values.fileSize ?? 0) }
        }
        return total
    }

    private func ensureCapacity(for destination: URL, sourceBytes: Int64) throws {
        let directory = destination.deletingLastPathComponent()
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let available = values.volumeAvailableCapacityForImportantUsage ?? 0
        let required = sourceBytes + max(32 * 1_024 * 1_024, sourceBytes / 20)
        guard available == 0 || available >= required else {
            throw CDMError.insufficientSpace(required: required, available: available)
        }
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}
