@preconcurrency import AppKit

@MainActor
final class TrackExtractionSheetController: NSWindowController {
    typealias StartHandler = ([DiscTrack], URL, String, ReadSettings) -> Void
    var onStart: StartHandler?
    var onCancel: (() -> Void)?

    private let snapshot: DiscSnapshot
    private var settings: ReadSettings
    private var trackChecks: [NSButton] = []
    private let directoryField = NSTextField(string: "")
    private let prefixField = NSTextField(string: "CDTrack")
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let swapCheck = NSButton(checkboxWithTitle: "音声の左右チャンネルを交換", target: nil, action: nil)

    init(snapshot: DiscSnapshot, settings: ReadSettings) {
        self.snapshot = snapshot
        self.settings = settings
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 470),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "トラック読込"
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        let explanation = NSTextField(wrappingLabelWithString: "保存するトラックを選択してください。音声はWAV、データは読取り設定で選んだ形式になります。")
        explanation.textColor = .secondaryLabelColor
        root.addArrangedSubview(explanation)

        let trackStack = NSStackView()
        trackStack.orientation = .vertical
        trackStack.alignment = .leading
        trackStack.spacing = 5
        trackStack.edgeInsets = NSEdgeInsets(top: 7, left: 8, bottom: 7, right: 8)
        trackStack.translatesAutoresizingMaskIntoConstraints = false
        for (index, track) in snapshot.tracks.enumerated() {
            let title = String(
                format: "Track %02d  %-7@  Start %@  Length %@",
                track.number,
                track.mode.displayName as NSString,
                track.startMSF.dottedDescription,
                track.lengthMSF.dottedDescription
            )
            let check = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            check.tag = index
            let unknownCanBeRead = track.mode != .dataUnknown || settings.dataTrackOutput == .raw2352
            check.state = unknownCanBeRead ? .on : .off
            check.isEnabled = unknownCanBeRead
            trackChecks.append(check)
            trackStack.addArrangedSubview(check)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = trackStack
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        NSLayoutConstraint.activate([
            trackStack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            trackStack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            trackStack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            trackStack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        root.addArrangedSubview(scroll)

        let selectRow = NSStackView()
        selectRow.orientation = .horizontal
        selectRow.spacing = 8
        selectRow.addArrangedSubview(button("すべて選択", action: #selector(selectAllTracks)))
        selectRow.addArrangedSubview(button("選択解除", action: #selector(clearTrackSelection)))
        selectRow.addArrangedSubview(NSView())
        root.addArrangedSubview(selectRow)

        let directoryRow = NSStackView()
        directoryRow.orientation = .horizontal
        directoryRow.spacing = 8
        directoryRow.addArrangedSubview(NSTextField(labelWithString: "保存先:"))
        directoryField.placeholderString = "フォルダを選択してください"
        directoryField.isEditable = false
        directoryRow.addArrangedSubview(directoryField)
        directoryRow.addArrangedSubview(button("選択…", action: #selector(chooseDirectory)))
        root.addArrangedSubview(directoryRow)

        let optionsGrid = NSGridView(numberOfColumns: 2, rows: 3)
        optionsGrid.rowSpacing = 7
        optionsGrid.columnSpacing = 10
        optionsGrid.xPlacement = .fill
        optionsGrid.cell(atColumnIndex: 0, rowIndex: 0).contentView = NSTextField(labelWithString: "ファイル名の接頭辞:")
        optionsGrid.cell(atColumnIndex: 1, rowIndex: 0).contentView = prefixField
        optionsGrid.cell(atColumnIndex: 0, rowIndex: 1).contentView = NSTextField(labelWithString: "データトラック:")
        formatPopup.addItems(withTitles: DataTrackOutput.allCases.map(\.displayName))
        formatPopup.selectItem(at: DataTrackOutput.allCases.firstIndex(of: settings.dataTrackOutput) ?? 0)
        formatPopup.target = self
        formatPopup.action = #selector(dataFormatChanged)
        optionsGrid.cell(atColumnIndex: 1, rowIndex: 1).contentView = formatPopup
        swapCheck.state = settings.swapAudioChannels ? .on : .off
        optionsGrid.cell(atColumnIndex: 1, rowIndex: 2).contentView = swapCheck
        root.addArrangedSubview(optionsGrid)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.distribution = .gravityAreas
        buttons.addArrangedSubview(NSView())
        let cancel = button("キャンセル", action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        buttons.addArrangedSubview(cancel)
        let start = button("読込み開始", action: #selector(start))
        start.keyEquivalent = "\r"
        buttons.addArrangedSubview(start)
        root.addArrangedSubview(buttons)
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    @objc private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "トラックの保存先"
        panel.prompt = "選択"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        directoryField.stringValue = url.path
    }

    @objc private func selectAllTracks() {
        trackChecks.filter(\.isEnabled).forEach { $0.state = .on }
    }

    @objc private func clearTrackSelection() {
        trackChecks.forEach { $0.state = .off }
    }

    @objc private func start() {
        let selected = trackChecks.compactMap { check -> DiscTrack? in
            guard check.state == .on, snapshot.tracks.indices.contains(check.tag) else { return nil }
            return snapshot.tracks[check.tag]
        }
        guard !selected.isEmpty else { present(CDMError.invalidTrackSelection); return }
        let dataOutput = DataTrackOutput.allCases[formatPopup.indexOfSelectedItem]
        if dataOutput == .iso2048, let unknown = selected.first(where: { $0.mode == .dataUnknown }) {
            present(CDMError.trackModeUnknown(unknown.number))
            return
        }
        let prefix = prefixField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !prefix.contains("/"), !prefix.contains(":"), !prefix.contains("\n"), !prefix.contains("\r") else {
            present(CDMError.invalidImageName)
            return
        }
        let directoryPath = directoryField.stringValue
        var isDirectory: ObjCBool = false
        guard !directoryPath.isEmpty,
              FileManager.default.fileExists(atPath: directoryPath, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            let error = NSError(domain: "CDMForMac", code: 1, userInfo: [NSLocalizedDescriptionKey: "保存先フォルダを選択してください。"]) 
            present(error)
            return
        }
        settings.dataTrackOutput = dataOutput
        settings.swapAudioChannels = swapCheck.state == .on
        onStart?(selected, URL(fileURLWithPath: directoryPath, isDirectory: true), prefix, settings)
    }

    @objc private func cancel() { onCancel?() }

    @objc private func dataFormatChanged() {
        let allowsUnknown = DataTrackOutput.allCases[formatPopup.indexOfSelectedItem] == .raw2352
        for check in trackChecks where snapshot.tracks[check.tag].mode == .dataUnknown {
            check.isEnabled = allowsUnknown
            check.state = allowsUnknown ? .on : .off
        }
    }

    private func present(_ error: Error) {
        let alert = NSAlert(error: error)
        if let window { alert.beginSheetModal(for: window) }
    }
}

@MainActor
final class ReadSettingsWindowController: NSWindowController, NSWindowDelegate {
    var onSave: ((ReadSettings) -> Void)?

    private var settings: ReadSettings
    private let retryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let delayPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let chunkPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let errorPolicyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let readMethodPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let readSpeedPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let subchannelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let c2Check = NSButton(checkboxWithTitle: "C2 error pointerを記録", target: nil, action: nil)
    private let swapCheck = NSButton(checkboxWithTitle: "WAVの左右チャンネルを交換", target: nil, action: nil)
    private let verboseCheck = NSButton(checkboxWithTitle: "チャンク単位の詳細ログを記録", target: nil, action: nil)
    private let retryValues = [0, 1, 3, 5, 10]
    private let delayValues = [0, 100, 250, 500, 1_000]
    private let chunkValues = [16, 32, 64, 128]

    init(settings: ReadSettings) {
        self.settings = settings
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 570, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "読取り設定"
        window.setFrameAutosaveName("CDMReadSettingsWindow")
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
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor), root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor), root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        retryPopup.addItems(withTitles: retryValues.map(String.init))
        retryPopup.selectItem(at: retryValues.firstIndex(of: settings.retryCount) ?? 2)
        delayPopup.addItems(withTitles: delayValues.map { "\($0) ms" })
        delayPopup.selectItem(at: delayValues.firstIndex(of: settings.retryDelayMilliseconds) ?? 2)
        chunkPopup.addItems(withTitles: chunkValues.map { "\($0) sectors" })
        chunkPopup.selectItem(at: chunkValues.firstIndex(of: settings.chunkSectorCount) ?? 2)
        formatPopup.addItems(withTitles: DataTrackOutput.allCases.map(\.displayName))
        formatPopup.selectItem(at: DataTrackOutput.allCases.firstIndex(of: settings.dataTrackOutput) ?? 0)
        errorPolicyPopup.addItems(withTitles: ReadErrorPolicy.allCases.map(\.displayName))
        errorPolicyPopup.selectItem(at: ReadErrorPolicy.allCases.firstIndex(of: settings.errorPolicy) ?? 0)
        readMethodPopup.addItems(withTitles: MMCReadMethod.allCases.map(\.displayName))
        readMethodPopup.selectItem(at: MMCReadMethod.allCases.firstIndex(of: settings.readMethod) ?? 0)
        readSpeedPopup.addItems(withTitles: CDReadSpeed.allCases.map(\.displayName))
        readSpeedPopup.selectItem(at: CDReadSpeed.allCases.firstIndex(of: settings.readSpeed) ?? 0)
        subchannelPopup.addItems(withTitles: SubchannelReadMode.allCases.map(\.displayName))
        subchannelPopup.selectItem(at: SubchannelReadMode.allCases.firstIndex(of: settings.subchannelMode) ?? 0)
        c2Check.state = settings.useC2Pointers ? .on : .off
        swapCheck.state = settings.swapAudioChannels ? .on : .off
        verboseCheck.state = settings.verboseLogging ? .on : .off

        let grid = NSGridView(numberOfColumns: 2, rows: 8)
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.xPlacement = .fill
        let rows: [(String, NSView)] = [
            ("読取り再試行回数:", retryPopup), ("再試行間隔:", delayPopup),
            ("一度に読む量:", chunkPopup), ("データトラック出力:", formatPopup),
            ("再試行後の処理:", errorPolicyPopup), ("読取り方式:", readMethodPopup),
            ("読取り速度:", readSpeedPopup), ("Subchannel:", subchannelPopup)
        ]
        for (index, row) in rows.enumerated() {
            grid.cell(atColumnIndex: 0, rowIndex: index).contentView = NSTextField(labelWithString: row.0)
            grid.cell(atColumnIndex: 1, rowIndex: index).contentView = row.1
        }
        root.addArrangedSubview(grid)
        root.addArrangedSubview(swapCheck)
        root.addArrangedSubview(c2Check)
        root.addArrangedSubview(verboseCheck)
        let note = NSTextField(wrappingLabelWithString: "対応しないMMC機能は自動的に無効化またはPOSIX rawへフォールバックします。ゼロ埋めしたsectorはログへ記録されます。")
        note.textColor = .secondaryLabelColor
        root.addArrangedSubview(note)
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.distribution = .gravityAreas
        buttons.addArrangedSubview(NSView())
        let save = NSButton(title: "保存", target: self, action: #selector(save))
        save.keyEquivalent = "\r"
        buttons.addArrangedSubview(save)
        root.addArrangedSubview(buttons)
    }

    @objc private func save() {
        settings.retryCount = retryValues[retryPopup.indexOfSelectedItem]
        settings.retryDelayMilliseconds = delayValues[delayPopup.indexOfSelectedItem]
        settings.chunkSectorCount = chunkValues[chunkPopup.indexOfSelectedItem]
        settings.dataTrackOutput = DataTrackOutput.allCases[formatPopup.indexOfSelectedItem]
        settings.errorPolicy = ReadErrorPolicy.allCases[errorPolicyPopup.indexOfSelectedItem]
        settings.readMethod = MMCReadMethod.allCases[readMethodPopup.indexOfSelectedItem]
        settings.readSpeed = CDReadSpeed.allCases[readSpeedPopup.indexOfSelectedItem]
        settings.subchannelMode = SubchannelReadMode.allCases[subchannelPopup.indexOfSelectedItem]
        settings.useC2Pointers = c2Check.state == .on
        settings.swapAudioChannels = swapCheck.state == .on
        settings.verboseLogging = verboseCheck.state == .on
        onSave?(settings)
        close()
    }
}
