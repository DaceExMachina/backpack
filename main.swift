// Backpack: a menu bar switch that lets the Mac stay awake with the lid closed for a
// set time, then hands sleep back. Heat or a low battery ends the session early.
import AppKit
import IOKit.ps

let LOW_BATTERY_PERCENT = 10
let SERIOUS_HEAT_GRACE: TimeInterval = 3 * 60
let TICK: TimeInterval = 30
UserDefaults.standard.register(defaults: ["hotspot": "Flarp"])
var hotspot: String {
	get { UserDefaults.standard.string(forKey: "hotspot")! }
	set { UserDefaults.standard.set(newValue, forKey: "hotspot") }
}

enum StopReason: String {
	case timeUp = "time's up"
	case heat = "too hot"
	case battery = "battery low"
	case manual = "stopped"
}

// Pure decision, so --selftest can check it without a Mac in a backpack.
func stopReason(now: Date, endsAt: Date, thermal: ProcessInfo.ThermalState, seriousSince: Date?, battery: Int?, onBattery: Bool) -> StopReason? {
	if thermal == .critical { return .heat }
	if thermal == .serious, let since = seriousSince, now.timeIntervalSince(since) >= SERIOUS_HEAT_GRACE { return .heat }
	if onBattery, let battery, battery <= LOW_BATTERY_PERCENT { return .battery }
	if now >= endsAt { return .timeUp }
	return nil
}

