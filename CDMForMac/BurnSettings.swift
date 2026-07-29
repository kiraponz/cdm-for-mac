import Foundation

@MainActor
final class BurnSettingsStore {
    private enum Key {
        static let speed = "BurnRequestedSpeedKB"
        static let verify = "BurnVerify"
        static let testWrite = "BurnTestWrite"
        static let underrun = "BurnUnderrunProtection"
        static let eject = "BurnEjectWhenFinished"
        static let strategy = "BurnStrategy"
        static let appendSession = "BurnAppendSession"
        static let leaveAppendable = "BurnLeaveAppendable"
    }

    private let defaults: UserDefaults
    private(set) var settings: BurnSettings

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = BurnSettings(
            requestedSpeedKB: defaults.object(forKey: Key.speed) == nil ? nil : defaults.double(forKey: Key.speed),
            verify: defaults.object(forKey: Key.verify) == nil ? true : defaults.bool(forKey: Key.verify),
            testWrite: defaults.bool(forKey: Key.testWrite),
            underrunProtection: defaults.object(forKey: Key.underrun) == nil ? true : defaults.bool(forKey: Key.underrun),
            ejectWhenFinished: defaults.object(forKey: Key.eject) == nil ? true : defaults.bool(forKey: Key.eject),
            strategy: defaults.string(forKey: Key.strategy).flatMap(BurnStrategy.init(rawValue:)) ?? .automatic,
            appendSession: defaults.bool(forKey: Key.appendSession),
            leaveAppendable: defaults.bool(forKey: Key.leaveAppendable)
        )
    }

    func save(_ value: BurnSettings) {
        settings = value
        if let speed = value.requestedSpeedKB { defaults.set(speed, forKey: Key.speed) }
        else { defaults.removeObject(forKey: Key.speed) }
        defaults.set(value.verify, forKey: Key.verify)
        defaults.set(value.testWrite, forKey: Key.testWrite)
        defaults.set(value.underrunProtection, forKey: Key.underrun)
        defaults.set(value.ejectWhenFinished, forKey: Key.eject)
        defaults.set(value.strategy.rawValue, forKey: Key.strategy)
        defaults.set(value.appendSession, forKey: Key.appendSession)
        defaults.set(value.leaveAppendable, forKey: Key.leaveAppendable)
    }
}
