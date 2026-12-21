// Decisions with no side effects, so the tests can check them without a Mac in a bag.
import Foundation

let LOW_BATTERY_PERCENT = 10
let SERIOUS_HEAT_GRACE: TimeInterval = 3 * 60
let TICK: TimeInterval = 30
// A session with this end time has no timer: it runs until the Mac goes on battery.
let UNTIL_UNPLUGGED = Date.distantFuture

enum StopReason: String {
	case timeUp = "time's up"
	case heat = "too hot"
	case battery = "battery low"
	case unplugged = "unplugged"
	case manual = "stopped"
}

func stopReason(now: Date, endsAt: Date, thermal: ProcessInfo.ThermalState, seriousSince: Date?, battery: Int?, onBattery: Bool) -> StopReason? {
	if thermal == .critical { return .heat }
	if thermal == .serious, let since = seriousSince, now.timeIntervalSince(since) >= SERIOUS_HEAT_GRACE { return .heat }
	if onBattery, endsAt == UNTIL_UNPLUGGED { return .unplugged }
	if onBattery, let battery, battery <= LOW_BATTERY_PERCENT { return .battery }
	if now >= endsAt { return .timeUp }
	return nil
}

// A closed lid with a monitor attached is a docked Mac in use, not one in a bag.
enum Lid: String {
	case open
	case closed
	case docked = "closed, external display"

	init(closed: Bool, externalDisplay: Bool) { self = !closed ? .open : externalDisplay ? .docked : .closed }
}

typealias Battery = (percent: Int?, onBattery: Bool, charging: Bool)

func batteryText(_ battery: Battery) -> String {
	let power = battery.onBattery ? "on battery" : battery.charging ? "charging" : "plugged in, not charging"
	return "battery \(battery.percent.map { "\($0)%" } ?? "unknown"), \(power)"
}

extension ProcessInfo.ThermalState {
	var name: String {
		switch self {
		case .nominal: "nominal"
		case .fair: "fair"
		case .serious: "serious"
		case .critical: "critical"
		@unknown default: "unknown"
		}
	}
}
