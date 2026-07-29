@preconcurrency import AppKit
import UniformTypeIdentifiers

@MainActor
final class ApplicationCoordinator: NSObject, NSMenuItemValidation {
    private let transport: any OpticalDriveTransport
    private let imager: DiscImager
    private let trackExtractor: TrackExtractor
    private let burnTransport: any DiscBurningTransport
    private let isoImageBuilder: ISOImageBuilder
    private let audioMasteringBuilder: AudioMasteringBuilder
    private let metadataService: DiscMetadataService
    private let mmcTransport: any MMCTransport
    private let advancedImager: AdvancedDiscImager
    private let subQAnalyzer: SubQAnalyzer
    private let logStore = LogStore()
    private let readSettingsStore = ReadSettingsStore()
    private let burnSettingsStore = BurnSettingsStore()

    private lazy var mainWindowController = MainWindowController()
    private lazy var tocWindowController = TOCWindowController()
    private lazy var logWindowController = LogWindowController(store: logStore)
    private lazy var driveInfoWindowController = DriveInfoWindowController()
    private lazy var discMetadataWindowController = DiscMetadataWindowController()
    private var readSettingsWindowController: ReadSettingsWindowController?
    private var trackSelectionController: TrackExtractionSheetController?
    private var masteringSheetController: MasteringSheetController?
    private var audioMasteringSheetController: AudioMasteringSheetController?
    private var progressSheetController: ProgressSheetController?

    private var drives: [OpticalDrive] = []
    private var selectedDrive: OpticalDrive?
    private var snapshot: DiscSnapshot?
    private var recognitionTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?
    private var trackTask: Task<Void, Never>?
    private var burnTask: Task<Void, Never>?
    private var eraseTask: Task<Void, Never>?
    private var duplicateTask: Task<Void, Never>?
    private var masteringTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var subQTask: Task<Void, Never>?
    private var mmcCapabilities: MMCCapabilities?
    private var pendingTermination = false

    private var isOperating: Bool {
        imageTask != nil || trackTask != nil || burnTask != nil || eraseTask != nil || duplicateTask != nil || masteringTask != nil || metadataTask != nil || subQTask != nil
    }

    override init() {
        let mmc = BSDMMCTransport()
        transport = SystemOpticalDriveTransport()
        mmcTransport = mmc
        imager = DiscImager(mmcTransport: mmc)
        trackExtractor = TrackExtractor(mmcTransport: mmc)
        burnTransport = SystemDiscBurningTransport()
        isoImageBuilder = ISOImageBuilder()
        audioMasteringBuilder = AudioMasteringBuilder()
        metadataService = DiscMetadataService()
        advancedImager = AdvancedDiscImager(transport: mmc)
        subQAnalyzer = SubQAnalyzer(transport: mmc)
        super.init()
    }

    func start() {
        configureCallbacks()
        buildMainMenu()
        positionInitialWindowsIfNeeded()
        mainWindowController.showWindow(nil)

        let defaults = UserDefaults.standard
        let tocVisible = defaults.object(forKey: "TOCWindowVisible") as? Bool ?? true
        let logVisible = defaults.object(forKey: "LogWindowVisible") as? Bool ?? false
        if tocVisible { tocWindowController.showWindow(nil) }
        if logVisible { logWindowController.showWindow(nil) }
        mainWindowController.window?.makeKeyAndOrderFront(nil)

        logStore.add(.info, "CDM for Mac 0.6.0 を起動しました")
        refreshDrives()
    }

    private func configureCallbacks() {
        mainWindowController.onDriveChanged = { [weak self] index in self?.selectDrive(at: index) }
        mainWindowController.onCreateImage = { [weak self] in self?.chooseImageDestination() }
        mainWindowController.onWriteImage = { [weak self] in self?.chooseBurnImage() }
        mainWindowController.onDuplicate = { [weak self] in self?.startDuplication() }
        mainWindowController.onMastering = { [weak self] in self?.showMastering() }
        mainWindowController.onAnalyzeSubQ = { [weak self] in self?.startNativeSubQAnalysis() }
        mainWindowController.onExtractTracks = { [weak self] in self?.showTrackSelection() }
        mainWindowController.onRefresh = { [weak self] in self?.refreshDrives() }
        mainWindowController.onCloseRequested = { NSApp.terminate(nil) }
    }

    func refreshDrives() {
        guard !isOperating else { return }
        recognitionTask?.cancel()
        snapshot = nil
        mmcCapabilities = nil
        tocWindowController.update(snapshot: nil)
        mainWindowController.setStatus("光学ドライブを検索しています…")
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "光学ドライブを再検索します")

