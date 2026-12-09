// swift-tools-version: 6.2
import PackageDescription

// GlanceCore: everything that can be tested without root, a camera or a lock screen.
// CIRCap: the C capture core (libusb, built by tools/build-libusb.sh into Vendor/).
let usb = Context.packageDirectory + "/Vendor/libusb"

let package = Package(
  name: "Glance",
  platforms: [.macOS(.v26)],
  products: [.library(name: "GlanceCore", targets: ["GlanceCore"])],
  targets: [
    .target(
      name: "CIRCap",
      cSettings: [.unsafeFlags(["-I\(usb)/include/libusb-1.0"])],
      linkerSettings: [
        .unsafeFlags(["\(usb)/lib/libusb-1.0.a"]),
        .linkedFramework("IOKit"), .linkedFramework("CoreFoundation"), .linkedFramework("Security"),
      ]),
    .target(name: "GlanceCore"),
    .executableTarget(name: "glanced", dependencies: ["GlanceCore", "CIRCap"]),
    .executableTarget(name: "glance-session", dependencies: ["GlanceCore"]),
    .testTarget(name: "GlanceCoreTests", dependencies: ["GlanceCore", "CIRCap"]),
    // Glance.app. App/Bundle/bundle.sh wraps the binary into build/Glance.app.
    .executableTarget(name: "GlanceApp", dependencies: ["GlanceCore"], path: "App", exclude: ["Bundle"]),
    .testTarget(name: "GlanceAppTests", dependencies: ["GlanceApp"]),
  ]
)
