// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "foottrace-swift",
  platforms: [.iOS(.v16), .macOS(.v13)],
  products: [.library(name: "Foottrace", targets: ["Foottrace"])],
  targets: [
    .target(name: "Foottrace"),
    .testTarget(name: "FoottraceTests", dependencies: ["Foottrace"], resources: [.copy("Cases")])
  ]
)
