import Foundation

enum DiscMetadataKind: String, CaseIterable, Sendable {
    case subchannel
    case atip
    case cdText = "cdtext"

    var displayName: String {
        switch self {
        case .subchannel: "SubQ（MCN / ISRC）"
        case .atip: "ATIP"
        case .cdText: "CD-TEXT"
        }
    }
}

actor DiscMetadataService {
    private let executableURL: URL
    private var runningProcess: Process?

    init(executableURL: URL = URL(fileURLWithPath: "/usr/bin/drutil")) {
        self.executableURL = executableURL
    }

    func query(_ kind: DiscMetadataKind, drive: OpticalDrive) async throws -> String {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-drive", drive.product, kind.rawValue]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        runningProcess = process
        defer { runningProcess = nil }

        let output = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                process.terminationHandler = { completed in
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    if completed.terminationStatus == 0 {
                        continuation.resume(returning: data)
                    } else if completed.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        let message = String(data: data, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(throwing: CDMError.metadataFailed(
                            message?.isEmpty == false ? message! : "drutil終了コード \(completed.terminationStatus)"
                        ))
                    }
                }
                do { try process.run() }
                catch { continuation.resume(throwing: CDMError.metadataFailed(error.localizedDescription)) }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
        try Task.checkCancellation()
        let text = String(data: output, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "このディスクには表示できる\(kind.displayName)情報がありません。" : text
    }

    func cancel() {
        runningProcess?.terminate()
    }
}
