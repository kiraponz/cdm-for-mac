import Foundation

enum LogSeverity: Int, Sendable {
    case info
    case success
    case warning
    case error

    var marker: String {
        switch self {
        case .info: "i"
        case .success: "✓"
        case .warning: "!"
        case .error: "×"
        }
    }
}

struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    let severity: LogSeverity
    let message: String
}

@MainActor
final class LogStore {
    private(set) var entries: [LogEntry] = []
    var onChange: (() -> Void)?

    func add(_ severity: LogSeverity = .info, _ message: String) {
        entries.append(LogEntry(date: Date(), severity: severity, message: message))
        onChange?()
    }

    func clear() {
        entries.removeAll()
        onChange?()
    }

    func text() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
        return entries.map { "\($0.severity.marker) \(formatter.string(from: $0.date)) \($0.message)" }
            .joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
    }
}

