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

let LOG_PATH = NSHomeDirectory() + "/Library/Logs/backpack.log"

// ponytail: never rotated, a session adds about a line a minute.
func log(_ event: String) {
	let format = DateFormatter()
	format.locale = Locale(identifier: "en_US_POSIX")
	format.dateFormat = "yyyy-MM-dd HH:mm:ss"
	let file = open(LOG_PATH, O_WRONLY | O_APPEND | O_CREAT, 0o644)
	guard file >= 0 else { return }
	_ = "\(format.string(from: Date())) \(event)\n".withCString { write(file, $0, strlen($0)) }
	close(file)
}

func thermalName() -> String {
	switch ProcessInfo.processInfo.thermalState {
	case .nominal: "nominal"
	case .fair: "fair"
	case .serious: "serious"
	case .critical: "critical"
	@unknown default: "unknown"
	}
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

// A closed lid with a monitor attached is a docked Mac in use, not one in a bag.
func externalDisplay() -> Bool {
	var ids = [CGDirectDisplayID](repeating: 0, count: 16)
	var count: UInt32 = 0
	guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return false }
	return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
}

func lidText() -> String { lidClosed() ? externalDisplay() ? "closed, external display" : "closed" : "open" }

func batteryStatus() -> (percent: Int?, onBattery: Bool, charging: Bool) {
	let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
	let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
	for source in sources {
		guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
			description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
		return (description[kIOPSCurrentCapacityKey] as? Int, description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue, description[kIOPSIsChargingKey] as? Bool == true)
	}
	return (nil, false, false)
}

func batteryText() -> String {
	let battery = batteryStatus()
	let power = battery.onBattery ? "on battery" : battery.charging ? "charging" : "plugged in, not charging"
	return "battery \(battery.percent.map { "\($0)%" } ?? "unknown"), \(power)"
}

final class Backpack: NSObject, NSApplicationDelegate {
	// Serial, so a session started while still leaving the hotspot joins it after that finishes.
	let wifiQueue = DispatchQueue(label: "wifi", qos: .userInitiated)
	let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
	var endsAt: Date?
	var seriousSince: Date?
	var batteryLoggedAt = Date.distantPast
	var loggedLid = ""
	var status: String?
	var timer: Timer?
	// The start row is a view, so clicking its buttons keeps the menu open and the row can
	// swap to a spinner and then a check mark in place. A plain menu item closes on click.
	let startButtons = NSStackView()
	let progress = NSStackView()
	let spinner = NSProgressIndicator()
	let progressLabel = NSTextField(labelWithString: "")

	func applicationDidFinishLaunching(_ notification: Notification) {
		// A crash mid-session leaves sleep disabled, so every launch starts from normal sleep.
		if sleepDisabled() {
			_ = setSleepDisabled(false)
			log("sleep was still off at launch, turned back on")
		}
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
		watchdog.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 2; done; /usr/bin/pmset -g | grep -q 'SleepDisabled.*1'; off=$?; /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0; [ $off = 0 ] && echo \"$(date '+%F %T') session end: crash recovered by the watchdog\" >> \"$0\"", LOG_PATH]
		try? watchdog.run()
	}

	func applicationWillTerminate(_ notification: Notification) {
		guard endsAt != nil else { return }
		_ = setSleepDisabled(false)
		log("session end: Backpack quit")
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
			self.batteryLoggedAt = .distantPast
			self.loggedLid = lidText()
			log("session start: \(hours)h, lid \(self.loggedLid), thermal \(thermalName())")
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

	@objc func stopNow() {
		stop(.manual)
		leaveHotspot()
	}

	@objc func reenableSleep() {
		_ = setSleepDisabled(false)
		refresh()
	}

	// Calls back on the main thread with nil on success, at once when already on the hotspot.
	func joinHotspot(_ done: @escaping (_ error: String?) -> Void) {
		let name = hotspot
		wifiQueue.async {
			var failure: String?
			do { try joinSaved(name) } catch { failure = error.localizedDescription }
			DispatchQueue.main.async { done(failure) }
		}
	}

	func warnJoinFailed(_ error: String) {
		warn("Couldn't join \(hotspot)", "Turn on Personal Hotspot on your phone and keep its settings screen open, then try again.\n\n\(error)", symbol: "wifi.exclamationmark")
	}

	@objc func chooseHotspot() {
		let alert = NSAlert()
		alert.messageText = "Hotspot network name"
		alert.informativeText = "Backpack joins this network when a session starts. It has to be a network this Mac has joined before."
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

	// Fires on lid open whether or not the Mac actually slept. Cycling Wi-Fi power would let
	// macOS pick a network, but drops the connection even with nowhere else to go.
	@objc func screensWoke() { leaveHotspot() }

	// Joins another saved network if one is in range, else stays on the hotspot.
	func leaveHotspot() {
		let name = hotspot
		wifiQueue.async {
			guard currentNetwork() == name else { return }
			do { _ = try leave(name) } catch {
				guard currentNetwork() == nil else { return }
				self.joinHotspot { error in
					if let error { self.warnJoinFailed(error) }
				}
			}
		}
	}

	@objc func thermalChanged() {
		DispatchQueue.main.async {
			log("thermal \(thermalName())")
			self.check()
		}
	}

	func check() {
		guard let endsAt else { return refresh() }
		logReadings()
		let thermal = ProcessInfo.processInfo.thermalState
		seriousSince = thermal == .serious ? (seriousSince ?? Date()) : nil
		let battery = batteryStatus()
		if let reason = stopReason(now: Date(), endsAt: endsAt, thermal: thermal, seriousSince: seriousSince, battery: battery.percent, onBattery: battery.onBattery) {
			return stop(reason)
		}
		refresh()
	}

	// ponytail: the lid is polled every TICK, so its times are up to 30s late and a quick
	// open and close can be missed. IOPMrootDomain's clamshell message would be exact.
	func logReadings() {
		let lid = lidText()
		if lid != loggedLid {
			loggedLid = lid
			log("lid \(lid)")
		}
		// 5s of slack, since a timer tick can land just short of a minute.
		if Date().timeIntervalSince(batteryLoggedAt) >= 55 {
			batteryLoggedAt = Date()
			log(batteryText())
		}
	}

	func stop(_ reason: StopReason) {
		timer?.invalidate()
		timer = nil
		endsAt = nil
		seriousSince = nil
		_ = setSleepDisabled(false)
		logReadings()
		log("session end: \(reason == .manual ? "stopped by hand" : reason.rawValue)")
		status = "Last session: \(reason.rawValue) at \(Date().formatted(date: .omitted, time: .shortened))"
		// Re-enabling sleep doesn't act on a lid that was closed earlier, so sleep explicitly.
		if lidClosed() && !externalDisplay() { run("/usr/bin/pmset", ["sleepnow"]) }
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
		let hotspotItem = menu.addItem(withTitle: "Hotspot: \(hotspot)…", action: #selector(chooseHotspot), keyEquivalent: "")
		hotspotItem.target = self
		hotspotItem.image = NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)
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
	precondition(joinable(saved: true, isOpen: false, isOWE: false))
	precondition(!joinable(saved: false, isOpen: false, isOWE: false))
	precondition(!joinable(saved: true, isOpen: true, isOWE: false))
	precondition(!joinable(saved: true, isOpen: false, isOWE: true))
	print("selftest ok")
	exit(0)
}

let app = NSApplication.shared
let delegate = Backpack()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
