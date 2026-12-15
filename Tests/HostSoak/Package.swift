// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "IcliHostSoak",
    platforms: [.iOS(.v15)],
    products: [.executable(name: "IcliHostSoak", targets: ["IcliHostSoak"])],
    // Explicit name keeps "icli" valid from a worktree under another directory name.
    dependencies: [.package(name: "icli", path: "../..")],
    targets: [.executableTarget(name: "IcliHostSoak", dependencies: [.product(name: "IcliKit", package: "icli")])]
)
