// Everything that reads or changes the Mac: sleep, lid, displays, battery, log, settings.
import AppKit
import IOKit.ps

var hotspot: String {
	get { UserDefaults.standard.string(forKey: "hotspot") ?? "Flarp" }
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

func externalDisplay() -> Bool {
	var ids = [CGDirectDisplayID](repeating: 0, count: 16)
	var count: UInt32 = 0
	guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return false }
	return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
}

func lidState() -> Lid { Lid(closed: lidClosed(), externalDisplay: externalDisplay()) }

func batteryStatus() -> Battery {
	let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
	let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
	for source in sources {
		guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
			description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
		return (description[kIOPSCurrentCapacityKey] as? Int, description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue, description[kIOPSIsChargingKey] as? Bool == true)
	}
	return (nil, false, false)
}
