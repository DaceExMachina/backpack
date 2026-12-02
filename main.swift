// Backpack: a menu bar switch that lets the Mac stay awake with the lid closed for a
// set time, then hands sleep back. Heat or a low battery ends the session early.
import AppKit
import CoreLocation
import CoreWLAN
import IOKit.ps
import Security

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

// nil without Location permission, which macOS requires for reading network names.
func currentNetwork() -> String? { CWWiFiClient.shared().interface()?.ssid() }

func onHotspot() -> Bool { currentNetwork() == hotspot }

// The hotspot's password in the login keychain. macOS's own copy is in the System keychain,
// which asks for an admin password on every read.
func passwordQuery(_ name: String) -> [CFString: Any] {
	[kSecClass: kSecClassGenericPassword, kSecAttrService: "Backpack hotspot", kSecAttrAccount: name]
}

func savedPassword(_ name: String) -> String? {
	var result: CFTypeRef?
	let query = passwordQuery(name).merging([kSecReturnData: true]) { $1 }
	guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
	return String(decoding: data, as: UTF8.self)
}

func savePassword(_ password: String, for name: String) -> OSStatus {
	SecItemDelete(passwordQuery(name) as CFDictionary)
	return SecItemAdd(passwordQuery(name).merging([kSecValueData: Data(password.utf8)]) { $1 } as CFDictionary, nil)
}

// networksetup would be the obvious way to join, but it joins a saved network without its
// password, which WPA3 rejects (-3900), and first runs a throttled scan of 15 to 28 seconds.
func join(_ name: String, password: String) throws {
	guard let wifi = CWWiFiClient.shared().interface() else { throw CocoaError(.featureUnsupported) }
	if let network = wifi.cachedScanResults()?.first(where: { $0.ssid == name }),
		(try? wifi.associate(to: network, password: password)) != nil { return }
	guard let network = try wifi.scanForNetworks(withName: name).first else {
		throw NSError(domain: "Backpack", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't find \(name) nearby."])
	}
	try wifi.associate(to: network, password: password)
}

// Blocks while scanning.
func knownNetworkNearby() -> Bool {
	guard let wifi = CWWiFiClient.shared().interface(), let profiles = wifi.configuration()?.networkProfiles.array as? [CWNetworkProfile] else { return false }
	let known = Set(profiles.compactMap(\.ssid)).subtracting([hotspot])
	return (try? wifi.scanForNetworks(withName: nil))?.contains { known.contains($0.ssid ?? "") } ?? false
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
	let location = CLLocationManager()
	let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
	var endsAt: Date?
	var seriousSince: Date?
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
		if sleepDisabled() { _ = setSleepDisabled(false) }
		startWatchdog()
		location.requestWhenInUseAuthorization()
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
		guard location.authorizationStatus == .authorizedAlways else {
			return fail { self.warn("Backpack needs Location access", "macOS only lets apps see Wi-Fi names with it. Turn Backpack on in System Settings → Privacy & Security → Location Services.", symbol: "wifi.exclamationmark") }
		}
		if onHotspot() { return begin(hours: hours) }
		guard savedPassword(hotspot) != nil else { return fail { self.chooseHotspot() } }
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

	// Calls back on the main thread with nil on success.
	func joinHotspot(_ done: @escaping (_ error: String?) -> Void) {
		let name = hotspot
		DispatchQueue.global(qos: .userInitiated).async {
			var failure: String?
			do { try join(name, password: savedPassword(name) ?? "") } catch { failure = error.localizedDescription }
			DispatchQueue.main.async { done(failure) }
		}
	}

	func warnJoinFailed(_ error: String) {
		warn("Couldn't join \(hotspot)", "Turn on Personal Hotspot on your phone and keep its settings screen open, then try again. If the password changed, update it under Hotspot in the menu.\n\n\(error)", symbol: "wifi.exclamationmark")
	}

	@objc func chooseHotspot() {
		let alert = NSAlert()
		alert.messageText = "Hotspot"
		alert.informativeText = "Backpack joins this network when a session starts. The password is kept in your login keychain; leave it blank to keep the saved one."
		let field = NSTextField(string: hotspot)
		let passwordField = NSSecureTextField(string: "")
		field.placeholderString = "Network name"
		passwordField.placeholderString = "Password"
		field.frame = NSRect(x: 0, y: 32, width: 240, height: 24)
		passwordField.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
		let fields = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 56))
		fields.addSubview(field)
		fields.addSubview(passwordField)
		alert.accessoryView = fields
		alert.addButton(withTitle: "Save")
		alert.addButton(withTitle: "Cancel")
		alert.window.initialFirstResponder = passwordField
		alert.icon = NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)
		NSApp.activate(ignoringOtherApps: true)
		guard alert.runModal() == .alertFirstButtonReturn else { return }
		let name = field.stringValue.trimmingCharacters(in: .whitespaces)
		guard !name.isEmpty else { return }
		hotspot = name
		if !passwordField.stringValue.isEmpty {
			let saved = savePassword(passwordField.stringValue, for: name)
			if saved != errSecSuccess { warn("Couldn't save the password", "Keychain error \(saved).") }
		}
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

	// Fires on lid open whether or not the Mac actually slept. Leaves the hotspot only when
	// another known network is in range, then lets macOS join it with its own saved password.
	// Cycling Wi-Fi power would drop the connection even with nowhere else to go.
	@objc func screensWoke() {
		guard onHotspot() else { return }
		DispatchQueue.global(qos: .userInitiated).async {
			guard knownNetworkNearby(), onHotspot() else { return }
			CWWiFiClient.shared().interface()?.disassociate()
			DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
				guard run("/usr/sbin/ipconfig", ["getifaddr", "en0"]).isEmpty else { return }
				self.joinHotspot { error in
					if let error { self.warnJoinFailed(error) }
				}
			}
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
