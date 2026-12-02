// Backpack: a menu bar switch that lets the Mac stay awake with the lid closed for a
// set time, then hands sleep back. Heat or a low battery ends the session early.
import AppKit

let app = NSApplication.shared
let delegate = Backpack()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
