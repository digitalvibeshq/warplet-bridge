import AppKit

let app = NSApplication.shared
// Start as accessory; AppDelegate applies the user's presentation mode (Dock, Menu Bar, or Both) on launch.
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate

app.run()
