// Wi-Fi through the private CoreWiFi framework. The public CoreWLAN joins a network only with
// a password the app holds, reads network names only with Location permission, and scans at
// a throttled priority. This asks macOS to join a saved network with its own saved password.
// ponytail: undocumented, and macOS only allows it for now ("MISSING ENTITLEMENT, but
// allowing anyway"). If it's withdrawn, joins fail with a warning; go back to CoreWLAN then.
import Foundation

struct Network {
	var name: String?
	var saved = true
	var autoJoinOff = false
	var isOpen = false
	var isOWE = false
	var signal = 0
	var found: WiFiNetwork?
}

protocol WiFi {
	// nil when not connected, or connected to a network that isn't saved.
	var current: String? { get }
	// Takes about 6 seconds, or no time from the cache.
	func scan(name: String?, cacheOnly: Bool) throws -> [Network]
	func join(_ network: Network) throws
}

// Only a saved network with a password qualifies, so an open copy of one is never joined.
func strongestJoinable(_ networks: [Network]) -> Network? {
	networks.filter { $0.saved && !$0.isOpen && !$0.isOWE }.max { $0.signal < $1.signal }
}

// Blocks. Does nothing when already on the network.
func joinSaved(_ name: String, on wifi: WiFi) throws {
	if wifi.current == name { return }
	if let network = strongestJoinable(try wifi.scan(name: name, cacheOnly: true)), (try? wifi.join(network)) != nil { return }
	// One scan can miss a hotspot that's broadcasting.
	let found = try strongestJoinable(wifi.scan(name: name, cacheOnly: false)) ?? strongestJoinable(wifi.scan(name: name, cacheOnly: false))
	guard let network = found else { throw WiFiError("Couldn't find \(name) nearby, or it isn't saved on this Mac.") }
	try wifi.join(network)
}

// Blocks. Returns false when no other saved network is in range. Uses a fresh scan because a
// cached one can list networks that are out of range by now.
func leave(_ hotspot: String, on wifi: WiFi) throws -> Bool {
	let others = try wifi.scan(name: nil, cacheOnly: false).filter { $0.name != hotspot && !$0.autoJoinOff }
	guard let network = strongestJoinable(others), wifi.current == hotspot else { return false }
	try wifi.join(network)
	return true
}

@objc protocol WiFiInterface {
	func activate()
	func invalidate()
	func currentKnownNetworkProfile() -> WiFiProfile?
	@objc(performScanWithParameters:error:) func scan(_ parameters: AnyObject) throws -> NSArray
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

final class CoreWiFi: WiFi {
	private let wifi: WiFiInterface

	init() throws {
		_ = try make("CWFScanResult", ["networkName", "matchingKnownNetworkProfile", "isOpen", "isOWE", "RSSI"], as: AnyObject.self)
		_ = try make("CWFNetworkProfile", ["networkName", "isAutoJoinDisabled"], as: AnyObject.self)
		wifi = try make("CWFInterface", ["activate", "invalidate", "currentKnownNetworkProfile", "performScanWithParameters:error:", "associateWithParameters:error:"], as: WiFiInterface.self)
		wifi.activate()
	}

	deinit { wifi.invalidate() }

	var current: String? { wifi.currentKnownNetworkProfile()?.networkName }

	func scan(name: String?, cacheOnly: Bool) throws -> [Network] {
		let parameters = try make("CWFScanParameters", ["setSSID:", "setIncludeMatchingKnownNetworkProfiles:", "setCacheOnly:"], as: WiFiScanParameters.self)
		if let name { parameters.setName(name) }
		parameters.setIncludeSaved(true)
		parameters.setCacheOnly(cacheOnly)
		// A cast to [WiFiNetwork] would crash: Apple's classes don't declare these protocols.
		return try wifi.scan(parameters as AnyObject).map {
			let found = unsafeBitCast($0 as AnyObject, to: WiFiNetwork.self)
			let profile = found.matchingKnownNetworkProfile
			return Network(name: found.networkName, saved: profile != nil, autoJoinOff: profile?.isAutoJoinDisabled ?? false, isOpen: found.isOpen, isOWE: found.isOWE, signal: found.signal, found: found)
		}
	}

	func join(_ network: Network) throws {
		guard let found = network.found, let profile = found.matchingKnownNetworkProfile else { throw WiFiError("That network isn't saved on this Mac.") }
		let parameters = try make("CWFAssocParameters", ["setScanResult:", "setKnownNetworkProfile:"], as: WiFiJoinParameters.self)
		parameters.setNetwork(found as AnyObject)
		parameters.setProfile(profile as AnyObject)
		try wifi.associate(parameters as AnyObject)
	}
}
