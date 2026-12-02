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
	let flarp = Network(name: "Flarp", signal: -40)

	@Test func alreadyOnItDoesNothing() throws {
		let wifi = FakeWiFi(on: "Flarp")
		try joinSaved("Flarp", on: wifi)
		#expect(wifi.scans.isEmpty && wifi.joined.isEmpty)
	}

	@Test func joinsFromTheCacheWithoutScanning() throws {
		let wifi = FakeWiFi(on: "home")
		wifi.cached = [flarp]
		try joinSaved("Flarp", on: wifi)
		#expect(wifi.scans == ["cache"])
		#expect(wifi.current == "Flarp")
	}

	@Test func scansWhenTheCachedJoinFails() throws {
		let wifi = FakeWiFi(on: "home")
		wifi.cached = [flarp]
		wifi.freshScans = [[flarp]]
		wifi.failingJoins = 1
		try joinSaved("Flarp", on: wifi)
		#expect(wifi.scans == ["cache", "fresh"])
		#expect(wifi.current == "Flarp")
	}

	@Test func scansAgainWhenOneScanMissesIt() throws {
		let wifi = FakeWiFi(on: "home")
		wifi.freshScans = [[], [flarp]]
		try joinSaved("Flarp", on: wifi)
		#expect(wifi.scans == ["cache", "fresh", "fresh"])
		#expect(wifi.current == "Flarp")
	}

	@Test func givesUpAfterTwoScansAndStaysPut() {
		let wifi = FakeWiFi(on: "home")
		#expect(throws: WiFiError.self) { try joinSaved("Flarp", on: wifi) }
		#expect(wifi.scans == ["cache", "fresh", "fresh"])
		#expect(wifi.joined.isEmpty && wifi.current == "home")
	}

	@Test func failsWhenTheJoinFails() {
		let wifi = FakeWiFi(on: "home")
		wifi.freshScans = [[flarp]]
		wifi.failingJoins = 1
		#expect(throws: WiFiError.self) { try joinSaved("Flarp", on: wifi) }
	}

	@Test(arguments: [Network(name: "Flarp", saved: false), Network(name: "Flarp", isOpen: true), Network(name: "Flarp", isOWE: true)])
	func neverJoinsAnUnsavedOrOpenCopy(of copy: Network) {
		let wifi = FakeWiFi(on: "home")
		wifi.cached = [copy]
		wifi.freshScans = [[copy], [copy]]
		#expect(throws: WiFiError.self) { try joinSaved("Flarp", on: wifi) }
		#expect(wifi.joined.isEmpty)
	}
}

struct LeaveTests {
	let flarp = Network(name: "Flarp", signal: -10)

	@Test func joinsTheStrongestOtherSavedNetwork() throws {
		let wifi = FakeWiFi(on: "Flarp")
		wifi.freshScans = [[flarp, Network(name: "weak", signal: -80), Network(name: "home", signal: -40)]]
		#expect(try leave("Flarp", on: wifi))
		#expect(wifi.current == "home")
	}

	@Test func staysWhenNothingElseIsInRange() throws {
		let wifi = FakeWiFi(on: "Flarp")
		wifi.freshScans = [[flarp]]
		#expect(try !leave("Flarp", on: wifi))
		#expect(wifi.joined.isEmpty && wifi.current == "Flarp")
	}

	@Test func ignoresTheCache() throws {
		let wifi = FakeWiFi(on: "Flarp")
		wifi.cached = [Network(name: "home")]
		#expect(try !leave("Flarp", on: wifi))
		#expect(wifi.scans == ["fresh"])
	}

	@Test(arguments: [Network(name: "cafe", saved: false), Network(name: "cafe", isOpen: true), Network(name: "cafe", isOWE: true), Network(name: "cafe", autoJoinOff: true)])
	func neverLeavesForAnUnwantedNetwork(_ cafe: Network) throws {
		let wifi = FakeWiFi(on: "Flarp")
		wifi.freshScans = [[flarp, cafe]]
		#expect(try !leave("Flarp", on: wifi))
		#expect(wifi.joined.isEmpty)
	}

	@Test func leavesAlreadyElsewhereAlone() throws {
		let wifi = FakeWiFi(on: "work")
		wifi.freshScans = [[Network(name: "home")]]
		#expect(try !leave("Flarp", on: wifi))
		#expect(wifi.joined.isEmpty)
	}

	@Test func reportsAFailedJoin() {
		let wifi = FakeWiFi(on: "Flarp")
		wifi.freshScans = [[Network(name: "home")]]
		wifi.failingJoins = 1
		#expect(throws: WiFiError.self) { try leave("Flarp", on: wifi) }
	}
}
