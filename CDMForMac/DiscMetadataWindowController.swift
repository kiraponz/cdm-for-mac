@preconcurrency import AppKit

@MainActor
final class DiscMetadataWindowController: NSWindowController, NSWindowDelegate {
    private let textView = NSTextView()
    private var suggestedName = "DiscMetadata.txt"
    private var exportOptions: [(title: String, extension: String, text: String)] = []

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ディスク解析"
        window.setFrameAutosaveName("CDMDiscMetadataWindow")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        root.addArrangedSubview(scroll)

        let save = NSButton(title: "テキストを保存…", target: self, action: #selector(saveText))
        let row = NSStackView(views: [NSView(), save])
        row.distribution = .gravityAreas
        root.addArrangedSubview(row)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor), root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor), root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
    }

    func update(kind: DiscMetadataKind, drive: OpticalDrive, output: String) {
        update(
            title: kind.displayName, suggestedName: "\(kind.rawValue).txt",
            output: "Drive: \(drive.displayName)\nKind: \(kind.displayName)\n\n\(output)\n"
        )
    }

    func update(title: String, suggestedName: String, output: String) {
        window?.title = title
        self.suggestedName = suggestedName
        textView.string = output
        exportOptions = [("Text", "txt", output)]
        textView.scrollToBeginningOfDocument(nil)
    }

    func updateSubQ(drive: OpticalDrive, result: SubQAnalysisResult) {
        let text = "Drive: \(drive.displayName)\n\n" + result.textDescription
        update(title: "SubQ（MCN / ISRC）", suggestedName: "SubQ.txt", output: text)
        exportOptions.append(("CSV", "csv", result.csvDescription))
    }

    @objc private func saveText() {
        let panel = NSSavePanel()
        panel.title = "解析結果を保存"
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: exportOptions.map(\.title))
        if exportOptions.count > 1 {
            let row = NSStackView(views: [NSTextField(labelWithString: "形式:"), popup])
            row.spacing = 8
            panel.accessoryView = row
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let option = exportOptions[popup.indexOfSelectedItem]
        let destination = url.deletingPathExtension().appendingPathExtension(option.extension)
        do { try option.text.write(to: destination, atomically: true, encoding: .utf8) }
        catch { NSAlert(error: error).runModal() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}
