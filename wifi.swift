// Wi-Fi through the private CoreWiFi framework. The public CoreWLAN joins a network only with
// a password the app holds, reads network names only with Location permission, and scans at
// a throttled priority. This asks macOS to join a saved network with its own saved password.
// ponytail: undocumented, and macOS only allows it for now ("MISSING ENTITLEMENT, but
// allowing anyway"). If it's withdrawn, joins fail with a warning; go back to CoreWLAN then.
import Foundation

@objc protocol WiFiInterface {
	func activate()
	func invalidate()
	func currentKnownNetworkProfile() -> WiFiProfile?
	@objc(performScanWithParameters:error:) func scan(_ parameters: AnyObject) throws -> [WiFiNetwork]
	@objc(associateWithParameters:error:) func associate(_ parameters: AnyObject) throws
}

@objc protocol WiFiProfile {
	var networkName: String? { get }
	var isAutoJoinDisabled: Bool { get }
}

@objc protocol WiFiNetwork {
	var networkName: String? { get }
	var matchingKnownNetworkProfile: WiFiProfile? { get }
	var isOpen: Bool { get }
	var isOWE: Bool { get }
	@objc(RSSI) var signal: Int { get }
}

@objc protocol WiFiScanParameters {
	@objc(setSSID:) func setName(_ name: String)
	@objc(setIncludeMatchingKnownNetworkProfiles:) func setIncludeSaved(_ include: Bool)
	@objc(setCacheOnly:) func setCacheOnly(_ cacheOnly: Bool)
}

@objc protocol WiFiJoinParameters {
	@objc(setScanResult:) func setNetwork(_ network: AnyObject)
	@objc(setKnownNetworkProfile:) func setProfile(_ profile: AnyObject)
}

struct WiFiError: LocalizedError {
	let errorDescription: String?
	init(_ text: String) { errorDescription = text }
}

// Throws when an update renames what this relies on; calling a missing method would crash.
func make<P>(_ name: String, _ methods: [String], as: P.Type) throws -> P {
	dlopen("/System/Library/PrivateFrameworks/CoreWiFi.framework/CoreWiFi", RTLD_NOW)
	guard let type = NSClassFromString(name) as? NSObject.Type, methods.allSatisfy({ type.instancesRespond(to: Selector($0)) }) else {
		throw WiFiError("macOS no longer offers the Wi-Fi access Backpack uses.")
	}
	return unsafeBitCast(type.init(), to: P.self)
}

func withWiFi<T>(_ body: (WiFiInterface) throws -> T) throws -> T {
	let wifi = try make("CWFInterface", ["activate", "invalidate", "currentKnownNetworkProfile", "performScanWithParameters:error:", "associateWithParameters:error:"], as: WiFiInterface.self)
	_ = try make("CWFScanResult", ["networkName", "matchingKnownNetworkProfile", "isOpen", "isOWE", "RSSI"], as: AnyObject.self)
	_ = try make("CWFNetworkProfile", ["networkName", "isAutoJoinDisabled"], as: AnyObject.self)
	wifi.activate()
	defer { wifi.invalidate() }
	return try body(wifi)
}

// nil when not connected, or connected to a network that isn't saved.
func currentNetwork() -> String? {
	try? withWiFi { $0.currentKnownNetworkProfile()?.networkName }
}

// Takes about 6 seconds, or no time from the cache.
func scan(_ wifi: WiFiInterface, name: String? = nil, cacheOnly: Bool = false) throws -> [WiFiNetwork] {
	let parameters = try make("CWFScanParameters", ["setSSID:", "setIncludeMatchingKnownNetworkProfiles:", "setCacheOnly:"], as: WiFiScanParameters.self)
	if let name { parameters.setName(name) }
	parameters.setIncludeSaved(true)
	parameters.setCacheOnly(cacheOnly)
	return try wifi.scan(parameters as AnyObject)
}

// Only a saved network with a password qualifies, so an open copy of one is never joined.
func joinable(saved: Bool, isOpen: Bool, isOWE: Bool) -> Bool { saved && !isOpen && !isOWE }

func strongestJoinable(_ networks: [WiFiNetwork]) -> WiFiNetwork? {
	networks.filter { joinable(saved: $0.matchingKnownNetworkProfile != nil, isOpen: $0.isOpen, isOWE: $0.isOWE) }.max { $0.signal < $1.signal }
}

func join(_ wifi: WiFiInterface, _ network: WiFiNetwork) throws {
	guard let profile = network.matchingKnownNetworkProfile else { throw WiFiError("That network isn't saved on this Mac.") }
	let parameters = try make("CWFAssocParameters", ["setScanResult:", "setKnownNetworkProfile:"], as: WiFiJoinParameters.self)
	parameters.setNetwork(network as AnyObject)
	parameters.setProfile(profile as AnyObject)
	try wifi.associate(parameters as AnyObject)
}

// Blocks. Does nothing when already on the network.
func joinSaved(_ name: String) throws {
	try withWiFi { wifi in
		if wifi.currentKnownNetworkProfile()?.networkName == name { return }
		if let network = strongestJoinable(try scan(wifi, name: name, cacheOnly: true)), (try? join(wifi, network)) != nil { return }
		// One scan can miss a hotspot that's broadcasting.
		let found = try strongestJoinable(scan(wifi, name: name)) ?? strongestJoinable(scan(wifi, name: name))
		guard let network = found else { throw WiFiError("Couldn't find \(name) nearby, or it isn't saved on this Mac.") }
		try join(wifi, network)
	}
}

// Blocks. Returns false when no other saved network is in range. Uses a fresh scan because a
// cached one can list networks that are out of range by now.
func leave(_ hotspot: String) throws -> Bool {
	try withWiFi { wifi in
		let others = try scan(wifi).filter { $0.networkName != hotspot && $0.matchingKnownNetworkProfile?.isAutoJoinDisabled == false }
		guard let network = strongestJoinable(others), wifi.currentKnownNetworkProfile()?.networkName == hotspot else { return false }
		try join(wifi, network)
		return true
	}
}
