@preconcurrency import AppKit

@MainActor
final class DriveInfoWindowController: NSWindowController, NSWindowDelegate {
    private let textView = NSTextView()

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ドライブ／メディア情報"
        window.setFrameAutosaveName("CDMDriveInfoWindow")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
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

    func update(inspection: DriveInspection, snapshot: DiscSnapshot?, mmcCapabilities: MMCCapabilities? = nil) {
        var text = inspection.textDescription
        if let capability = mmcCapabilities {
            text += "\n\nMMC高度読取り\n"
            text += "  main channel: \(capability.canReadMainChannel ? "対応" : "非対応")\n"
            text += "  Q subchannel: \(capability.canReadSubchannelQ ? "対応" : "非対応")\n"
            text += "  raw P-W: \(capability.canReadRawSubchannel ? "対応" : "非対応")\n"
            text += "  C2 pointer: \(capability.canReadC2Pointers ? "対応" : "非対応")\n"
            text += "  speed control: \(capability.canSetReadSpeed ? "対応" : "非対応")\n"
            text += "  current speed: \(capability.currentReadSpeedKB.map { "\($0) KB/s" } ?? "----")\n"
            text += "  probe: \(capability.diagnostic)\n"
        }
        if let snapshot {
            text += "\n\nRaw TOC (\(snapshot.tocData.count) bytes)\n"
            text += RawTOCFormatter.hexDump(snapshot.tocData)
        } else {
            text += "\n\nRaw TOC\n  ディスクが認識されていません\n"
        }
        textView.string = text
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}
