import Foundation
import Testing
@testable import Backpack

struct SessionTests {
	let now = Date()

	func reason(after: TimeInterval = 0, endsAt: Date? = nil, thermal: ProcessInfo.ThermalState = .nominal, seriousFor: TimeInterval? = nil, battery: Int? = 50, onBattery: Bool = true) -> StopReason? {
		stopReason(now: now.addingTimeInterval(after), endsAt: endsAt ?? now.addingTimeInterval(3600), thermal: thermal, seriousSince: seriousFor.map { now.addingTimeInterval(-$0) }, battery: battery, onBattery: onBattery)
	}

	@Test func keepsGoingWhenAllIsWell() { #expect(reason() == nil) }

	@Test func endsExactlyWhenTimeIsUp() {
		#expect(reason(after: 3599) == nil)
		#expect(reason(after: 3600) == .timeUp)
	}

	@Test func criticalHeatEndsAtOnce() { #expect(reason(thermal: .critical) == .heat) }

	@Test func seriousHeatGetsThreeMinutes() {
		#expect(reason(thermal: .serious, seriousFor: 179) == nil)
		#expect(reason(thermal: .serious, seriousFor: 180) == .heat)
	}

	@Test func fairHeatIsFine() { #expect(reason(thermal: .fair) == nil) }

	@Test func endsAtTenPercentOnBattery() {
		#expect(reason(battery: 11) == nil)
		#expect(reason(battery: 10) == .battery)
	}

	@Test func lowBatteryIsFineWhilePluggedIn() { #expect(reason(battery: 5, onBattery: false) == nil) }

	@Test func unknownBatteryDoesNotEndIt() { #expect(reason(battery: nil) == nil) }

	@Test func heatIsReportedOverTimeAndBattery() { #expect(reason(after: 3600, thermal: .critical, battery: 1) == .heat) }

	@Test func pluggedInSessionEndsOnlyWhenUnplugged() {
		#expect(reason(after: 30 * 24 * 3600, endsAt: UNTIL_UNPLUGGED, onBattery: false) == nil)
		#expect(reason(endsAt: UNTIL_UNPLUGGED, battery: 90, onBattery: true) == .unplugged)
	}

	@Test func pluggedInSessionStillEndsOnHeat() { #expect(reason(endsAt: UNTIL_UNPLUGGED, thermal: .critical, onBattery: false) == .heat) }

	@Test func closedLidWithAMonitorIsDocked() {
		#expect(Lid(closed: true, externalDisplay: false) == .closed)
		#expect(Lid(closed: true, externalDisplay: true) == .docked)
		#expect(Lid(closed: false, externalDisplay: true) == .open)
	}

	@Test func batteryTextNamesThePowerState() {
		#expect(batteryText((84, true, false)) == "battery 84%, on battery")
		#expect(batteryText((84, false, true)) == "battery 84%, charging")
		#expect(batteryText((100, false, false)) == "battery 100%, plugged in, not charging")
		#expect(batteryText((nil, true, false)) == "battery unknown, on battery")
	}
}
