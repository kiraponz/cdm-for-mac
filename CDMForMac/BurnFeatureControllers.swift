@preconcurrency import AppKit

@MainActor
final class BurnSettingsAccessoryView: NSView {
    private let speedPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let strategyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let verifyCheck = NSButton(checkboxWithTitle: "書込み後に検証", target: nil, action: nil)
    private let testCheck = NSButton(checkboxWithTitle: "テスト書込み（レーザーOFF）", target: nil, action: nil)
    private let underrunCheck = NSButton(checkboxWithTitle: "バッファアンダーラン防止", target: nil, action: nil)
    private let ejectCheck = NSButton(checkboxWithTitle: "完了後に取り出す", target: nil, action: nil)
    private let appendCheck = NSButton(checkboxWithTitle: "既存ディスクへ新しいsessionを追記", target: nil, action: nil)
    private let leaveAppendableCheck = NSButton(checkboxWithTitle: "書込み後も追記可能にする", target: nil, action: nil)
    private let speeds: [Double?]
    private let strategies: [BurnStrategy]

    init(media: BurnMediaSnapshot, capabilities: DriveWriteCapabilities, settings: BurnSettings) {
        let availableSpeeds = Array(Set(media.burnSpeedsKB.filter { $0 > 0 })).sorted()
        speeds = [nil] + availableSpeeds.map(Optional.some)
        var supported: [BurnStrategy] = [.automatic]
        if capabilities.canWriteSAO { supported.append(.sao) }
        if capabilities.canWriteTAO { supported.append(.tao) }
        strategies = supported
        super.init(frame: NSRect(x: 0, y: 0, width: 430, height: 238))

        speedPopup.addItems(withTitles: speeds.map { value in
            guard let value else { return "最高速度（自動）" }
            return String(format: "%.1fx  (%.0f KB/s)", value / 176.4, value)
        })
        if let requested = settings.requestedSpeedKB,
           let index = speeds.firstIndex(where: { value in value.map { abs($0 - requested) < 0.5 } ?? false }) {
            speedPopup.selectItem(at: index)
        }
        strategyPopup.addItems(withTitles: strategies.map(\.displayName))
        strategyPopup.selectItem(at: strategies.firstIndex(of: settings.strategy) ?? 0)
        verifyCheck.state = settings.verify ? .on : .off
        testCheck.state = settings.testWrite ? .on : .off
        testCheck.isEnabled = capabilities.canTestWriteCD
        testCheck.target = self
        testCheck.action = #selector(testWriteChanged)
        underrunCheck.state = settings.underrunProtection ? .on : .off
        ejectCheck.state = settings.ejectWhenFinished ? .on : .off
        appendCheck.state = !media.isBlank && media.isAppendable ? .on : .off
        appendCheck.isEnabled = !media.isBlank && media.isAppendable
        appendCheck.target = self
        appendCheck.action = #selector(appendChanged)
        leaveAppendableCheck.state = settings.leaveAppendable ? .on : .off
        testWriteChanged()
        appendChanged()

        let grid = NSGridView(numberOfColumns: 2, rows: 2)
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.xPlacement = .fill
        grid.cell(atColumnIndex: 0, rowIndex: 0).contentView = NSTextField(labelWithString: "書込み速度:")
        grid.cell(atColumnIndex: 1, rowIndex: 0).contentView = speedPopup
        grid.cell(atColumnIndex: 0, rowIndex: 1).contentView = NSTextField(labelWithString: "書込み方式:")
        grid.cell(atColumnIndex: 1, rowIndex: 1).contentView = strategyPopup

        let stack = NSStackView(views: [grid, appendCheck, leaveAppendableCheck, verifyCheck, testCheck, underrunCheck, ejectCheck])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    var settings: BurnSettings {
        BurnSettings(
            requestedSpeedKB: speeds[speedPopup.indexOfSelectedItem],
            verify: verifyCheck.state == .on && testCheck.state != .on,
            testWrite: testCheck.state == .on,
            underrunProtection: underrunCheck.state == .on,
            ejectWhenFinished: ejectCheck.state == .on,
            strategy: strategies[strategyPopup.indexOfSelectedItem],
            appendSession: appendCheck.state == .on,
            leaveAppendable: leaveAppendableCheck.state == .on
        )
    }

    @objc private func testWriteChanged() {
        let isTesting = testCheck.state == .on
        verifyCheck.isEnabled = !isTesting
        if isTesting { verifyCheck.state = .off }
    }

    @objc private func appendChanged() {
        if appendCheck.state == .on { leaveAppendableCheck.state = .on }
    }
}