        recognitionTask = Task { [weak self, transport] in
            let found = await transport.scanDrives()
            guard !Task.isCancelled, let self else { return }
            self.drives = found
            let savedID = UserDefaults.standard.string(forKey: "SelectedDriveID")
            let selectedIndex = savedID.flatMap { id in found.firstIndex(where: { $0.id == id }) } ?? (found.isEmpty ? nil : 0)
            self.mainWindowController.updateDrives(found, selectedIndex: selectedIndex)
            self.mainWindowController.setBusy(false, canCreateImage: false)
            self.recognitionTask = nil

            guard let selectedIndex else {
                self.selectedDrive = nil
                self.mainWindowController.setStatus("光学ドライブが見つかりません")
                self.logStore.add(.warning, "光学ドライブが見つかりません")
                return
            }
            self.logStore.add(.success, "\(found.count)台の光学ドライブを検出しました")
            self.selectDrive(at: selectedIndex)
        }
    }

    private func selectDrive(at index: Int) {
        guard drives.indices.contains(index), !isOperating else { return }
        let drive = drives[index]
        selectedDrive = drive
        snapshot = nil
        UserDefaults.standard.set(drive.id, forKey: "SelectedDriveID")
        tocWindowController.update(snapshot: nil)
        mainWindowController.setStatus("\(drive.displayName) のディスクを確認しています…")
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "ドライブを選択: \(drive.displayName) [\(drive.interconnect)]")

        recognitionTask?.cancel()
        recognitionTask = Task { [weak self, transport] in
            do {
                let loaded = try await transport.loadDisc(in: drive)
                guard !Task.isCancelled, let self, self.selectedDrive?.id == drive.id else { return }
                let capabilities = await Task.detached { [mmcTransport = self.mmcTransport] in
                    mmcTransport.probe(snapshot: loaded)
                }.value
                self.snapshot = loaded
                self.mmcCapabilities = capabilities
                self.tocWindowController.update(snapshot: loaded)
                self.mainWindowController.setStatus(
                    "\(loaded.mediaType)  |  \(loaded.sessionCount) session  |  \(loaded.tracks.count) track"
                )
                let canCreate = self.canCreateImage(from: loaded)
                self.mainWindowController.setBusy(
                    false,
                    canCreateImage: canCreate,
                    canExtractTracks: self.canExtractTracks(from: loaded),
                    canWrite: drive.writeCapabilities.canWriteCD,
                    canDuplicate: canCreate && drive.writeCapabilities.canWriteCD
                )
                self.logStore.add(
                    canCreate ? .success : .warning,
                    "ディスクを認識: \(loaded.mediaType), \(loaded.sessionCount) session, \(loaded.tracks.count) track"
                )
                self.logStore.add(.info, "MMC能力: \(capabilities.diagnostic)")
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.snapshot = nil
                self.mmcCapabilities = nil
                self.tocWindowController.update(snapshot: nil)
                self.mainWindowController.setStatus(error.localizedDescription)
                self.mainWindowController.setBusy(
                    false,
                    canCreateImage: false,
                    canWrite: drive.writeCapabilities.canWriteCD
                )
                if case CDMError.noMedia = error {
                    self.logStore.add(.info, "ドライブにCDがありません")
                } else {
                    self.logStore.add(.error, error.localizedDescription)
                }
            }
            self?.recognitionTask = nil
        }
    }

    private func chooseImageDestination() {
        guard let snapshot else { NSSound.beep(); return }
        let settings = readSettingsStore.settings
        let advanced = usesAdvancedImaging(snapshot: snapshot, settings: settings)
        do {
            if snapshot.sessionCount > 1, settings.subchannelMode == .none {
                throw CDMError.multiSessionUnsupported(snapshot.sessionCount)
            }
            if !advanced, let track = snapshot.tracks.first(where: { $0.mode == .dataUnknown }) {
                throw CDMError.trackModeUnknown(track.number)
            }
        } catch {
            present(error: error)
            return
        }

        let panel = NSSavePanel()
        panel.title = "CDイメージの保存先"
        panel.prompt = "イメージ作成"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [UTType(filenameExtension: "img") ?? .data]
        panel.nameFieldStringValue = "CDImage.img"
        guard panel.runModal() == .OK, var imageURL = panel.url else { return }
        if imageURL.pathExtension.lowercased() != "img" {
            imageURL = imageURL.deletingPathExtension().appendingPathExtension("img")
        }
        let outputURLs = advanced
            ? AdvancedImageOutput.make(baseImageURL: imageURL, snapshot: snapshot, settings: settings).allURLs
            : [imageURL, imageURL.deletingPathExtension().appendingPathExtension("cue")]
        if outputURLs.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "既存の出力ファイルを置き換えますか？"
            alert.informativeText = outputURLs.map(\.lastPathComponent).joined(separator: "、") + " が置き換え対象です。処理が完了するまで既存ファイルは保持されます。"
            alert.addButton(withTitle: "置き換える")
            alert.addButton(withTitle: "キャンセル")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        startImaging(snapshot: snapshot, imageURL: imageURL, advanced: advanced)
    }

    private func startImaging(snapshot: DiscSnapshot, imageURL: URL, advanced: Bool = false) {
        guard !isOperating else { return }
        let sheet = ProgressSheetController(
            title: advanced ? "高度イメージ作成" : "イメージ作成",
            message: advanced ? "main/subchannelを読取っています" : "CDイメージを作成しています"
        )
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.imageTask?.cancel()
        }
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false, canExtractTracks: false)
        logStore.add(.info, "イメージ作成を開始: \(imageURL.lastPathComponent)")

        let drive = snapshot.drive
        let settings = readSettingsStore.settings
        imageTask = Task { [weak self, imager, advancedImager, transport] in
            do {
                let verifier: DiscImager.Verifier = { try await transport.loadDisc(in: drive).fingerprint }
                let progress: DiscImager.ProgressHandler = { [weak self] progress in await self?.updateImageProgress(progress) }
                let diagnostic: DiscImager.DiagnosticHandler = { [weak self] severity, message in await self?.recordDiagnostic(severity, message) }
                if advanced {
                    try await advancedImager.createImage(
                        snapshot: snapshot, destination: imageURL, settings: settings,
                        verifyFingerprint: verifier, progress: progress, diagnostic: diagnostic
                    )
                } else {
                    try await imager.createImage(
                        snapshot: snapshot, destination: imageURL, settings: settings,
                        verifyFingerprint: verifier, progress: progress, diagnostic: diagnostic
                    )
                }
                guard let self else { return }
                self.logStore.add(.success, "イメージ作成が完了: \(imageURL.lastPathComponent)")
                self.finishImaging(message: "イメージ作成が完了しました", error: nil)
            } catch is CancellationError {
                guard let self else { return }
                self.logStore.add(.warning, "イメージ作成を中止しました")
                self.finishImaging(message: "イメージ作成を中止しました", error: nil)
            } catch {
                guard let self else { return }
                self.logStore.add(.error, error.localizedDescription)
                self.finishImaging(message: "イメージ作成に失敗しました", error: error)
            }
        }
    }

    private func updateImageProgress(_ progress: ImageProgress) {
        progressSheetController?.update(progress)
    }

    private func finishImaging(message: String, error: Error?) {
        if let sheetWindow = progressSheetController?.window,
           let mainWindow = mainWindowController.window {
            mainWindow.endSheet(sheetWindow)
        }
        progressSheetController = nil
        imageTask = nil
        mainWindowController.setBusy(
            false,
            canCreateImage: snapshot.map(canCreateImage(from:)) ?? false,
            canExtractTracks: snapshot.map(canExtractTracks(from:)) ?? false,
            canWrite: selectedDrive?.writeCapabilities.canWriteCD ?? false,
            canDuplicate: canDuplicateCurrentDisc
        )
        mainWindowController.setStatus(message)

        if pendingTermination {
            pendingTermination = false
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        if let error { present(error: error) }
    }

    // MARK: CD writing and erasing

    private func chooseBurnImage() {
        guard !isOperating, let drive = selectedDrive else { NSSound.beep(); return }
        guard drive.writeCapabilities.canWriteCD else { present(error: CDMError.burnUnsupported); return }

        let panel = NSOpenPanel()
        panel.title = "書込むCDイメージを選択"
        panel.prompt = "選択"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "cue") ?? .data,
            UTType(filenameExtension: "iso") ?? .diskImage,
            .json
        ]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let plan = try BurnImagePlan.inspect(url: url)
            let media = try burnTransport.inspectMedia(in: drive)
            guard media.isBlank || media.isAppendable else { throw CDMError.blankMediaRequired }
            try validateBurnCapacity(plan: plan, media: media)
            guard let settings = confirmBurn(plan: plan, media: media, drive: drive) else { return }
            burnSettingsStore.save(settings)
            startBurn(plan: plan, drive: drive, settings: settings)
        } catch {
            logStore.add(.error, error.localizedDescription)
            present(error: error)
        }
    }

    private func confirmBurn(
        plan: BurnImagePlan,
        media: BurnMediaSnapshot,
        drive: OpticalDrive
    ) -> BurnSettings? {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "このCDへ書込みますか？"
        let size = ByteCountFormatter.string(fromByteCount: plan.dataByteCount, countStyle: .file)
        var details = "入力: \(plan.layoutURL.lastPathComponent)（\(plan.kind.rawValue)、\(plan.trackCount) track、\(size)）\nメディア: \(media.mediaType)"
        if !media.isBlank { details += "（既存sessionへ追記）" }
        if plan.cdText != nil { details += "\nCD-TEXT: あり" }
        if plan.kind == .advanced { details += "\nSubchannel: raw P-W（P/Qはドライブ側で再生成）" }
        alert.informativeText = details + "\n\n開始後はメディアの内容が変更されます。"
        let accessory = BurnSettingsAccessoryView(
            media: media,
            capabilities: drive.writeCapabilities,
            settings: burnSettingsStore.settings
        )
        alert.accessoryView = accessory
        alert.addButton(withTitle: "書込み開始")
        alert.addButton(withTitle: "キャンセル")
        return alert.runModal() == .alertFirstButtonReturn ? accessory.settings : nil
    }

    private func startBurn(plan: BurnImagePlan, drive: OpticalDrive, settings: BurnSettings) {
        guard !isOperating else { return }
        let sheet = ProgressSheetController(title: "CD書込み", message: "CDへ書込んでいます")
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.burnTask?.cancel()
        }
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.warning, "CD書込みを開始: \(plan.layoutURL.lastPathComponent) -> \(drive.displayName)")

        burnTask = Task { [weak self, burnTransport] in
            do {
                try await burnTransport.burn(plan: plan, to: drive, settings: settings) { [weak self] progress in
                    self?.progressSheetController?.update(progress)
                }
                guard let self else { return }
                self.logStore.add(.success, "CD書込みが完了しました")
                self.finishBurn(message: "CD書込みが完了しました", error: nil)
            } catch is CancellationError {
                guard let self else { return }
                self.logStore.add(.warning, "CD書込みを中止しました")
                self.finishBurn(message: "CD書込みを中止しました", error: nil)
            } catch {
                guard let self else { return }
                self.logStore.add(.error, error.localizedDescription)
                self.finishBurn(message: "CD書込みに失敗しました", error: error)
            }
        }
    }

    private func finishBurn(message: String, error: Error?) {
        let wasTerminating = pendingTermination
        endProgressSheet()
        burnTask = nil
        snapshot = nil
        tocWindowController.update(snapshot: nil)
        mainWindowController.setStatus(message)
        restoreControls()
        finishPendingTerminationIfNeeded()
        if !wasTerminating, let error { present(error: error) }
    }

    private func chooseEraseType() {
        guard !isOperating, let drive = selectedDrive else { NSSound.beep(); return }
        do {
            let media = try burnTransport.inspectMedia(in: drive)
            guard media.isErasable else { throw CDMError.eraseUnsupported }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "CD-RWを消去しますか？"
            alert.informativeText = "\(media.mediaType) の内容は失われ、元に戻せません。完全消去は長時間かかります。"
            alert.addButton(withTitle: "高速消去")
            alert.addButton(withTitle: "完全消去")
            alert.addButton(withTitle: "キャンセル")
            let response = alert.runModal()
            let type: DiscEraseType
            if response == .alertFirstButtonReturn { type = .quick }
            else if response == .alertSecondButtonReturn { type = .complete }
            else { return }
            startErase(drive: drive, type: type)
        } catch {
            logStore.add(.error, error.localizedDescription)
            present(error: error)
        }
    }

    private func startErase(drive: OpticalDrive, type: DiscEraseType) {
        let sheet = ProgressSheetController(title: "CD-RW消去", message: "CD-RWを消去しています")
        sheet.setCancelable(false)
        progressSheetController = sheet
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.warning, "CD-RWの\(type.displayName)を開始")
        eraseTask = Task { [weak self, burnTransport] in
            do {
                try await burnTransport.erase(drive: drive, type: type) { [weak self] progress in
                    self?.progressSheetController?.update(progress)
                }
                guard let self else { return }
                self.logStore.add(.success, "CD-RWの消去が完了しました")
                self.finishErase(message: "CD-RWの消去が完了しました", error: nil)
            } catch {
                guard let self else { return }
                self.logStore.add(.error, error.localizedDescription)
                self.finishErase(message: "CD-RWの消去に失敗しました", error: error)
            }
        }
    }

    private func finishErase(message: String, error: Error?) {
        endProgressSheet()
        eraseTask = nil
        snapshot = nil
        tocWindowController.update(snapshot: nil)
        mainWindowController.setStatus(message)
        restoreControls()
        if let error { present(error: error) }
    }

    // MARK: CD duplication

    private func startDuplication() {
        guard !isOperating, let snapshot, canCreateImage(from: snapshot),
              snapshot.drive.writeCapabilities.canWriteCD else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "このCDを複製しますか？"
        alert.informativeText = "元CDを一時イメージへ読取った後、同じドライブへ空のCD-R/RWを挿入して書込みます。一時イメージは処理後に削除されます。"
        alert.addButton(withTitle: "複製を開始")
        alert.addButton(withTitle: "キャンセル")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CDMForMac-Duplicate-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false) }
        catch { present(error: error); return }
        let imageURL = temporaryDirectory.appendingPathComponent("Duplicate.img")
        let cueURL = temporaryDirectory.appendingPathComponent("Duplicate.cue")
        let sheet = ProgressSheetController(title: "CD複製", message: "元CDを読取っています")
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.duplicateTask?.cancel()
        }
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "CD複製の読取りを開始")

        let drive = snapshot.drive
        let readSettings = readSettingsStore.settings
        duplicateTask = Task { [weak self, imager, transport, burnTransport] in
            guard let self else { return }
            do {
                try await imager.createImage(
                    snapshot: snapshot,
                    destination: imageURL,
                    settings: readSettings,
                    verifyFingerprint: { try await transport.loadDisc(in: drive).fingerprint },
                    progress: { [weak self] progress in await self?.updateImageProgress(progress) },
                    diagnostic: { [weak self] severity, message in await self?.recordDiagnostic(severity, message) }
                )
                try Task.checkCancellation()
                self.logStore.add(.success, "複製用一時イメージの作成が完了")
                _ = burnTransport.eject(drive: drive)
                self.endProgressSheet()

                let media = try self.waitForBlankDisc(in: drive)
                let plan = try BurnImagePlan.inspect(url: cueURL)
                try self.validateBurnCapacity(plan: plan, media: media)
                guard let settings = self.confirmBurn(plan: plan, media: media, drive: drive) else {
                    throw CancellationError()
                }
                self.burnSettingsStore.save(settings)
                let writeSheet = ProgressSheetController(title: "CD複製", message: "複製先CDへ書込んでいます")
                self.progressSheetController = writeSheet
                writeSheet.onCancel = { [weak self] in
                    self?.progressSheetController?.setCancelling()
                    self?.duplicateTask?.cancel()
                }
                if let sheetWindow = writeSheet.window { await mainWindow.beginSheet(sheetWindow) }
                try await burnTransport.burn(plan: plan, to: drive, settings: settings) { [weak self] progress in
                    self?.progressSheetController?.update(progress)
                }
                self.logStore.add(.success, "CD複製が完了しました")
                self.finishDuplication(temporaryDirectory: temporaryDirectory, message: "CD複製が完了しました", error: nil)
            } catch is CancellationError {
                self.logStore.add(.warning, "CD複製を中止しました")
                self.finishDuplication(temporaryDirectory: temporaryDirectory, message: "CD複製を中止しました", error: nil)
            } catch {
                self.logStore.add(.error, error.localizedDescription)
                self.finishDuplication(temporaryDirectory: temporaryDirectory, message: "CD複製に失敗しました", error: error)
            }
        }
    }

    private func waitForBlankDisc(in drive: OpticalDrive) throws -> BurnMediaSnapshot {
        while true {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "複製先の空ディスクを挿入してください"
            alert.informativeText = "元CDを取り出し、空のCD-RまたはCD-RWを挿入して、ドライブの準備が完了してから続けてください。"
            alert.addButton(withTitle: "確認して続ける")
            alert.addButton(withTitle: "キャンセル")
            guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            do {
                let media = try burnTransport.inspectMedia(in: drive)
                guard media.isBlank else { throw CDMError.blankMediaRequired }
                return media
            } catch {
                let retry = NSAlert()
                retry.alertStyle = .warning
                retry.messageText = "複製先ディスクを確認できません"
                retry.informativeText = error.localizedDescription
                retry.addButton(withTitle: "もう一度確認")
                retry.addButton(withTitle: "キャンセル")
                guard retry.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            }
        }
    }

    private func finishDuplication(temporaryDirectory: URL, message: String, error: Error?) {
        let wasTerminating = pendingTermination
        endProgressSheet()
        do { try FileManager.default.removeItem(at: temporaryDirectory) }
        catch { logStore.add(.warning, "一時フォルダを削除できませんでした: \(temporaryDirectory.path)") }
        duplicateTask = nil
        snapshot = nil
        tocWindowController.update(snapshot: nil)
        mainWindowController.setStatus(message)
        restoreControls()
        finishPendingTerminationIfNeeded()
        if !wasTerminating, let error { present(error: error) }
    }

    private func validateBurnCapacity(plan: BurnImagePlan, media: BurnMediaSnapshot) throws {
        let required = plan.requiredBlocks + 300
        guard media.freeBlocks == 0 || media.freeBlocks >= required else {
            throw CDMError.burnCapacityInsufficient(required: required, available: media.freeBlocks)
        }
    }

    private func endProgressSheet() {
        if let sheetWindow = progressSheetController?.window,
           let mainWindow = mainWindowController.window,
           sheetWindow.sheetParent != nil {
            mainWindow.endSheet(sheetWindow)
        }
        progressSheetController = nil
    }

    private func restoreControls() {
        mainWindowController.setBusy(
            false,
            canCreateImage: snapshot.map(canCreateImage(from:)) ?? false,
            canExtractTracks: snapshot.map(canExtractTracks(from:)) ?? false,
            canWrite: selectedDrive?.writeCapabilities.canWriteCD ?? false,
            canDuplicate: canDuplicateCurrentDisc
        )
    }

    private func finishPendingTerminationIfNeeded() {
        guard pendingTermination else { return }
        pendingTermination = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    // MARK: Data / Audio CD mastering

    private func showMastering() {
        guard !isOperating else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "マスタリング形式を選択"
        alert.informativeText = "データCDはフォルダからISOを、オーディオCDはWAV/raw CDDAからCUE/IMGとCD-TEXTを生成します。"
        alert.addButton(withTitle: "オーディオCD")
        alert.addButton(withTitle: "データCD")
        alert.addButton(withTitle: "キャンセル")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn { showAudioMastering() }
        else if response == .alertSecondButtonReturn { showDataMastering() }
    }

    private func showDataMastering() {
        guard !isOperating, let mainWindow = mainWindowController.window else { NSSound.beep(); return }
        let controller = MasteringSheetController()
        masteringSheetController = controller
        controller.onCancel = { [weak self, weak controller] in
            guard let self, let sheet = controller?.window else { return }
            mainWindow.endSheet(sheet)
            self.masteringSheetController = nil
        }
        controller.onCreate = { [weak self, weak controller] request in
            guard let self, let sheet = controller?.window else { return }
            if FileManager.default.fileExists(atPath: request.destinationISO.path) {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "既存のISOを置き換えますか？"
                alert.informativeText = "処理が完了するまで既存ファイルは保持されます。"
                alert.addButton(withTitle: "置き換える")
                alert.addButton(withTitle: "キャンセル")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            mainWindow.endSheet(sheet)
            self.masteringSheetController = nil
            self.startMastering(request)
        }
        if let sheet = controller.window { mainWindow.beginSheet(sheet) }
    }

    private func showAudioMastering() {
        guard !isOperating, let mainWindow = mainWindowController.window else { NSSound.beep(); return }
        let controller = AudioMasteringSheetController()
        audioMasteringSheetController = controller
        controller.onCancel = { [weak self, weak controller] in
            guard let self, let sheet = controller?.window else { return }
            mainWindow.endSheet(sheet)
            self.audioMasteringSheetController = nil
        }
        controller.onCreate = { [weak self, weak controller] request in
            guard let self, let sheet = controller?.window else { return }
            let outputs = AudioMasteringOutput.make(destinationImage: request.destinationImage)
            if outputs.allURLs.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                let alert = NSAlert(); alert.alertStyle = .warning
                alert.messageText = "既存のオーディオCDイメージを置き換えますか？"
                alert.informativeText = outputs.allURLs.map(\.lastPathComponent).joined(separator: "、") + " が置き換え対象です。"
                alert.addButton(withTitle: "置き換える"); alert.addButton(withTitle: "キャンセル")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            mainWindow.endSheet(sheet)
            self.audioMasteringSheetController = nil
            self.startAudioMastering(request)
        }
        if let sheet = controller.window { mainWindow.beginSheet(sheet) }
    }

    private func startAudioMastering(_ request: AudioMasteringRequest) {
        guard !isOperating else { return }
        let sheet = ProgressSheetController(title: "オーディオCDマスタリング", message: "CUE/IMGを作成しています")
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling(); self?.masteringTask?.cancel()
        }
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow); mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "オーディオCDマスタリングを開始: \(request.tracks.count) track")
        masteringTask = Task { [weak self, audioMasteringBuilder] in
            do {
                try await audioMasteringBuilder.create(request: request) { [weak self] progress in
                    await self?.updateMasteringProgress(progress)
                }
                guard let self else { return }
                self.logStore.add(.success, "オーディオCDイメージを作成: \(request.destinationImage.lastPathComponent)")
                self.finishAudioMastering(request: request, error: nil)
            } catch is CancellationError {
                guard let self else { return }
                self.logStore.add(.warning, "オーディオCDマスタリングを中止しました")
                self.finishAudioMastering(request: request, error: nil, cancelled: true)
            } catch {
                guard let self else { return }
                self.logStore.add(.error, error.localizedDescription)
                self.finishAudioMastering(request: request, error: error)
            }
        }
    }

    private func finishAudioMastering(request: AudioMasteringRequest, error: Error?, cancelled: Bool = false) {
        let wasTerminating = pendingTermination
        endProgressSheet(); masteringTask = nil; restoreControls()
        mainWindowController.setStatus(cancelled ? "マスタリングを中止しました" : (error == nil ? "オーディオCDイメージを作成しました" : "マスタリングに失敗しました"))
        finishPendingTerminationIfNeeded()
        guard !wasTerminating else { return }
        if let error { present(error: error); return }
        guard !cancelled else { return }
        let cueURL = AudioMasteringOutput.make(destinationImage: request.destinationImage).cueURL
        let alert = NSAlert(); alert.messageText = "オーディオCDイメージを作成しました"; alert.informativeText = cueURL.path
        if selectedDrive?.writeCapabilities.canWriteCD == true {
            alert.addButton(withTitle: "CDへ書込む"); alert.addButton(withTitle: "完了")
            if alert.runModal() == .alertFirstButtonReturn { burnMasteredFile(cueURL) }
        } else { alert.addButton(withTitle: "完了"); alert.runModal() }
    }

    private func startMastering(_ request: MasteringRequest) {
        guard !isOperating else { return }
        let sheet = ProgressSheetController(title: "データCDマスタリング", message: "ISOイメージを作成しています")
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.masteringTask?.cancel()
            Task { await self?.isoImageBuilder.cancel() }
        }
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "データCDマスタリングを開始: \(request.sourceDirectory.lastPathComponent)")
        masteringTask = Task { [weak self, isoImageBuilder] in
            do {
                try await isoImageBuilder.createISO(request: request) { [weak self] progress in
                    await self?.updateMasteringProgress(progress)
                }
                guard let self else { return }
                self.logStore.add(.success, "ISOイメージを作成: \(request.destinationISO.lastPathComponent)")
                self.finishMastering(request: request, error: nil)
            } catch is CancellationError {
                guard let self else { return }
                self.logStore.add(.warning, "データCDマスタリングを中止しました")
                self.finishMastering(request: request, error: nil, cancelled: true)
            } catch {
                guard let self else { return }
                self.logStore.add(.error, error.localizedDescription)
                self.finishMastering(request: request, error: error)
            }
        }
    }

    private func updateMasteringProgress(_ progress: MasteringProgress) {
        progressSheetController?.update(progress)
    }

    private func finishMastering(request: MasteringRequest, error: Error?, cancelled: Bool = false) {
        let wasTerminating = pendingTermination
        endProgressSheet()
        masteringTask = nil
        restoreControls()
        if cancelled {
            mainWindowController.setStatus("マスタリングを中止しました")
        } else if error != nil {
            mainWindowController.setStatus("マスタリングに失敗しました")
        } else {
            mainWindowController.setStatus("ISOイメージを作成しました")
        }
        finishPendingTerminationIfNeeded()
        guard !wasTerminating else { return }
        if let error { present(error: error); return }
        guard !cancelled else { return }

        let alert = NSAlert()
        alert.messageText = "ISOイメージを作成しました"
        alert.informativeText = request.destinationISO.path
        if selectedDrive?.writeCapabilities.canWriteCD == true {
            alert.addButton(withTitle: "CDへ書込む")
            alert.addButton(withTitle: "完了")
            if alert.runModal() == .alertFirstButtonReturn { burnMasteredFile(request.destinationISO) }
        } else {
            alert.addButton(withTitle: "完了")
            alert.runModal()
        }
    }

    private func burnMasteredFile(_ url: URL) {
        guard let drive = selectedDrive else { return }
        do {
            let plan = try BurnImagePlan.inspect(url: url)
            let media = try burnTransport.inspectMedia(in: drive)
            guard media.isBlank || media.isAppendable else { throw CDMError.blankMediaRequired }
            try validateBurnCapacity(plan: plan, media: media)
            guard let settings = confirmBurn(plan: plan, media: media, drive: drive) else { return }
            burnSettingsStore.save(settings)
            startBurn(plan: plan, drive: drive, settings: settings)
        } catch {
            present(error: error)
        }
    }

    private func showTrackSelection() {
        guard !isOperating, let snapshot, canExtractTracks(from: snapshot),
              let mainWindow = mainWindowController.window else {
            NSSound.beep()
            return
        }
        let controller = TrackExtractionSheetController(snapshot: snapshot, settings: readSettingsStore.settings)
        trackSelectionController = controller
        controller.onCancel = { [weak self, weak controller] in
            guard let self, let sheet = controller?.window else { return }
            mainWindow.endSheet(sheet)
            self.trackSelectionController = nil
        }
        controller.onStart = { [weak self, weak controller] tracks, directory, prefix, settings in
            guard let self, let sheet = controller?.window else { return }
            self.readSettingsStore.save(settings)
            let requests = self.trackRequests(tracks: tracks, directory: directory, prefix: prefix, settings: settings)
            guard self.confirmReplacing(requests: requests) else { return }
            mainWindow.endSheet(sheet)
            self.trackSelectionController = nil
            self.startTrackExtraction(snapshot: snapshot, requests: requests, settings: settings)
        }
        guard let sheet = controller.window else { return }
        mainWindow.beginSheet(sheet)
    }

    private func trackRequests(
        tracks: [DiscTrack],
        directory: URL,
        prefix: String,
        settings: ReadSettings
    ) -> [TrackExtractionRequest] {
        tracks.map { track in
            let format: TrackOutputFormat
            let pathExtension: String
            if track.mode == .audio {
                format = .wave
                pathExtension = "wav"
            } else {
                switch settings.dataTrackOutput {
                case .iso2048:
                    format = .iso2048
                    pathExtension = "iso"
                case .raw2352:
                    format = .raw2352
                    pathExtension = "bin"
                }
            }
            let name = String(format: "%@_%02d.%@", prefix, track.number, pathExtension)
            return TrackExtractionRequest(
                track: track,
                destination: directory.appendingPathComponent(name),
                format: format
            )
        }
    }

    private func confirmReplacing(requests: [TrackExtractionRequest]) -> Bool {
        let existing = requests.filter { FileManager.default.fileExists(atPath: $0.destination.path) }
        guard !existing.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "既存のトラックファイルを置き換えますか？"
        let names = existing.prefix(5).map(\.destination.lastPathComponent).joined(separator: "、")
        let suffix = existing.count > 5 ? " ほか\(existing.count - 5)件" : ""
        alert.informativeText = "\(names)\(suffix) が対象です。各トラックの読取りが完了するまで既存ファイルは保持されます。"
        alert.addButton(withTitle: "置き換える")
        alert.addButton(withTitle: "キャンセル")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func startTrackExtraction(
        snapshot: DiscSnapshot,
        requests: [TrackExtractionRequest],
        settings: ReadSettings
    ) {
        guard !isOperating, !requests.isEmpty else { return }
        let sheet = ProgressSheetController(title: "トラック読込", message: "トラックを読取っています")
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.trackTask?.cancel()
        }
        guard let mainWindow = mainWindowController.window, let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false, canExtractTracks: false)
        logStore.add(.info, "トラック読込を開始: \(requests.count) track")

        let drive = snapshot.drive
        trackTask = Task { [weak self, trackExtractor, transport] in
            do {
                for (index, request) in requests.enumerated() {
                    try Task.checkCancellation()
                    try await trackExtractor.extract(
                        snapshot: snapshot,
                        request: request,
                        settings: settings,
                        verifyFingerprint: { try await transport.loadDisc(in: drive).fingerprint },
                        progress: { [weak self] progress in
                            await self?.updateTrackProgress(progress, completedTrack: index, totalTracks: requests.count)
                        },
                        diagnostic: { [weak self] severity, message in
                            await self?.recordDiagnostic(severity, message)
                        }
                    )
                }
                guard let self else { return }
                self.logStore.add(.success, "トラック読込が完了: \(requests.count) track")
                self.finishTrackExtraction(message: "トラック読込が完了しました", error: nil)
            } catch is CancellationError {
                guard let self else { return }
                self.logStore.add(.warning, "トラック読込を中止しました")
                self.finishTrackExtraction(message: "トラック読込を中止しました", error: nil)
            } catch {
                guard let self else { return }
                self.logStore.add(.error, error.localizedDescription)
                self.finishTrackExtraction(message: "トラック読込に失敗しました", error: error)
            }
        }
    }

    private func updateTrackProgress(_ progress: TrackExtractionProgress, completedTrack: Int, totalTracks: Int) {
        progressSheetController?.update(progress, completedTrack: completedTrack, totalTracks: totalTracks)
    }

    private func recordDiagnostic(_ severity: LogSeverity, _ message: String) {
        logStore.add(severity, message)
    }

    private func finishTrackExtraction(message: String, error: Error?) {
        if let sheetWindow = progressSheetController?.window,
           let mainWindow = mainWindowController.window {
            mainWindow.endSheet(sheetWindow)
        }
        progressSheetController = nil
        trackTask = nil
        mainWindowController.setBusy(
            false,
            canCreateImage: snapshot.map(canCreateImage(from:)) ?? false,
            canExtractTracks: snapshot.map(canExtractTracks(from:)) ?? false,
            canWrite: selectedDrive?.writeCapabilities.canWriteCD ?? false,
            canDuplicate: canDuplicateCurrentDisc
        )
        mainWindowController.setStatus(message)
        if pendingTermination {
            pendingTermination = false
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        if let error { present(error: error) }
    }

    private func showReadSettings() {
        if let controller = readSettingsWindowController {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = ReadSettingsWindowController(settings: readSettingsStore.settings)
        controller.onSave = { [weak self] settings in
            self?.readSettingsStore.save(settings)
            self?.logStore.add(.info, "読取り設定を保存しました")
            self?.restoreControls()
        }
        readSettingsWindowController = controller
        controller.showWindow(nil)
        controller.window?.center()
    }

    private func saveTOC() {
        guard let snapshot else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.title = "TOCを保存"
        panel.prompt = "保存"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.plainText, .commaSeparatedText, .html, UTType(filenameExtension: "cue") ?? .data]
        panel.nameFieldStringValue = "TOC.txt"

        let accessory = NSStackView()
        accessory.orientation = .horizontal
        accessory.spacing = 8
        accessory.edgeInsets = NSEdgeInsets(top: 5, left: 5, bottom: 5, right: 5)
        accessory.addArrangedSubview(NSTextField(labelWithString: "形式:"))
        let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPopup.addItems(withTitles: TOCExportFormat.allCases.map(\.displayName))
        accessory.addArrangedSubview(formatPopup)
        panel.accessoryView = accessory

        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }
        let format = TOCExportFormat.allCases[formatPopup.indexOfSelectedItem]
        let url = selectedURL.deletingPathExtension().appendingPathExtension(format.rawValue)
        do {
            let data = try TOCExporter.data(for: snapshot, format: format, outputFileName: url.lastPathComponent)
            try data.write(to: url, options: .atomic)
            logStore.add(.success, "TOCを保存: \(url.lastPathComponent) (\(format.displayName))")
        } catch {
            logStore.add(.error, error.localizedDescription)
            present(error: error)
        }
    }

    private func inspectAdvancedImage() {
        let panel = NSOpenPanel()
        panel.title = "CDM高度イメージのメタデータを選択"
        panel.prompt = "検証"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imageSet = try AdvancedImageSet.inspect(metadataURL: url)
            discMetadataWindowController.update(
                title: "高度イメージ検証", suggestedName: "AdvancedImageValidation.txt",
                output: imageSet.textDescription + "\n\n検証結果: OK\n"
            )
            discMetadataWindowController.showWindow(nil)
            discMetadataWindowController.window?.makeKeyAndOrderFront(nil)
            logStore.add(.success, "高度イメージセットを検証: \(url.lastPathComponent)")
        } catch {
            logStore.add(.error, error.localizedDescription)
            present(error: error)
        }
    }

    private func showDriveInformation() {
        guard let drive = selectedDrive else { NSSound.beep(); return }
        do {
            let inspection = try burnTransport.inspectDrive(drive)
            driveInfoWindowController.update(inspection: inspection, snapshot: snapshot, mmcCapabilities: mmcCapabilities)
            driveInfoWindowController.showWindow(nil)
            driveInfoWindowController.window?.makeKeyAndOrderFront(nil)
        } catch {
            present(error: error)
        }
    }

    private func saveRawTOC() {
        guard let snapshot else { NSSound.beep(); return }
        let choice = NSAlert()
        choice.messageText = "Raw TOCの保存形式"
        choice.informativeText = "バイナリはIOKitから取得したデータをそのまま保存します。Hex textは確認用です。"
        choice.addButton(withTitle: "バイナリ")
        choice.addButton(withTitle: "Hex text")
        choice.addButton(withTitle: "キャンセル")
        let response = choice.runModal()
        guard response != .alertThirdButtonReturn else { return }
        let isBinary = response == .alertFirstButtonReturn
        let panel = NSSavePanel()
        panel.title = "Raw TOCを保存"
        panel.prompt = "保存"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = isBinary ? "RawTOC.bin" : "RawTOC.txt"
        panel.allowedContentTypes = [isBinary ? .data : .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if isBinary {
                try snapshot.tocData.write(to: url, options: .atomic)
            } else {
                try RawTOCFormatter.hexDump(snapshot.tocData).write(to: url, atomically: true, encoding: .utf8)
            }
            logStore.add(.success, "Raw TOCを保存: \(url.lastPathComponent)")
        } catch {
            logStore.add(.error, error.localizedDescription)
            present(error: error)
        }
    }

    private func queryDiscMetadata(_ kind: DiscMetadataKind) {
        guard !isOperating, snapshot != nil, let drive = selectedDrive,
              let mainWindow = mainWindowController.window else { NSSound.beep(); return }
        let sheet = ProgressSheetController(title: kind.displayName, message: "ディスク情報を読取っています")
        progressSheetController = sheet
        sheet.showIndeterminate(message: "\(kind.displayName)を読取っています", detail: drive.displayName)
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.metadataTask?.cancel()
            Task { await self?.metadataService.cancel() }
        }
        guard let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "\(kind.displayName)の取得を開始: \(drive.displayName)")

        let loadedSnapshot = snapshot
        metadataTask = Task { [weak self, metadataService, mmcTransport] in
            do {
                var output = try await metadataService.query(kind, drive: drive)
                if let loadedSnapshot {
                    let format: UInt8? = kind == .atip ? 0x04 : (kind == .cdText ? 0x05 : nil)
                    if let format, let raw = try? mmcTransport.readTOC(format: format, snapshot: loadedSnapshot) {
                        output += "\n\nIOKit raw data (\(raw.count) bytes)\n"
                        output += RawTOCFormatter.hexDump(raw)
                    }
                }
                guard let self else { return }
                self.endProgressSheet()
                self.metadataTask = nil
                self.restoreControls()
                self.discMetadataWindowController.update(kind: kind, drive: drive, output: output)
                self.discMetadataWindowController.showWindow(nil)
                self.discMetadataWindowController.window?.makeKeyAndOrderFront(nil)
                self.mainWindowController.setStatus("\(kind.displayName)を取得しました")
                self.logStore.add(.success, "\(kind.displayName)を取得しました")
                self.finishPendingTerminationIfNeeded()
            } catch is CancellationError {
                guard let self else { return }
                self.endProgressSheet()
                self.metadataTask = nil
                self.restoreControls()
                self.mainWindowController.setStatus("\(kind.displayName)の取得を中止しました")
                self.logStore.add(.warning, "\(kind.displayName)の取得を中止しました")
                self.finishPendingTerminationIfNeeded()
            } catch {
                guard let self else { return }
                let wasTerminating = self.pendingTermination
                self.endProgressSheet()
                self.metadataTask = nil
                self.restoreControls()
                self.mainWindowController.setStatus("\(kind.displayName)の取得に失敗しました")
                self.logStore.add(.error, error.localizedDescription)
                self.finishPendingTerminationIfNeeded()
                if !wasTerminating { self.present(error: error) }
            }
        }
    }

    private func startNativeSubQAnalysis() {
        guard !isOperating, let snapshot, let drive = selectedDrive,
              let mainWindow = mainWindowController.window else { NSSound.beep(); return }
        let capabilities = mmcCapabilities ?? mmcTransport.probe(snapshot: snapshot)
        guard capabilities.canReadSubchannelQ || capabilities.canReadRawSubchannel else {
            queryDiscMetadata(.subchannel)
            return
        }
        let preferred: SubchannelReadMode = capabilities.canReadRawSubchannel ? .rawPW : .q
        let sheet = ProgressSheetController(title: "SubQ解析", message: "SubQを解析しています")
        progressSheetController = sheet
        sheet.onCancel = { [weak self] in
            self?.progressSheetController?.setCancelling()
            self?.subQTask?.cancel()
        }
        guard let sheetWindow = sheet.window else { return }
        mainWindow.beginSheet(sheetWindow)
        mainWindowController.setBusy(true, canCreateImage: false)
        logStore.add(.info, "native SubQ解析を開始: \(preferred.displayName)")

        subQTask = Task { [weak self, subQAnalyzer] in
            do {
                let result = try await subQAnalyzer.analyze(
                    snapshot: snapshot, preferredMode: preferred
                ) { [weak self] completed, total in
                    await self?.progressSheetController?.updateSubQ(completed: completed, total: total)
                }
                guard let self else { return }
                self.endProgressSheet()
                self.subQTask = nil
                self.restoreControls()
                self.discMetadataWindowController.updateSubQ(drive: drive, result: result)
                self.discMetadataWindowController.showWindow(nil)
                self.discMetadataWindowController.window?.makeKeyAndOrderFront(nil)
                self.mainWindowController.setStatus("SubQ解析が完了しました")
                self.logStore.add(.success, "SubQ解析完了: CRC error \(result.crcErrorCount), transition \(result.transitions.count)")
                self.finishPendingTerminationIfNeeded()
            } catch is CancellationError {
                guard let self else { return }
                self.endProgressSheet()
                self.subQTask = nil
                self.restoreControls()
                self.mainWindowController.setStatus("SubQ解析を中止しました")
                self.logStore.add(.warning, "SubQ解析を中止しました")
                self.finishPendingTerminationIfNeeded()
            } catch {
                guard let self else { return }
                let wasTerminating = self.pendingTermination
                self.endProgressSheet()
                self.subQTask = nil
                self.restoreControls()
                self.mainWindowController.setStatus("SubQ解析に失敗しました")
                self.logStore.add(.error, error.localizedDescription)
                self.finishPendingTerminationIfNeeded()
                if !wasTerminating { self.present(error: error) }
            }
        }
    }

    private enum TrayAction { case eject, open, close }

    private func performTrayAction(_ action: TrayAction) {
        guard !isOperating, let drive = selectedDrive else { NSSound.beep(); return }
        let succeeded: Bool
        let name: String
        switch action {
        case .eject:
            name = "メディアの排出"
            succeeded = burnTransport.eject(drive: drive)
        case .open:
            name = "トレイを開く"
            succeeded = burnTransport.openTray(drive: drive)
        case .close:
            name = "トレイを閉じる"
            succeeded = burnTransport.closeTray(drive: drive)
        }
        if succeeded {
            snapshot = nil
            tocWindowController.update(snapshot: nil)
            mainWindowController.setStatus("\(name)を実行しました")
            logStore.add(.info, "\(name): \(drive.displayName)")
            restoreControls()
        } else {
            let error = CDMError.deviceControlFailed("\(name)に失敗しました。メディア使用中またはスロットローディング方式の可能性があります")
            logStore.add(.warning, error.localizedDescription)
            present(error: error)
        }
    }

    func terminationReply() -> NSApplication.TerminateReply {
        guard isOperating else { return .terminateNow }
        if eraseTask != nil {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "CD-RWを消去中です"
            alert.informativeText = "DiscRecordingの消去処理は安全に中止できません。完了してから終了してください。"
            alert.runModal()
            return .terminateCancel
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "処理を中止して終了しますか？"
        alert.informativeText = burnTask != nil || duplicateTask != nil
            ? "CD書込みを安全に中止するよう要求します。ドライブの終了処理に時間がかかる場合があります。"
            : "作成途中の一時ファイルは削除されます。"
        alert.addButton(withTitle: "中止して終了")
        alert.addButton(withTitle: "処理を続ける")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        pendingTermination = true
        progressSheetController?.setCancelling()
        imageTask?.cancel()
        trackTask?.cancel()
        burnTask?.cancel()
        duplicateTask?.cancel()
        masteringTask?.cancel()
        metadataTask?.cancel()
        subQTask?.cancel()
        Task { await isoImageBuilder.cancel() }
        Task { await metadataService.cancel() }
        return .terminateLater
    }

    private func present(error: Error) {
        let alert = NSAlert(error: error)
        if let window = mainWindowController.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func canCreateImage(from snapshot: DiscSnapshot) -> Bool {
        guard !snapshot.tracks.isEmpty else { return false }
        let settings = readSettingsStore.settings
        if usesAdvancedImaging(snapshot: snapshot, settings: settings) {
            guard mmcCapabilities?.canReadMainChannel == true else { return false }
            switch settings.subchannelMode {
            case .none: return snapshot.sessionCount == 1
            case .q: return mmcCapabilities?.canReadSubchannelQ == true
            case .rawPW: return mmcCapabilities?.canReadRawSubchannel == true
            }
        }
        return snapshot.sessionCount == 1 && !snapshot.tracks.contains { $0.mode == .dataUnknown }
    }

    private func usesAdvancedImaging(snapshot: DiscSnapshot, settings: ReadSettings) -> Bool {
        snapshot.sessionCount > 1 || settings.subchannelMode != .none || settings.useC2Pointers
    }

    private func canExtractTracks(from snapshot: DiscSnapshot) -> Bool {
        snapshot.tracks.contains { $0.lengthFrames > 0 }
    }

    private var canDuplicateCurrentDisc: Bool {
        guard let snapshot else { return false }
        return canCreateImage(from: snapshot) && snapshot.drive.writeCapabilities.canWriteCD
    }

    private func positionInitialWindowsIfNeeded() {
        let defaults = UserDefaults.standard
        let hasMainFrame = defaults.string(forKey: "NSWindow Frame CDMMainWindow") != nil
        let hasTOCFrame = defaults.string(forKey: "NSWindow Frame CDMTOCWindow") != nil
        guard !hasMainFrame, !hasTOCFrame,
              let screen = NSScreen.main,
              let mainWindow = mainWindowController.window,
              let tocWindow = tocWindowController.window else { return }

        let gap: CGFloat = 12
        let visible = screen.visibleFrame
        let combinedHeight = mainWindow.frame.height + gap + tocWindow.frame.height
        let x = visible.midX - max(mainWindow.frame.width, tocWindow.frame.width) / 2
        let bottom = max(visible.minY, visible.midY - combinedHeight / 2)
        tocWindow.setFrameOrigin(NSPoint(x: x, y: bottom))
        mainWindow.setFrameOrigin(NSPoint(x: x, y: bottom + tocWindow.frame.height + gap))
    }

    // MARK: Menu actions

    @objc private func showAbout() {
        let creditsText = "CD Manipulator reference implementation\nCopyright 2003, Y.Kanechika.\nNon-commercial freeware."
        let credits = NSAttributedString(string: creditsText, attributes: [.font: NSFont.systemFont(ofSize: 11)])
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "CDM for Mac",
        .applicationVersion: "0.6.0",
            .credits: credits
        ])
    }

    @objc private func createImageFromMenu() { chooseImageDestination() }
    @objc private func writeImageFromMenu() { chooseBurnImage() }
    @objc private func duplicateFromMenu() { startDuplication() }
    @objc private func eraseFromMenu() { chooseEraseType() }
    @objc private func masteringFromMenu() { showMastering() }
    @objc private func inspectAdvancedImageFromMenu() { inspectAdvancedImage() }
    @objc private func showDriveInfoFromMenu() { showDriveInformation() }
    @objc private func saveRawTOCFromMenu() { saveRawTOC() }
    @objc private func ejectFromMenu() { performTrayAction(.eject) }
    @objc private func openTrayFromMenu() { performTrayAction(.open) }
    @objc private func closeTrayFromMenu() { performTrayAction(.close) }
    @objc private func analyzeSubQFromMenu() { startNativeSubQAnalysis() }
    @objc private func showATIPFromMenu() { queryDiscMetadata(.atip) }
    @objc private func showCDTextFromMenu() { queryDiscMetadata(.cdText) }
    @objc private func extractTracksFromMenu() { showTrackSelection() }
    @objc private func saveTOCFromMenu() { saveTOC() }
    @objc private func showReadSettingsFromMenu() { showReadSettings() }
    @objc private func refreshFromMenu() { refreshDrives() }
    @objc private func showMainWindow() { mainWindowController.showWindow(nil) }
    @objc private func showTOCWindow() { tocWindowController.showWindow(nil) }
    @objc private func showLogWindow() { logWindowController.showWindow(nil) }
    @objc private func saveLog() { logWindowController.saveLog() }
    @objc private func clearLog() { logWindowController.clearLog() }

    @objc private func showHelp() {
        let alert = NSAlert()
        alert.messageText = "CDM for Mac 0.6"
        alert.informativeText = "WAV/raw CDDAオーディオマスタリング、CD-TEXT生成・書込み、appendable CDへのmulti-session追記、高度イメージのraw P-W R-W subchannel書戻しに対応しました。P/Q subchannelはDiscRecordingとドライブが再生成します。"
        alert.runModal()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(createImageFromMenu):
            snapshot.map(canCreateImage(from:)) == true && !isOperating
        case #selector(writeImageFromMenu):
            selectedDrive?.writeCapabilities.canWriteCD == true && !isOperating
        case #selector(duplicateFromMenu):
            canDuplicateCurrentDisc && !isOperating
        case #selector(eraseFromMenu):
            selectedDrive?.writeCapabilities.canWriteCD == true && !isOperating
        case #selector(masteringFromMenu):
            !isOperating
        case #selector(inspectAdvancedImageFromMenu):
            !isOperating
        case #selector(showDriveInfoFromMenu), #selector(ejectFromMenu), #selector(openTrayFromMenu), #selector(closeTrayFromMenu):
            selectedDrive != nil && !isOperating
        case #selector(saveRawTOCFromMenu), #selector(analyzeSubQFromMenu), #selector(showATIPFromMenu), #selector(showCDTextFromMenu):
            snapshot != nil && !isOperating
        case #selector(extractTracksFromMenu):
            snapshot.map(canExtractTracks(from:)) == true && !isOperating
        case #selector(saveTOCFromMenu):
            snapshot != nil && !isOperating
        case #selector(refreshFromMenu):
            !isOperating
        case #selector(saveLog), #selector(clearLog):
            !logStore.entries.isEmpty
        default:
            true
        }
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "CDM for Mac")
        appItem.submenu = appMenu
        appMenu.addItem(item("CDM for Macについて", action: #selector(showAbout)))
        appMenu.addItem(.separator())
        appMenu.addItem(item("設定…", action: #selector(showReadSettingsFromMenu), key: ","))
        appMenu.addItem(.separator())
        let servicesItem = NSMenuItem(title: "サービス", action: nil, keyEquivalent: "")
        servicesItem.submenu = NSMenu(title: "サービス")
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesItem.submenu
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "CDM for Macを隠す", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "ほかを隠す", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "すべてを表示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "CDM for Macを終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "ファイル")
        fileItem.submenu = fileMenu
        fileMenu.addItem(item("イメージを作成…", action: #selector(createImageFromMenu), key: "i"))
        fileMenu.addItem(item("イメージをCDへ書込む…", action: #selector(writeImageFromMenu), key: "b"))
        fileMenu.addItem(item("CDをマスタリング…", action: #selector(masteringFromMenu), key: "n"))
        fileMenu.addItem(item("高度イメージセットを検証…", action: #selector(inspectAdvancedImageFromMenu)))
        let extractItem = item("トラックを読込…", action: #selector(extractTracksFromMenu), key: "t")
        extractItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(extractItem)
        let tocItem = item("TOCを保存…", action: #selector(saveTOCFromMenu), key: "s")
        tocItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(tocItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("ログを保存…", action: #selector(saveLog), key: "l"))
        fileMenu.addItem(item("ログを消去", action: #selector(clearLog)))

        let discItem = NSMenuItem()
        mainMenu.addItem(discItem)
        let discMenu = NSMenu(title: "ディスク")
        discItem.submenu = discMenu
        discMenu.addItem(item("CD再認識", action: #selector(refreshFromMenu), key: "r"))
        discMenu.addItem(item("ドライブ／メディア情報", action: #selector(showDriveInfoFromMenu)))
        discMenu.addItem(item("Raw TOCを保存…", action: #selector(saveRawTOCFromMenu)))
        discMenu.addItem(item("SubQ（MCN / ISRC）を解析…", action: #selector(analyzeSubQFromMenu)))
        discMenu.addItem(item("ATIP情報…", action: #selector(showATIPFromMenu)))
        discMenu.addItem(item("CD-TEXT情報…", action: #selector(showCDTextFromMenu)))
        discMenu.addItem(.separator())
        discMenu.addItem(item("メディアを排出", action: #selector(ejectFromMenu), key: "e"))
        discMenu.addItem(item("トレイを開く", action: #selector(openTrayFromMenu)))
        discMenu.addItem(item("トレイを閉じる", action: #selector(closeTrayFromMenu)))
        discMenu.addItem(.separator())
        discMenu.addItem(item("CDを複製…", action: #selector(duplicateFromMenu), key: "d"))
        discMenu.addItem(item("CD-RWを消去…", action: #selector(eraseFromMenu)))
        discMenu.addItem(.separator())
        discMenu.addItem(item("読取り設定…", action: #selector(showReadSettingsFromMenu)))

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "ウインドウ")
        windowItem.submenu = windowMenu
        windowMenu.addItem(NSMenuItem(title: "しまう", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "拡大／縮小", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowMenu.addItem(.separator())
        windowMenu.addItem(item("メイン", action: #selector(showMainWindow)))
        windowMenu.addItem(item("TOC", action: #selector(showTOCWindow)))
        windowMenu.addItem(item("ログ", action: #selector(showLogWindow)))
        NSApp.windowsMenu = windowMenu

        let helpItem = NSMenuItem()
        mainMenu.addItem(helpItem)
        let helpMenu = NSMenu(title: "ヘルプ")
        helpItem.submenu = helpMenu
        helpMenu.addItem(item("CDM for Macヘルプ", action: #selector(showHelp), key: "?"))
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let value = NSMenuItem(title: title, action: action, keyEquivalent: key)
        value.target = self
        return value
    }
}
