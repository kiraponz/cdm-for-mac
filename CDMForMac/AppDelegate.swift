@preconcurrency import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: ApplicationCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Unit tests are hosted inside the application bundle. Do not start a second
        // hardware scan beside a test that intentionally owns the optical drive.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        let coordinator = ApplicationCoordinator()
        self.coordinator = coordinator
        coordinator.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        coordinator?.terminationReply() ?? .terminateNow
    }
}
