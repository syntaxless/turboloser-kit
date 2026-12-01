// swift-tools-version:5.9
// TurboloserKit: the iPhone recording code shared by Dragon Drive and Dyno Logger, so both apps behave the same way
// when they record (crash-safe run file, background location, starting with the phone locked).
//
// The Foundation-only parts (RunJournal, LocationAccess) build and test on Linux and macOS; the CoreLocation part
// (RunLocation) builds only for iOS.
import PackageDescription

let package = Package(
    name: "TurboloserKit",
    // iOS 15 is Dragon Drive's deployment target; the logger needs 17. Anything newer is checked with #available.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "TurboloserKit", targets: ["TurboloserKit"])],
    targets: [
        .target(name: "TurboloserKit"),
        .testTarget(name: "TurboloserKitTests", dependencies: ["TurboloserKit"]),
    ]
)
