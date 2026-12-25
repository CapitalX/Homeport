// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Homeport",
    // macOS 15: the floor of the MCP Swift SDK.
    platforms: [
        .macOS("15.0")
    ],
    dependencies: [
        // The MCP protocol layer (JSON-RPC, handshake, stdio and Streamable HTTP).
        // Pinned exactly: it parses every byte a client sends, so a new version
        // is a reviewed change, not a resolver's choice. Needs Swift 6.2.3+.
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0")
    ],
    targets: [
        // Tiny C target that declares the private libSystem SPI used to make this
        // process its own TCC-responsible process (the "disclaim shim").
        .target(
            name: "CDisclaim"
        ),
        // Reminders structure EventKit cannot reach (groups, sections, tags,
        // subtasks), through the private ReminderKit framework loaded at runtime.
        .target(
            name: "CReminderKit"
        ),
        // The single self-contained binary: MCP server + EventKit/Contacts engine.
        // The SDK links in statically, so it is still one binary and one TCC identity.
        .executableTarget(
            name: "Homeport",
            dependencies: ["CDisclaim", "CReminderKit", .product(name: "MCP", package: "swift-sdk")],
            exclude: ["Resources/Info.plist", "Resources/Homeport.entitlements"],
            linkerSettings: [
                .linkedFramework("EventKit"),
                .linkedFramework("Contacts"),
                // Notes has no EventKit equivalent; it is driven over Apple
                // Events via NSAppleScript (Foundation), which needs no extra
                // framework. AVFoundation + libsqlite3 back the Voice Memos
                // reader.
                .linkedFramework("AVFoundation"),
                // Places and travel times; Spotlight (MDQuery) and PDF text for
                // the file tools. None of these needs a TCC grant.
                .linkedFramework("MapKit"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("CoreServices"),
                .linkedFramework("PDFKit"),
                // Screenshots; this one needs the Screen Recording grant.
                .linkedFramework("ScreenCaptureKit"),
                .linkedLibrary("sqlite3")
            ]
        ),
        // Tests link against the executable target directly rather than forcing
        // a library split. The security-relevant pieces (the untrusted-content
        // table, handle normalization) are pure functions, so they need no
        // EventKit access and no TCC grant to exercise.
        .testTarget(
            name: "HomeportTests",
            dependencies: ["Homeport", .product(name: "MCP", package: "swift-sdk")],
            path: "Tests/HomeportTests"
        )
    ]
)
