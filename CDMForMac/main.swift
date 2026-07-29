@preconcurrency import AppKit

let application = NSApplication.shared
let applicationDelegate = AppDelegate()
application.setActivationPolicy(.regular)
if let iconURL = Bundle.main.url(forResource: "CDMForMac", withExtension: "icns"),
   let originalIcon = NSImage(contentsOf: iconURL) {
    // Programmatic AppKit applications do not always refresh the Dock tile from
    // CFBundleIconFile, especially while replacing local ad-hoc builds with the
    // same bundle identifier. Set the bundled original icon before the run loop.
    application.applicationIconImage = originalIcon
}
application.delegate = applicationDelegate
application.run()
