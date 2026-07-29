@preconcurrency import AppKit

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    var onDriveChanged: ((Int) -> Void)?
    var onCreateImage: (() -> Void)?
    var onWriteImage: (() -> Void)?
    var onDuplicate: (() -> Void)?
    var onMastering: (() -> Void)?
    var onAnalyzeSubQ: (() -> Void)?
    var onExtractTracks: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onCloseRequested: (() -> Void)?

    private let drivePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "起動中…")
    private var operationButtons: [NSButton] = []
    private var createButton: NSButton!
    private var writeButton: NSButton!
    private var duplicateButton: NSButton!
    private var masteringButton: NSButton!
    private var refreshButton: NSButton!
    private var trackButton: NSButton!
    private var subQButton: NSButton!
    private var hasRealDrives = false

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 280),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "CDM for Mac"
        window.setFrameAutosaveName("CDMMainWindow")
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
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        drivePopup.target = self
        drivePopup.action = #selector(driveChanged)
        drivePopup.toolTip = "使用する光学ドライブを選択"
        root.addArrangedSubview(drivePopup)

        let grid = NSGridView(numberOfColumns: 4, rows: 2)
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.xPlacement = .fill
        grid.yPlacement = .fill

        createButton = makeButton("イメージ作成", imageName: "CreateImage", action: #selector(createImage))
        writeButton = makeButton("書込み", imageName: "WriteImage", action: #selector(writeImage))
        writeButton.toolTip = "CUE/IMG、ISO、高度イメージをCD-R/RWへ書込み・追記"
        duplicateButton = makeButton("CD複製", imageName: "Duplicate", action: #selector(duplicateDisc))
        duplicateButton.toolTip = "CDを一時イメージへ読取り、空のCD-R/RWへ複製"
        refreshButton = makeButton("CD再認識", imageName: "Recognize", action: #selector(refresh))
        trackButton = makeButton("トラック読込", imageName: "ReadTrack", action: #selector(extractTracks))
        trackButton.toolTip = "選択したトラックをWAVまたはISOへ保存"
        masteringButton = makeButton("マスタリング", imageName: "Mastering", action: #selector(mastering))
        masteringButton.toolTip = "フォルダからISO、WAV/raw CDDAからオーディオCDイメージを作成"
        subQButton = makeButton("SubQ解析", imageName: "SubQ", action: #selector(analyzeSubQ))
        subQButton.toolTip = "SubQからMCNと各トラックのISRCを解析"
        let quit = makeButton("終了", imageName: "Exit", action: #selector(quitApplication))

        let buttons = [createButton!, writeButton!, duplicateButton!, refreshButton!, trackButton!, masteringButton!, subQButton!, quit]
        for (index, button) in buttons.enumerated() {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(equalToConstant: 68).isActive = true
            grid.cell(atColumnIndex: index % 4, rowIndex: index / 4).contentView = button
        }
        operationButtons = buttons
        root.addArrangedSubview(grid)

        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.alignment = .center
        statusLabel.drawsBackground = true
        statusLabel.backgroundColor = .controlBackgroundColor
        statusLabel.isBezeled = true
        statusLabel.bezelStyle = .squareBezel
        statusLabel.heightAnchor.constraint(equalToConstant: 28).isActive = true
        root.addArrangedSubview(statusLabel)
    }

    private func makeButton(_ title: String, imageName: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .regularSquare
        button.image = originalButtonImage(named: imageName)
        button.imagePosition = .imageAbove
        button.imageScaling = .scaleNone
        button.font = .systemFont(ofSize: 13, weight: .medium)
        return button
    }

    private func makeFutureButton(_ title: String, imageName: String) -> NSButton {
        let button = makeButton(title, imageName: imageName, action: #selector(unavailableFeature))
        button.isEnabled = false
        button.toolTip = "今後のバージョンで対応予定です"
        return button
    }

    private func originalButtonImage(named name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "bmp"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.accessibilityDescription = name
        return image
    }

    func updateDrives(_ drives: [OpticalDrive], selectedIndex: Int?) {
        hasRealDrives = !drives.isEmpty
        drivePopup.removeAllItems()
        if drives.isEmpty {
            drivePopup.addItem(withTitle: "光学ドライブが見つかりません")
            drivePopup.isEnabled = false
        } else {
            drivePopup.addItems(withTitles: drives.map(\.displayName))
            drivePopup.isEnabled = true
            if let selectedIndex, drives.indices.contains(selectedIndex) {
                drivePopup.selectItem(at: selectedIndex)
            }
        }
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    func setBusy(
        _ busy: Bool,
        canCreateImage: Bool,
        canExtractTracks: Bool = false,
        canWrite: Bool = false,
        canDuplicate: Bool = false
    ) {
        drivePopup.isEnabled = !busy && hasRealDrives
        refreshButton.isEnabled = !busy
        createButton.isEnabled = !busy && canCreateImage
        trackButton.isEnabled = !busy && canExtractTracks
        writeButton.isEnabled = !busy && canWrite
        duplicateButton.isEnabled = !busy && canDuplicate
        masteringButton.isEnabled = !busy
        subQButton.isEnabled = !busy && canExtractTracks
    }

    func setCanCreateImage(_ enabled: Bool) {
        createButton.isEnabled = enabled
    }

    @objc private func driveChanged() { onDriveChanged?(drivePopup.indexOfSelectedItem) }
    @objc private func createImage() { onCreateImage?() }
    @objc private func writeImage() { onWriteImage?() }
    @objc private func duplicateDisc() { onDuplicate?() }
    @objc private func mastering() { onMastering?() }
    @objc private func analyzeSubQ() { onAnalyzeSubQ?() }
    @objc private func extractTracks() { onExtractTracks?() }
    @objc private func refresh() { onRefresh?() }
    @objc private func quitApplication() { NSApp.terminate(nil) }
    @objc private func unavailableFeature() { NSSound.beep() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onCloseRequested?()
        return false
    }
}
