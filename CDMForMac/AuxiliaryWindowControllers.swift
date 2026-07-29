@preconcurrency import AppKit

@MainActor
final class TOCWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private let tableView = NSTableView()
    private let summaryLabel = NSTextField(labelWithString: "ディスクが認識されていません")
    private var tracks: [DiscTrack] = []

    private let columns: [(String, String, CGFloat)] = [
        ("track", "Session/Track", 90),
        ("type", "Type", 80),
        ("start", "Start", 82),
        ("length", "Length", 82),
        ("pregap", "Pregap", 82),
        ("size", "Size", 100),
        ("copy", "Digital Copy", 100),
        ("emphasis", "Emphasis", 90)
    ]

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 360),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TOC"
        window.setFrameAutosaveName("CDMTOCWindow")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        for (identifier, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            column.minWidth = 60
            tableView.addTableColumn(column)
        }
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)

        summaryLabel.alignment = .center
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(summaryLabel)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: summaryLabel.topAnchor, constant: -6),
            summaryLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            summaryLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            summaryLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -7),
            summaryLabel.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    func update(snapshot: DiscSnapshot?) {
        tracks = snapshot?.tracks ?? []
        tableView.reloadData()
        if let snapshot {
            let duration = MSFAddress(durationFrames: snapshot.totalFrames)
            let size = ByteCountFormatter.string(fromByteCount: snapshot.totalBytes, countStyle: .file)
            summaryLabel.stringValue = "\(snapshot.drive.displayName)  |  \(snapshot.mediaType)  |  合計 \(duration.dottedDescription)  |  \(size)"
        } else {
            summaryLabel.stringValue = "ディスクが認識されていません"
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { tracks.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, tracks.indices.contains(row) else { return nil }
        let identifier = tableColumn.identifier
        let field = (tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField) ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = identifier
            field.lineBreakMode = .byTruncatingTail
            return field
        }()
        let track = tracks[row]
        switch identifier.rawValue {
        case "track": field.stringValue = "\(track.session)/\(track.number)"
        case "type": field.stringValue = track.mode.displayName
        case "start": field.stringValue = track.startMSF.dottedDescription
        case "length": field.stringValue = track.lengthMSF.dottedDescription
        case "pregap": field.stringValue = "--:--.--"
        case "size": field.stringValue = ByteCountFormatter.string(fromByteCount: track.byteSize, countStyle: .file)
        case "copy": field.stringValue = flagText(track.digitalCopyPermitted)
        case "emphasis": field.stringValue = track.preEmphasis == true ? "50/15" : flagText(track.preEmphasis)
        default: field.stringValue = ""
        }
        return field
    }

    private func flagText(_ flag: Bool?) -> String {
        guard let flag else { return "----" }
        return flag ? "あり" : "なし"
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        UserDefaults.standard.set(false, forKey: "TOCWindowVisible")
        sender.orderOut(nil)
        return false
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        UserDefaults.standard.set(true, forKey: "TOCWindowVisible")
    }
}

@MainActor
final class LogWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private let tableView = NSTableView()
    private let store: LogStore
    private let dateFormatter: DateFormatter

    init(store: LogStore) {
        self.store = store
        dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "ja_JP")
        dateFormatter.dateFormat = "yyyy/MM/dd HH:mm:ss"

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ログ"
        window.setFrameAutosaveName("CDMLogWindow")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
        store.onChange = { [weak self] in self?.reload() }
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("message"))
        column.title = "Message"
        column.width = 620
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
    }

    private func reload() {
        tableView.reloadData()
        if !store.entries.isEmpty { tableView.scrollRowToVisible(store.entries.count - 1) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { store.entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard store.entries.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("message")
        let field = (tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField) ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = identifier
            field.lineBreakMode = .byTruncatingTail
            return field
        }()
        let entry = store.entries[row]
        field.stringValue = "\(entry.severity.marker)  \(dateFormatter.string(from: entry.date))  \(entry.message)"
        return field
    }

    func saveLog() {
        let panel = NSSavePanel()
        panel.title = "ログを保存"
        panel.nameFieldStringValue = "CDM-log.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.text().write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func clearLog() { store.clear() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        UserDefaults.standard.set(false, forKey: "LogWindowVisible")
        sender.orderOut(nil)
        return false
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        UserDefaults.standard.set(true, forKey: "LogWindowVisible")
    }
}
