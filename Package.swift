// swift-tools-version:6.0
import PackageDescription

let package = Package(
	name: "Backpack",
	platforms: [.macOS(.v14)],
	targets: [
		.executableTarget(name: "Backpack", swiftSettings: [.swiftLanguageMode(.v5)]),
		.testTarget(name: "BackpackTests", dependencies: ["Backpack"], swiftSettings: [.swiftLanguageMode(.v5)]),
	]
)
