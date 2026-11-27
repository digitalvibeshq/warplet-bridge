import AppKit

let app = NSApplication.shared
// Run exclusively as a menubar app with no Dock icon.
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate

app.run()
