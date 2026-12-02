// Backpack: a menu bar switch that lets the Mac stay awake with the lid closed for a
// set time, then hands sleep back. Heat or a low battery ends the session early.
import AppKit
import IOKit.ps

let LOW_BATTERY_PERCENT = 10
let SERIOUS_HEAT_GRACE: TimeInterval = 3 * 60
let TICK: TimeInterval = 5
let JOIN_TIMEOUT: TimeInterval = 30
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

// The hotspot is recognised by its router's hardware address: macOS hides network names
// from apps without Location permission, and hotspot address ranges vary by phone.
func router() -> String? {
	let route = run("/sbin/route", ["-n", "get", "default"])
	guard route.contains("interface: en0"),
		let gateway = route.firstMatch(of: #/gateway: (\S+)/#)?.1,
		let mac = run("/usr/sbin/arp", ["-n", String(gateway)]).firstMatch(of: #/ at ([0-9a-f:]+) /#)?.1 else { return nil }
	return String(mac)
}

var hotspotRouter: String? {
	get { UserDefaults.standard.string(forKey: "hotspotRouter") }
	set { UserDefaults.standard.set(newValue, forKey: "hotspotRouter") }
}

func onHotspot() -> Bool {
	hotspotRouter != nil && router() == hotspotRouter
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
	var lidWasClosed = false
	// The start row is a view, so clicking its buttons keeps the menu open and the row can
	// swap to a spinner and then a check mark in place. A plain menu item closes on click.
	let startButtons = NSStackView()
	let progress = NSStackView()
	let spinner = NSProgressIndicator()
	let progressLabel = NSTextField(labelWithString: "")

	func applicationDidFinishLaunching(_ notification: Notification) {
		// A crash mid-session leaves sleep disabled, so every launch starts from normal sleep.
		if sleepDisabled() { _ = setSleepDisabled(false) }
		startWatchdog()
		NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
		NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
		buildStartRow()
		refresh()
	}

	// launchd's crash relaunch waits on the crash reporter for a minute or more, so a
	// separate process turns sleep back on within seconds of this one dying for any reason.
	func startWatchdog() {
		let watchdog = Process()
		watchdog.executableURL = URL(fileURLWithPath: "/bin/sh")
		watchdog.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 2; done; /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0"]
		try? watchdog.run()
	}

	func applicationWillTerminate(_ notification: Notification) {
		if endsAt != nil { _ = setSleepDisabled(false) }
	}

	func buildStartRow() {
		startButtons.addArrangedSubview(NSTextField(labelWithString: "Stay awake lid-closed"))
		startButtons.addArrangedSubview(NSView())
		for hours in [1, 2] {
			let button = NSButton(title: "\(hours)h", target: self, action: #selector(start(_:)))
			button.tag = hours
			startButtons.addArrangedSubview(button)
		}
		spinner.style = .spinning
		spinner.controlSize = .small
		progress.addArrangedSubview(spinner)
		progress.addArrangedSubview(progressLabel)
		progress.isHidden = true
	}

	func startRow() -> NSMenuItem {
		let row = NSView(frame: NSRect(x: 0, y: 0, width: 270, height: 32))
		for stack in [startButtons, progress] {
			stack.removeFromSuperview()
			stack.translatesAutoresizingMaskIntoConstraints = false
			row.addSubview(stack)
			NSLayoutConstraint.activate([
				stack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
				stack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
				stack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
			])
		}
		let entry = NSMenuItem()
		entry.view = row
		return entry
	}

	func showProgress(_ text: String, spinning: Bool) {
		startButtons.isHidden = true
		progress.isHidden = false
		progressLabel.stringValue = text
		spinner.isHidden = !spinning
		if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
	}

	func resetStartRow() {
		startButtons.isHidden = false
		progress.isHidden = true
		spinner.stopAnimation(nil)
	}

	@objc func start(_ sender: NSButton) {
		let hours = sender.tag
		if onHotspot() { return begin(hours: hours) }
		showProgress("Joining \(hotspot)…", spinning: true)
		joinHotspot { error in
			if let error { return self.fail { self.warnJoinFailed(error) } }
			self.begin(hours: hours)
		}
	}

	func begin(hours: Int) {
		guard setSleepDisabled(true) else {
			return fail { self.warn("Couldn't turn off sleep", "The sudoers rule for pmset is missing. See the README's setup step.") }
		}
		let ends = Date().addingTimeInterval(TimeInterval(hours) * 3600)
		showProgress("✓ Awake until \(ends.formatted(date: .omitted, time: .shortened))", spinning: false)
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
			self.item.menu?.cancelTracking()
			self.endsAt = ends
			self.status = "On \(hotspot)"
			self.timer?.invalidate()
			self.timer = Timer.scheduledTimer(withTimeInterval: TICK, repeats: true) { [weak self] _ in self?.check() }
			self.resetStartRow()
			self.check()
		}
	}

	func fail(_ explain: @escaping () -> Void) {
		item.menu?.cancelTracking()
		resetStartRow()
		refresh()
		// Let the menu finish closing before a modal alert takes over the run loop.
		DispatchQueue.main.async(execute: explain)
	}

	@objc func stopNow() { stop(.manual) }

	@objc func reenableSleep() {
		_ = setSleepDisabled(false)
		refresh()
	}

	// Calls back on the main thread with nil on success. networksetup can take ~30 seconds
	// and report -3900 tmpErr even when the join goes through, and macOS may fall back to
	// the previous network mid-join, so success is a new router appearing, which is then
	// remembered as the hotspot's.
	func joinHotspot(_ done: @escaping (_ error: String?) -> Void) {
		let previous = router()
		let join = Process()
		join.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
		join.arguments = ["-setairportnetwork", "en0", hotspot]
		join.standardOutput = FileHandle.nullDevice
		join.standardError = FileHandle.nullDevice
		try? join.run()
		DispatchQueue.global().async {
			let deadline = Date().addingTimeInterval(JOIN_TIMEOUT)
			var joined: String?
			while Date() < deadline, joined == nil {
				Thread.sleep(forTimeInterval: 0.5)
				if let current = router(), current != previous { joined = current }
			}
			if let joined { hotspotRouter = joined }
			if join.isRunning { join.terminate() }
			DispatchQueue.main.async { done(joined != nil ? nil : "No hotspot connection after \(Int(JOIN_TIMEOUT)) seconds.") }
		}
	}

	func warnJoinFailed(_ error: String) {
		warn("Couldn't join \(hotspot)", "Turn on Personal Hotspot on your phone and keep its settings screen open, then try again.\n\n\(error)", symbol: "wifi.exclamationmark")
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
		alert.icon = NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)
		NSApp.activate(ignoringOtherApps: true)
		guard alert.runModal() == .alertFirstButtonReturn else { return }
		let name = field.stringValue.trimmingCharacters(in: .whitespaces)
		guard !name.isEmpty else { return }
		if name != hotspot { hotspotRouter = nil }
		hotspot = name
		refresh()
	}

	// An unbundled app has no icon of its own, so alerts would show a generic one.
	func warn(_ title: String, _ text: String, symbol: String = "backpack") {
		let alert = NSAlert()
		alert.icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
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
			guard run("/usr/sbin/ipconfig", ["getifaddr", "en0"]).isEmpty else { return }
			self.joinHotspot { error in
				if let error { self.warnJoinFailed(error) }
			}
		}
	}

	@objc func thermalChanged() {
		DispatchQueue.main.async { self.check() }
	}

	func check() {
		guard let endsAt else { return refresh() }
		// A shut lid turns the panel off but leaves the display awake, so WindowServer and
		// every app keep drawing frames nobody sees. Sleeping the display stops that.
		let closed = lidClosed()
		if closed, !lidWasClosed { run("/usr/bin/pmset", ["displaysleepnow"]) }
		lidWasClosed = closed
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
		lidWasClosed = false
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
			menu.addItem(withTitle: "Stop and re-enable sleep", action: #selector(stopNow), keyEquivalent: "").target = self
		} else {
			item.button?.title = ""
			menu.addItem(startRow())
			if sleepDisabled() {
				menu.addItem(withTitle: "Re-enable sleep (it's off outside a session)", action: #selector(reenableSleep), keyEquivalent: "").target = self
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
