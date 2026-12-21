// The menu bar item and the session it runs.
import AppKit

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
		startButtons.addArrangedSubview(NSTextField(labelWithString: "Backpack mode"))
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
		guard !hotspot.isEmpty else { return fail { self.chooseHotspot() } }
		showProgress("Joining \(hotspot)…", spinning: true)
		joinHotspot { error in
			if let error { return self.fail { self.warnJoinFailed(error) } }
			self.begin(until: Date().addingTimeInterval(TimeInterval(hours) * 3600))
		}
	}

	// No timer and no hotspot, for a Mac on a charger at home.
	@objc func startPluggedIn() {
		guard !batteryStatus().onBattery else { return warn("Plug in first", "This mode lasts until the Mac goes on battery, so it needs a charger connected.", symbol: "powerplug") }
		begin(until: UNTIL_UNPLUGGED)
	}

	func begin(until ends: Date) {
		guard setSleepDisabled(true) else {
			return fail { self.warn("Couldn't turn off sleep", "The sudoers rule for pmset is missing. See the README's setup step.") }
		}
		showProgress("✓ Awake until \(untilText(ends))", spinning: false)
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
			self.item.menu?.cancelTracking()
			self.endsAt = ends
			self.batteryLoggedAt = .distantPast
			self.loggedLid = lidState().rawValue
			log("session start: until \(ends == UNTIL_UNPLUGGED ? "unplugged" : ends.formatted(date: .omitted, time: .shortened)), lid \(self.loggedLid), thermal \(ProcessInfo.processInfo.thermalState.name)")
			self.status = ends == UNTIL_UNPLUGGED ? nil : "On \(hotspot)"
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
			do { try joinSaved(name, on: CoreWiFi()) } catch { failure = error.localizedDescription }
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

	// Joins another saved network if one is in range, else stays on the hotspot. Takes 10 to
	// 15 seconds, so the menu says what it's doing.
	func leaveHotspot() {
		let name = hotspot
		wifiQueue.async {
			guard let wifi = try? CoreWiFi(), wifi.current == name else { return }
			self.show("Leaving \(name)…")
			do {
				self.show(try leave(name, on: wifi) ? "Switched from \(name) to \(wifi.current ?? "another network")" : "Still on \(name): no other saved network nearby")
			} catch {
				guard wifi.current == nil else { return self.show("Couldn't leave \(name): \(error.localizedDescription)") }
				self.joinHotspot { error in
					if let error { self.warnJoinFailed(error) }
				}
			}
		}
	}

	func show(_ text: String) {
		DispatchQueue.main.async {
			self.status = text
			self.refresh()
		}
	}

	@objc func thermalChanged() {
		DispatchQueue.main.async {
			log("thermal \(ProcessInfo.processInfo.thermalState.name)")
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
		let lid = lidState().rawValue
		if lid != loggedLid {
			loggedLid = lid
			log("lid \(lid)")
		}
		// 5s of slack, since a timer tick can land just short of a minute.
		if Date().timeIntervalSince(batteryLoggedAt) >= 55 {
			batteryLoggedAt = Date()
			log(batteryText(batteryStatus()))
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
		if lidState() == .closed { run("/usr/bin/pmset", ["sleepnow"]) }
		refresh()
	}

	func untilText(_ ends: Date) -> String { ends == UNTIL_UNPLUGGED ? "unplugged" : ends.formatted(date: .omitted, time: .shortened) }

	func refresh() {
		let menu = NSMenu()
		// Symbol images are templates, so the menu bar tints them to match light or dark mode.
		item.button?.image = NSImage(systemSymbolName: endsAt == nil ? "backpack" : "backpack.fill", accessibilityDescription: "Backpack")
		if let endsAt {
			menu.addItem(withTitle: "Lid-closed awake until \(untilText(endsAt))", action: nil, keyEquivalent: "")
			menu.addItem(withTitle: "Stop and re-enable sleep", action: #selector(stopNow), keyEquivalent: "").target = self
		} else {
			menu.addItem(startRow())
			let plugged = menu.addItem(withTitle: "Stay awake while lid is closed", action: #selector(startPluggedIn), keyEquivalent: "")
			plugged.target = self
			plugged.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: nil)
			if sleepDisabled() {
				menu.addItem(withTitle: "Re-enable sleep (it's off outside a session)", action: #selector(reenableSleep), keyEquivalent: "").target = self
			}
		}
		if let status {
			menu.addItem(.separator())
			menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
		}
		menu.addItem(.separator())
		let hotspotItem = menu.addItem(withTitle: hotspot.isEmpty ? "Choose hotspot…" : "Hotspot: \(hotspot)…", action: #selector(chooseHotspot), keyEquivalent: "")
		hotspotItem.target = self
		hotspotItem.image = NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)
		menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		item.menu = menu
	}
}