@discardableResult
func run(_ path: String, _ args: [String]) -> String {
	let process = Process()
	let pipe = Pipe()
	process.executableURL = URL(fileURLWithPath: path)
	process.arguments = args
	process.standardOutput = pipe
	process.standardError = pipe
	try? process.run()
	process.waitUntilExit()
	return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

// pmset disablesleep is the only switch that survives a lid close without an external
// display: power assertions (caffeinate, IOPMAssertion) are overridden by clamshell sleep.
func setSleepDisabled(_ disabled: Bool) -> Bool {
	run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"])
	return sleepDisabled() == disabled
}

func sleepDisabled() -> Bool {
	run("/usr/bin/pmset", ["-g"]).range(of: #"SleepDisabled\s+1"#, options: .regularExpression) != nil
}

func lidClosed() -> Bool {
	run("/usr/sbin/ioreg", ["-r", "-k", "AppleClamshellState", "-d", "1"]).contains("\"AppleClamshellState\" = Yes")
}

// iPhone Personal Hotspot always hands out addresses in 172.20.10.0/28.
func onHotspot() -> Bool {
	run("/usr/sbin/ipconfig", ["getifaddr", "en0"]).hasPrefix("172.20.10.")
}

func batteryStatus() -> (percent: Int?, onBattery: Bool) {
	let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
	let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
	for source in sources {
		guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
			description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
		return (description[kIOPSCurrentCapacityKey] as? Int, description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue)
	}
	return (nil, false)
}

final class Backpack: NSObject, NSApplicationDelegate {
	let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
	var endsAt: Date?
	var seriousSince: Date?
	var status: String?
	var timer: Timer?

	func applicationDidFinishLaunching(_ notification: Notification) {
		// A crash mid-session leaves sleep disabled, so every launch starts from normal sleep.
		if sleepDisabled() { _ = setSleepDisabled(false) }
		NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
		NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
		refresh()
	}

	func applicationWillTerminate(_ notification: Notification) {
		if endsAt != nil { _ = setSleepDisabled(false) }
	}

	@objc func start(_ sender: NSMenuItem) {
		guard onHotspot() || joinHotspot() else { return }
		guard setSleepDisabled(true) else {
			return warn("Couldn't turn off sleep", "The sudoers rule for pmset is missing. See the README's setup step.")
		}
		endsAt = Date().addingTimeInterval(TimeInterval(sender.tag) * 3600)
		status = "On \(hotspot)"
		timer?.invalidate()
		timer = Timer.scheduledTimer(withTimeInterval: TICK, repeats: true) { [weak self] _ in self?.check() }
		check()
	}

	@objc func stopNow() { stop(.manual) }

	// networksetup prints nothing on success and the reason on failure, still exiting 0.
	@discardableResult
	func joinHotspot() -> Bool {
		let error = run("/usr/sbin/networksetup", ["-setairportnetwork", "en0", hotspot]).trimmingCharacters(in: .whitespacesAndNewlines)
		if !error.isEmpty {
			warn("Couldn't find \(hotspot)", "Turn on Personal Hotspot on your phone and keep its settings screen open, then try again.\n\n\(error)")
		}
		return error.isEmpty
	}

	@objc func chooseHotspot() {
		let alert = NSAlert()
		alert.messageText = "Hotspot network name"
		alert.informativeText = "Backpack joins this network when a session starts."
		let field = NSTextField(string: hotspot)
		field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
		alert.accessoryView = field
		alert.addButton(withTitle: "Save")
		alert.addButton(withTitle: "Cancel")
		alert.window.initialFirstResponder = field
		NSApp.activate(ignoringOtherApps: true)
		guard alert.runModal() == .alertFirstButtonReturn else { return }
		let name = field.stringValue.trimmingCharacters(in: .whitespaces)
		guard !name.isEmpty else { return }
		hotspot = name
		refresh()
	}

	func warn(_ title: String, _ text: String) {
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = text
		NSApp.activate(ignoringOtherApps: true)
		alert.runModal()
	}

	// Fires on lid open whether or not the Mac actually slept. A scan for nearby known
	// networks needs Location permission (macOS hides SSIDs without it), so instead cycle
	// Wi-Fi and let auto-join pick: it takes a known network over the hotspot when one is near.
	@objc func screensWoke() {
		guard onHotspot() else { return }
		run("/usr/sbin/networksetup", ["-setairportpower", "en0", "off"])
		run("/usr/sbin/networksetup", ["-setairportpower", "en0", "on"])
		DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
			if run("/usr/sbin/ipconfig", ["getifaddr", "en0"]).isEmpty { self.joinHotspot() }
		}
	}

	@objc func thermalChanged() {
		DispatchQueue.main.async { self.check() }
	}

	func check() {
		guard let endsAt else { return refresh() }
		let thermal = ProcessInfo.processInfo.thermalState
		seriousSince = thermal == .serious ? (seriousSince ?? Date()) : nil
		let battery = batteryStatus()
		if let reason = stopReason(now: Date(), endsAt: endsAt, thermal: thermal, seriousSince: seriousSince, battery: battery.percent, onBattery: battery.onBattery) {
			return stop(reason)
		}
		refresh()
	}

	func stop(_ reason: StopReason) {
		timer?.invalidate()
		timer = nil
		endsAt = nil
		seriousSince = nil
		_ = setSleepDisabled(false)
		status = "Last session: \(reason.rawValue) at \(Date().formatted(date: .omitted, time: .shortened))"
		// Re-enabling sleep doesn't act on a lid that was closed earlier, so sleep explicitly.
		if lidClosed() { run("/usr/bin/pmset", ["sleepnow"]) }
		refresh()
	}

	func refresh() {
		let menu = NSMenu()
		// Symbol images are templates, so the menu bar tints them to match light or dark mode.
		item.button?.image = NSImage(systemSymbolName: endsAt == nil ? "backpack" : "backpack.fill", accessibilityDescription: "Backpack")
		item.button?.imagePosition = .imageLeading
		if let endsAt {
			let minutes = max(0, Int(endsAt.timeIntervalSinceNow / 60))
			item.button?.title = " \(minutes / 60):\(String(format: "%02d", minutes % 60))"
			menu.addItem(withTitle: "Lid-closed awake until \(endsAt.formatted(date: .omitted, time: .shortened))", action: nil, keyEquivalent: "")
			menu.addItem(withTitle: "Stop now", action: #selector(stopNow), keyEquivalent: "").target = self
		} else {
			item.button?.title = ""
			for hours in [1, 2] {
				let entry = menu.addItem(withTitle: "Stay awake lid-closed for \(hours)h", action: #selector(start(_:)), keyEquivalent: "")
				entry.tag = hours
				entry.target = self
			}
		}
		if let status {
			menu.addItem(.separator())
			menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
		}
		menu.addItem(.separator())
		menu.addItem(withTitle: "Hotspot: \(hotspot)…", action: #selector(chooseHotspot), keyEquivalent: "").target = self
		menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		item.menu = menu
	}
}

if CommandLine.arguments.contains("--selftest") {
	let now = Date()
	let later = now.addingTimeInterval(3600)
	precondition(stopReason(now: now, endsAt: later, thermal: .nominal, seriousSince: nil, battery: 50, onBattery: true) == nil)
	precondition(stopReason(now: later, endsAt: later, thermal: .nominal, seriousSince: nil, battery: 50, onBattery: true) == .timeUp)
	precondition(stopReason(now: now, endsAt: later, thermal: .critical, seriousSince: nil, battery: 50, onBattery: true) == .heat)
	precondition(stopReason(now: now, endsAt: later, thermal: .serious, seriousSince: now.addingTimeInterval(-60), battery: 50, onBattery: true) == nil)
	precondition(stopReason(now: now, endsAt: later, thermal: .serious, seriousSince: now.addingTimeInterval(-SERIOUS_HEAT_GRACE), battery: 50, onBattery: true) == .heat)
	precondition(stopReason(now: now, endsAt: later, thermal: .nominal, seriousSince: nil, battery: 10, onBattery: true) == .battery)
	precondition(stopReason(now: now, endsAt: later, thermal: .nominal, seriousSince: nil, battery: 5, onBattery: false) == nil)
	print("selftest ok")
	exit(0)
}

let app = NSApplication.shared
let delegate = Backpack()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
