@preconcurrency import AppKit

@MainActor
final class ProgressSheetController: NSWindowController {
    var onCancel: (() -> Void)?

    private let messageLabel = NSTextField(labelWithString: "CDイメージを作成しています")
    private let progressIndicator = NSProgressIndicator()
    private let detailLabel = NSTextField(labelWithString: "準備中…")
    private let cancelButton = NSButton(title: "中止", target: nil, action: nil)

    init(title: String = "イメージ作成", message: String = "CDイメージを作成しています") {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 150),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = title
        super.init(window: window)
        messageLabel.stringValue = message
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        messageLabel.font = .systemFont(ofSize: 14, weight: .medium)
        messageLabel.alignment = .center
        stack.addArrangedSubview(messageLabel)
        progressIndicator.isIndeterminate = false
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 1
        stack.addArrangedSubview(progressIndicator)
        detailLabel.alignment = .center
        detailLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(detailLabel)

        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        let buttonRow = NSStackView(views: [cancelButton])
        buttonRow.alignment = .centerY
        buttonRow.distribution = .gravityAreas
        stack.addArrangedSubview(buttonRow)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
    }

    func update(_ progress: ImageProgress) {
        progressIndicator.doubleValue = progress.fraction
        let percent = Int(progress.fraction * 100)
        let bytes = ByteCountFormatter.string(fromByteCount: progress.completedBytes, countStyle: .file)
        detailLabel.stringValue = "sector \(progress.completedSectors) / \(progress.totalSectors)  |  \(bytes)  |  \(percent)%"
    }

    func update(_ progress: TrackExtractionProgress, completedTrack: Int, totalTracks: Int) {
        progressIndicator.doubleValue = progress.fraction
        messageLabel.stringValue = "Track \(progress.trackNumber) を読取っています（\(completedTrack + 1)/\(totalTracks)）"
        let percent = Int(progress.fraction * 100)
        let bytes = ByteCountFormatter.string(fromByteCount: progress.completedBytes, countStyle: .file)
        detailLabel.stringValue = "sector \(progress.completedSectors) / \(progress.totalSectors)  |  \(bytes)  |  \(percent)%"
    }

    func update(_ progress: BurnProgress) {
        progressIndicator.isIndeterminate = false
        progressIndicator.doubleValue = progress.fraction
        messageLabel.stringValue = progress.phase.displayName
        var details: [String] = ["\(Int(progress.fraction * 100))%"]
        if let current = progress.currentTrack, let total = progress.totalTracks {
            details.insert("Track \(current) / \(total)", at: 0)
        }
        if let speed = progress.speedX, speed > 0 {
            details.append(String(format: "%.1fx", speed))
        }
        detailLabel.stringValue = details.joined(separator: "  |  ")
    }

    func setCancelable(_ enabled: Bool) {
        cancelButton.isEnabled = enabled
        cancelButton.isHidden = !enabled
    }

    func showIndeterminate(message: String, detail: String) {
        progressIndicator.isIndeterminate = true
        progressIndicator.startAnimation(nil)
        messageLabel.stringValue = message
        detailLabel.stringValue = detail
    }

    func updateSubQ(completed: Int64, total: Int64) {
        progressIndicator.isIndeterminate = false
        progressIndicator.stopAnimation(nil)
        progressIndicator.doubleValue = total > 0 ? Double(completed) / Double(total) : 0
        messageLabel.stringValue = "SubQを解析しています"
        detailLabel.stringValue = "sector \(completed) / \(total)  |  \(total > 0 ? Int(Double(completed) / Double(total) * 100) : 0)%"
    }

    func update(_ progress: MasteringProgress) {
        progressIndicator.isIndeterminate = true
        progressIndicator.startAnimation(nil)
        messageLabel.stringValue = progress.phase.displayName
        detailLabel.stringValue = "元データ: \(ByteCountFormatter.string(fromByteCount: progress.sourceBytes, countStyle: .file))"
    }

    func setCancelling() {
        messageLabel.stringValue = "中止しています…"
        cancelButton.isEnabled = false
    }

    @objc private func cancel() { onCancel?() }
}
