@preconcurrency import AppKit
import UniformTypeIdentifiers

@MainActor
final class MasteringSheetController: NSWindowController {
    var onCreate: ((MasteringRequest) -> Void)?
    var onCancel: (() -> Void)?

    private let sourceField = NSTextField(string: "")
    private let destinationField = NSTextField(string: "")
    private let volumeField = NSTextField(string: "CDM_DISC")
    private let jolietCheck = NSButton(checkboxWithTitle: "Joliet拡張を追加（Windows互換）", target: nil, action: nil)

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "データCDマスタリング"
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 13
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        let explanation = NSTextField(wrappingLabelWithString:
            "フォルダの内容からISO 9660イメージを作成します。生成後、そのISOをCD-R/RWへ続けて書込めます。"
        )
        explanation.textColor = .secondaryLabelColor
        root.addArrangedSubview(explanation)

        let grid = NSGridView(numberOfColumns: 3, rows: 3)
        grid.rowSpacing = 10
        grid.columnSpacing = 9
        grid.xPlacement = .fill
        sourceField.isEditable = false
        sourceField.placeholderString = "マスタリング元フォルダ"
        destinationField.isEditable = false
        destinationField.placeholderString = "出力ISOファイル"
        grid.cell(atColumnIndex: 0, rowIndex: 0).contentView = NSTextField(labelWithString: "元フォルダ:")
        grid.cell(atColumnIndex: 1, rowIndex: 0).contentView = sourceField
        grid.cell(atColumnIndex: 2, rowIndex: 0).contentView = button("選択…", #selector(chooseSource))
        grid.cell(atColumnIndex: 0, rowIndex: 1).contentView = NSTextField(labelWithString: "出力ISO:")
        grid.cell(atColumnIndex: 1, rowIndex: 1).contentView = destinationField
        grid.cell(atColumnIndex: 2, rowIndex: 1).contentView = button("選択…", #selector(chooseDestination))
        grid.cell(atColumnIndex: 0, rowIndex: 2).contentView = NSTextField(labelWithString: "ボリューム名:")
        grid.cell(atColumnIndex: 1, rowIndex: 2).contentView = volumeField
        root.addArrangedSubview(grid)

        jolietCheck.state = .on
        root.addArrangedSubview(jolietCheck)
        let note = NSTextField(wrappingLabelWithString:
            "シンボリックリンクやmacOS固有メタデータはISO/Joliet上で変換される場合があります。既存ISOは処理成功時だけ置き換えます。"
        )
        note.textColor = .secondaryLabelColor
        root.addArrangedSubview(note)

        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .gravityAreas
        row.addArrangedSubview(NSView())
        let cancel = button("キャンセル", #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        row.addArrangedSubview(cancel)
        let create = button("ISOを作成", #selector(create))
        create.keyEquivalent = "\r"
        row.addArrangedSubview(create)
        root.addArrangedSubview(row)
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    @objc private func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "マスタリング元フォルダ"
        panel.prompt = "選択"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sourceField.stringValue = url.path
        if volumeField.stringValue == "CDM_DISC" {
            let candidate = url.lastPathComponent.uppercased()
            volumeField.stringValue = String(candidate.prefix(32))
        }
    }

    @objc private func chooseDestination() {
        let panel = NSSavePanel()
        panel.title = "ISOイメージの保存先"
        panel.prompt = "選択"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .diskImage]
        panel.nameFieldStringValue = "Mastered.iso"
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != "iso" { url = url.appendingPathExtension("iso") }
        destinationField.stringValue = url.path
    }

    @objc private func create() {
        let source = URL(fileURLWithPath: sourceField.stringValue, isDirectory: true)
        let destination = URL(fileURLWithPath: destinationField.stringValue)
        guard !sourceField.stringValue.isEmpty, !destinationField.stringValue.isEmpty else {
            present(message: "元フォルダと出力ISOを選択してください。")
            return
        }
        let volume = volumeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !volume.isEmpty, volume.count <= 32,
              !volume.contains("/"), !volume.contains(":"),
              !volume.contains("\n"), !volume.contains("\r") else {
            present(message: "ボリューム名は1〜32文字で、/、:、改行を含めないでください。")
            return
        }
        onCreate?(MasteringRequest(
            sourceDirectory: source,
            destinationISO: destination,
            volumeName: volume,
            includeJoliet: jolietCheck.state == .on
        ))
    }

    @objc private func cancel() { onCancel?() }

    private func present(message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "マスタリング設定を確認してください"
        alert.informativeText = message
        if let window { alert.beginSheetModal(for: window) }
    }
}

@MainActor
final class AudioMasteringSheetController: NSWindowController {
    var onCreate: ((AudioMasteringRequest) -> Void)?
    var onCancel: (() -> Void)?

    private let tracksField = NSTextField(wrappingLabelWithString: "WAVまたはraw CDDAファイルを選択してください")
    private let destinationField = NSTextField(string: "")
    private let titleField = NSTextField(string: "")
    private let performerField = NSTextField(string: "")
    private var sourceURLs: [URL] = []

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 650, height: 380),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.title = "オーディオCDマスタリング"
        super.init(window: window)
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
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        let explanation = NSTextField(wrappingLabelWithString:
            "44.1 kHz／16 bit／stereo PCM WAVと2352-byte整列済みraw CDDAを、選択順にCUE/IMGへまとめます。WAVのlittle-endian PCMはCDDA byte orderへ変換します。"
        )
        explanation.textColor = .secondaryLabelColor
        root.addArrangedSubview(explanation)

        let chooseTracks = NSButton(title: "音声トラックを選択…", target: self, action: #selector(chooseSources))
        root.addArrangedSubview(chooseTracks)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = tracksField
        tracksField.maximumNumberOfLines = 0
        tracksField.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 92).isActive = true
        root.addArrangedSubview(scroll)

        destinationField.isEditable = false
        destinationField.placeholderString = "出力IMGファイル"
        let grid = NSGridView(numberOfColumns: 3, rows: 3)
        grid.rowSpacing = 9; grid.columnSpacing = 9; grid.xPlacement = .fill
        grid.cell(atColumnIndex: 0, rowIndex: 0).contentView = NSTextField(labelWithString: "出力IMG:")
        grid.cell(atColumnIndex: 1, rowIndex: 0).contentView = destinationField
        grid.cell(atColumnIndex: 2, rowIndex: 0).contentView = NSButton(title: "選択…", target: self, action: #selector(chooseDestination))
        grid.cell(atColumnIndex: 0, rowIndex: 1).contentView = NSTextField(labelWithString: "アルバム名:")
        grid.cell(atColumnIndex: 1, rowIndex: 1).contentView = titleField
        grid.cell(atColumnIndex: 0, rowIndex: 2).contentView = NSTextField(labelWithString: "アーティスト:")
        grid.cell(atColumnIndex: 1, rowIndex: 2).contentView = performerField
        root.addArrangedSubview(grid)

        let note = NSTextField(wrappingLabelWithString:
            "アルバム名、アーティスト、ファイル名由来のtrack titleをCD-TEXT sidecarへ保存し、対応ドライブで書込み時に適用します。"
        )
        note.textColor = .secondaryLabelColor
        root.addArrangedSubview(note)
        let row = NSStackView()
        row.orientation = .horizontal; row.distribution = .gravityAreas
        row.addArrangedSubview(NSView())
        let cancel = NSButton(title: "キャンセル", target: self, action: #selector(cancel)); cancel.keyEquivalent = "\u{1b}"
        let create = NSButton(title: "CUE/IMGを作成", target: self, action: #selector(create)); create.keyEquivalent = "\r"
        row.addArrangedSubview(cancel); row.addArrangedSubview(create)
        root.addArrangedSubview(row)
    }

    @objc private func chooseSources() {
        let panel = NSOpenPanel()
        panel.title = "WAV／raw CDDAトラックを選択"
        panel.prompt = "選択"
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "wav") ?? .audio,
            UTType(filenameExtension: "raw") ?? .data,
            UTType(filenameExtension: "pcm") ?? .data,
            UTType(filenameExtension: "bin") ?? .data
        ]
        guard panel.runModal() == .OK else { return }
        sourceURLs = panel.urls
        tracksField.stringValue = sourceURLs.enumerated().map { String(format: "%02d  %@", $0.offset + 1, $0.element.lastPathComponent) }.joined(separator: "\n")
    }

    @objc private func chooseDestination() {
        let panel = NSSavePanel()
        panel.title = "オーディオCDイメージの保存先"; panel.prompt = "選択"
        panel.canCreateDirectories = true; panel.isExtensionHidden = false
        panel.allowedContentTypes = [UTType(filenameExtension: "img") ?? .data]
        panel.nameFieldStringValue = "AudioCD.img"
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != "img" { url = url.deletingPathExtension().appendingPathExtension("img") }
        destinationField.stringValue = url.path
    }

    @objc private func create() {
        guard !sourceURLs.isEmpty, !destinationField.stringValue.isEmpty else {
            present("音声トラックと出力IMGを選択してください。")
            return
        }
        let performer = performerField.stringValue
        let tracks = sourceURLs.map { url in
            AudioMasteringTrack(
                sourceURL: url,
                kind: url.pathExtension.lowercased() == "wav" ? .wave : .rawCDDA,
                title: url.deletingPathExtension().lastPathComponent,
                performer: performer
            )
        }
        onCreate?(AudioMasteringRequest(
            tracks: tracks, destinationImage: URL(fileURLWithPath: destinationField.stringValue),
            discTitle: titleField.stringValue, discPerformer: performer
        ))
    }

    @objc private func cancel() { onCancel?() }

    private func present(_ message: String) {
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "マスタリング設定を確認してください"; alert.informativeText = message
        if let window { alert.beginSheetModal(for: window) }
    }
}
