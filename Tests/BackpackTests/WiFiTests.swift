import Testing
@testable import Backpack

final class FakeWiFi: WiFi {
	var current: String?
	var cached: [Network] = []
	var freshScans: [[Network]] = []
	var failingJoins = 0
	var scans: [String] = []
	var joined: [Network] = []

	init(on current: String?) { self.current = current }

	func scan(name: String?, cacheOnly: Bool) throws -> [Network] {
		scans.append(cacheOnly ? "cache" : "fresh")
		let all = cacheOnly ? cached : freshScans.isEmpty ? [] : freshScans.removeFirst()
		return all.filter { name == nil || $0.name == name }
	}

	func join(_ network: Network) throws {
		joined.append(network)
		if failingJoins > 0 {
			failingJoins -= 1
			throw WiFiError("join failed")
		}
		current = network.name
	}
}

struct JoinTests {
	let phone = Network(name: "phone", signal: -40)

	@Test func alreadyOnItDoesNothing() throws {
		let wifi = FakeWiFi(on: "phone")
		try joinSaved("phone", on: wifi)
		#expect(wifi.scans.isEmpty && wifi.joined.isEmpty)
	}

	@Test func joinsFromTheCacheWithoutScanning() throws {
		let wifi = FakeWiFi(on: "home")
		wifi.cached = [phone]
		try joinSaved("phone", on: wifi)
		#expect(wifi.scans == ["cache"])
		#expect(wifi.current == "phone")
	}

	@Test func scansWhenTheCachedJoinFails() throws {
		let wifi = FakeWiFi(on: "home")
		wifi.cached = [phone]
		wifi.freshScans = [[phone]]
		wifi.failingJoins = 1
		try joinSaved("phone", on: wifi)
		#expect(wifi.scans == ["cache", "fresh"])
		#expect(wifi.current == "phone")
	}

	@Test func scansAgainWhenOneScanMissesIt() throws {
		let wifi = FakeWiFi(on: "home")
		wifi.freshScans = [[], [phone]]
		try joinSaved("phone", on: wifi)
		#expect(wifi.scans == ["cache", "fresh", "fresh"])
		#expect(wifi.current == "phone")
	}

	@Test func givesUpAfterTwoScansAndStaysPut() {
		let wifi = FakeWiFi(on: "home")
		#expect(throws: WiFiError.self) { try joinSaved("phone", on: wifi) }
		#expect(wifi.scans == ["cache", "fresh", "fresh"])
		#expect(wifi.joined.isEmpty && wifi.current == "home")
	}

	@Test func failsWhenTheJoinFails() {
		let wifi = FakeWiFi(on: "home")
		wifi.freshScans = [[phone]]
		wifi.failingJoins = 1
		#expect(throws: WiFiError.self) { try joinSaved("phone", on: wifi) }
	}

	@Test(arguments: [Network(name: "phone", saved: false), Network(name: "phone", isOpen: true), Network(name: "phone", isOWE: true)])
	func neverJoinsAnUnsavedOrOpenCopy(of copy: Network) {
		let wifi = FakeWiFi(on: "home")
		wifi.cached = [copy]
		wifi.freshScans = [[copy], [copy]]
		#expect(throws: WiFiError.self) { try joinSaved("phone", on: wifi) }
		#expect(wifi.joined.isEmpty)
	}
}

struct LeaveTests {
	let phone = Network(name: "phone", signal: -10)

	@Test func joinsTheStrongestOtherSavedNetwork() throws {
		let wifi = FakeWiFi(on: "phone")
		wifi.freshScans = [[phone, Network(name: "weak", signal: -80), Network(name: "home", signal: -40)]]
		#expect(try leave("phone", on: wifi))
		#expect(wifi.current == "home")
	}

	@Test func staysWhenNothingElseIsInRange() throws {
		let wifi = FakeWiFi(on: "phone")
		wifi.freshScans = [[phone]]
		#expect(try !leave("phone", on: wifi))
		#expect(wifi.joined.isEmpty && wifi.current == "phone")
	}

	@Test func ignoresTheCache() throws {
		let wifi = FakeWiFi(on: "phone")
		wifi.cached = [Network(name: "home")]
		#expect(try !leave("phone", on: wifi))
		#expect(wifi.scans == ["fresh"])
	}

	@Test(arguments: [Network(name: "cafe", saved: false), Network(name: "cafe", isOpen: true), Network(name: "cafe", isOWE: true), Network(name: "cafe", autoJoinOff: true)])
	func neverLeavesForAnUnwantedNetwork(_ cafe: Network) throws {
		let wifi = FakeWiFi(on: "phone")
		wifi.freshScans = [[phone, cafe]]
		#expect(try !leave("phone", on: wifi))
		#expect(wifi.joined.isEmpty)
	}

	@Test func leavesAlreadyElsewhereAlone() throws {
		let wifi = FakeWiFi(on: "work")
		wifi.freshScans = [[Network(name: "home")]]
		#expect(try !leave("phone", on: wifi))
		#expect(wifi.joined.isEmpty)
	}

	@Test func reportsAFailedJoin() {
		let wifi = FakeWiFi(on: "phone")
		wifi.freshScans = [[Network(name: "home")]]
		wifi.failingJoins = 1
		#expect(throws: WiFiError.self) { try leave("phone", on: wifi) }
	}
}
