// swift-tools-version: 6.0
import PackageDescription

// Swift 6.2's Sendable region analysis made WMO debug builds of the two big
// modules reach 6-9 GB RSS per swift-frontend (NIO + GRDB + many @Sendable
// closure captures), jetsam-killing CI's ~7 GB runner (surfaces as a bare
// `error: fatalError`, swiftlang/swift-package-manager#7086). Swift 6.3 fixes
// the blowup (measured peak: 1.35 GB), so the workaround only applies to
// older compilers — drop this entirely once no 6.2 toolchain builds the repo.
#if compiler(>=6.3)
let noWMODebugWorkaround: [SwiftSetting] = []
#else
let noWMODebugWorkaround: [SwiftSetting] = [
    .unsafeFlags(["-no-whole-module-optimization"], .when(configuration: .debug)),
]
#endif

// Thinking about splitting this package (core vs app)? Read
// docs/research/2026-08-19-cold-build-split/findings.md first: a measured cold
// build is ~70% core / ~30% app, and the split was judged low-ROI on that evidence.
let package = Package(
    name: "TBD",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.65.0"),
        // A fork of 2.3.0 whose only change is how `Highlightr()` finds its
        // resource bundle: upstream reads SwiftPM's generated `Bundle.module`,
        // which looks only at the .app's root and the compiling machine's
        // absolute `.build` path and calls `fatalError` when both miss. An
        // installed TBD.app stages the bundle in `Contents/Resources`, so with
        // upstream it aborts at launch once that `.build` is gone. The fork
        // probes `Contents/Resources` too and lets `init?` return nil instead.
        // Re-check on a bump that upstream still has no such lookup of its own.
        .package(url: "https://github.com/cheapsteak/Highlightr", revision: "dd01313740eb9307f0f101d27ea63ec32a82271c"),
        .package(url: "https://github.com/siteline/swiftui-introspect", from: "1.0.0"),
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", from: "2.4.0"),
        .package(url: "https://github.com/LebJe/TOMLKit", from: "0.6.0"),
        .package(url: "https://github.com/apple/swift-markdown", from: "0.4.0"),
        // Test-only: `ImmediateClock`, for tier-1 tests whose sleeps should simply return. No
        // `Sources/` target links it. Its `TestClock` is used nowhere: clock-driven tests use
        // `EventDrivenTestClock` (Tests/TestSupport), and `no_polling_test_clock` keeps it so.
        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.0.0"),
    ],
    targets: [
        // The helper programs' contract: the holder's wire protocol, framing,
        // rendezvous paths and lock, the descriptor channel, and the peer
        // helper's frame codec and shadow peer record. A module with no
        // dependencies, so a change elsewhere in `TBDShared` recompiles
        // neither helper. What may go in: `Sources/TBDKernel/CLAUDE.md`.
        .target(
            name: "TBDKernel",
            path: "Sources/TBDKernel",
            exclude: ["CLAUDE.md"]
        ),
        .target(
            name: "TBDShared",
            dependencies: ["TBDKernel"],
            path: "Sources/TBDShared"
        ),
        // Per-worktree icon generation (AppKit + CoreGraphics + CoreText).
        // Extracted from TBDApp so the IconBaker executable can reuse the
        // same drawing code to produce Resources/AppIcon.icns without pulling
        // in the entire TBDApp dependency graph.
        .target(
            name: "TBDAppIcon",
            path: "Sources/TBDAppIcon"
        ),
        // libghostty-vt, Ghostty's terminal core, as the official vt-1.0.0
        // xcframework: a static library plus a `module.modulemap` that names
        // the module `GhosttyVt`, which is why the target has that name.
        // SwiftPM checks the checksum on every resolve. Bumping the pin means
        // reading the header diff, because a type change behind a `void*`
        // getter is invisible to the compiler, and checking the release's
        // minisign signature against Ghostty's published key.
        .binaryTarget(
            name: "GhosttyVt",
            url: "https://release.files.ghostty.org/libghostty-vt/1.0.0/ghostty-vt-1.0.0.xcframework.zip",
            checksum: "2c32b7409b2b6c2ef6cfd606526de357762ad458bdc27134ad074e86506a8bc2"
        ),
        // The structs the libghostty renderer shares byte for byte with its
        // Metal shaders. Header only; the one C file makes the C compiler
        // evaluate the header's layout assertions on every build.
        .target(
            name: "TBDGhosttyShaderTypes",
            path: "Sources/TBDGhosttyShaderTypes",
            publicHeadersPath: "include"
        ),
        // The headless half of the libghostty engine: the locked terminal
        // wrapper, its screen walks and snapshot writer, and the key, mouse,
        // selection and paste encoders. It imports no AppKit, Metal,
        // QuartzCore or CoreText, and must never import one: it is the half
        // the daemon can link, and the daemon must not link AppKit or Metal.
        // Adapted in part from tkzmux and termio, whose MIT licences ship in
        // the target directory.
        .target(
            name: "TBDGhosttyCore",
            dependencies: [
                "GhosttyVt",
                // `ProjectedScreen` and `TerminalScreen`, for the screen projection.
                "TBDShared",
            ],
            path: "Sources/TBDGhosttyCore",
            exclude: ["LICENSE-termio.txt", "LICENSE-tkzmux.txt"],
            // libghostty-vt is a static library with C++ inside.
            linkerSettings: [.linkedLibrary("c++")]
        ),
        // A terminal engine over libghostty-vt: a Metal renderer and an
        // AppKit view over `TBDGhosttyCore`'s terminal. Standalone on purpose:
        // it knows nothing of TBDApp and exposes its own API. Adapted in part
        // from tkzmux and termio, whose MIT licences ship in the target
        // directory.
        .target(
            name: "TBDGhosttyTerminal",
            dependencies: [
                // The terminal the view draws and feeds input to.
                "TBDGhosttyCore",
                // libghostty's C API directly: the render state the renderer
                // reads, and the key codes and colour types.
                "GhosttyVt",
                "TBDGhosttyShaderTypes",
            ],
            path: "Sources/TBDGhosttyTerminal",
            exclude: ["LICENSE-termio.txt", "LICENSE-tkzmux.txt"],
            // libghostty-vt is a static library with C++ inside.
            linkerSettings: [.linkedLibrary("c++")]
        ),
        // One-shot CLI that renders the default (no-ribbon) icon and writes
        // a multi-rep .icns file. Run `swift run IconBaker Resources/AppIcon.icns`
        // after changing TBDAppIcon/AppIcon.swift, then commit the result.
        .executableTarget(
            name: "IconBaker",
            dependencies: ["TBDAppIcon"],
            path: "Sources/IconBaker"
        ),
        .target(
            name: "TBDDaemonLib",
            dependencies: [
                "TBDShared",
                "TBDKernel",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                // The daemon is the default reader for a holder-backed session:
                // it drains that session's pty master into a libghostty-vt
                // emulator (Sources/TBDDaemon/Holder/GhosttyHolderEmulator.swift)
                // so an unattended job never wedges behind a full tty queue
                // (Sources/TBDDaemon/Holder/HolderReader.swift). The headless
                // core only: no AppKit, no Metal. Its `c++` linker setting
                // reaches the daemon through this dependency.
                "TBDGhosttyCore",
                .product(name: "TOMLKit", package: "TOMLKit"),
            ],
            path: "Sources/TBDDaemon",
            exclude: ["main.swift"],
            // `Resources` holds the phone app bundle the phone bridge serves,
            // at `Resources/phone-app/app.js` inside the resource bundle.
            resources: [.copy("Database/Migrations"), .copy("Resources")],
            // Swift 6.2 WMO-debug OOM workaround — see noWMODebugWorkaround above.
            swiftSettings: noWMODebugWorkaround
        ),
        .executableTarget(
            name: "TBDDaemon",
            dependencies: [
                "TBDDaemonLib",
            ],
            path: "Sources/TBDDaemon",
            exclude: ["Actuation", "Database", "Git", "Hooks", "Lifecycle", "Server", "SSH", "PR", "Keychain", "Claude", "Codex", "ModelProfile", "AskUserQuestion", "Diagnostics", "Process", "Mock", "PhoneBridge", "Resources", "Daemon.swift", "PIDFile.swift"],
            sources: ["main.swift"]
        ),
        .executableTarget(
            name: "TBDCLI",
            dependencies: [
                "TBDShared",
                "TBDKernel",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            path: "Sources/TBDCLI"
        ),
        // One process per shadow peer (docs/specs/2026-08-29-remote-peer-messaging-design.md
        // § "Shadow peer lifecycle"). Spawned by the daemon, one per remote
        // session it mirrors: it binds that shadow's socket, publishes and
        // rewrites that shadow's registry record, and exits when its stdin
        // closes. A separate executable rather than a thread in the daemon
        // because the record's pid is parsed from its *filename*, so one process
        // can publish exactly one valid record — and because stdin EOF is then a
        // cleanup signal the kernel delivers even to a SIGKILLed daemon's
        // children.
        //
        // Depends on `TBDKernel` alone, not on `TBDShared` or `TBDDaemonLib`:
        // what the helper needs, the record shape and the frame codec, lives
        // in the kernel, so a change elsewhere in `TBDShared` does not
        // recompile it. SwiftPM's import check in the CI build fails a helper
        // file that imports `TBDShared`; see
        // docs/specs/2026-10-30-helper-kernel-design.md. Its output is
        // os.Logger, not stdout — stdout is the frame channel back to the
        // daemon.
        .executableTarget(
            name: "TBDPeerHelper",
            dependencies: [
                "TBDKernel",
            ],
            path: "Sources/TBDPeerHelper"
        ),
        // One process per holder-transport session
        // (docs/specs/2026-08-30-pty-holder-session-transport-design.md). It
        // `forkpty()`s the job, owns the pty master for the session's life, and
        // hands a `dup` of it to whoever asks over SCM_RIGHTS — so the session
        // outlives the daemon that started it.
        //
        // A separate executable rather than a thread in the daemon for the
        // whole point of the design: the pty master must survive a daemon
        // restart, and a descriptor cannot outlive the process that holds it.
        //
        // Depends on `TBDKernel` alone, not on `TBDShared` or `TBDDaemonLib`:
        // what the holder needs, the rendezvous paths, the creation lock and
        // the wire protocol, lives in the kernel, so a change elsewhere in
        // `TBDShared` does not recompile it. SwiftPM's import check in the CI
        // build fails a helper file that imports `TBDShared`; see
        // docs/specs/2026-10-30-helper-kernel-design.md.
        .executableTarget(
            name: "TBDHolder",
            dependencies: [
                "TBDKernel",
            ],
            path: "Sources/TBDHolder"
        ),
        // TBD Server: the helper app (`TBD Server.app`) that launches the
        // daemon as a one-shot launchd job outside any GUI app's coalition,
        // behind `daemon_launch_helper_enabled`. The bundle's `Info.plist`
        // sits beside the sources and is excluded from the target; the
        // install step copies it into the bundle.
        //
        // Depends on `TBDKernel` alone, like the other helpers: the launch
        // contract it shares with the daemon lives there.
        .executableTarget(
            name: "TBDServer",
            dependencies: ["TBDKernel"],
            path: "Sources/TBDServer",
            exclude: ["Info.plist"]
        ),
        .systemLibrary(
            name: "CComrakFFI",
            path: "Sources/CComrakFFI"
        ),
        .executableTarget(
            name: "TBDApp",
            dependencies: [
                "TBDShared",
                "TBDKernel",
                "TBDAppIcon",
                "CComrakFFI",
                .product(name: "Highlightr", package: "Highlightr"),
                .product(name: "SwiftUIIntrospect", package: "swiftui-introspect"),
                .product(name: "MarkdownUI", package: "swift-markdown-ui"),
                .product(name: "TOMLKit", package: "TOMLKit"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Markdown", package: "swift-markdown"),
                "TBDGhosttyCore",
                "TBDGhosttyTerminal",
            ],
            path: "Sources/TBDApp",
            resources: [
                .copy("Resources/Icons"),
                .copy("Resources/markdown-default.css"),
                .copy("Resources/markdown-stylesheets.md"),
            ],
            // Swift 6.2 WMO-debug OOM workaround — see noWMODebugWorkaround
            // above. TBDApp is the larger of the two memory-heavy modules
            // (SwiftUI view bodies + MarkdownUI).
            swiftSettings: noWMODebugWorkaround,
            linkerSettings: [
                // The archive is a committed build input at a package-relative path.
                // Regenerate with scripts/build-rust.sh.
                .unsafeFlags(["-Lrust/comrak-ffi/lib", "-lcomrak_ffi"])
            ]
        ),
        .target(
            name: "TestSupport",
            path: "Tests/TestSupport"
        ),
        // The test helpers only the daemon and live tests use: the ones that
        // need the daemon library, and the sidecar-frame and recorded-child
        // fixtures, which need `TBDShared` and `TBDKernel`. They live apart
        // from `TestSupport` so that the app and holder tests, which use only
        // the generic helpers, compile against neither `TBDDaemonLib` nor
        // `TBDShared` through it, nor recompile when either changes. The CI
        // build's import check holds that line; see
        // docs/specs/2026-10-26-daemon-test-support-design.md.
        .target(
            name: "DaemonTestSupport",
            dependencies: [
                "TBDDaemonLib",
                "TBDShared",
                "TBDKernel",
            ],
            path: "Tests/DaemonTestSupport"
        ),
        // The handover corpus: the libghostty proof of concept's generated terminal states, as
        // named byte sequences, which the libghostty engine's handover suites run. A target of
        // its own, depending on nothing, so any test target can feed the same bytes without
        // depending on another test target. Test-only.
        .target(
            name: "TerminalCorpus",
            path: "Tests/TerminalCorpus"
        ),
        // User defaults the test process must register before any test runs,
        // as the app registers them in `applicationWillFinishLaunching`: a
        // constructor in this target runs when the test bundle loads. AppKit
        // reads `NSTableViewCanEstimateRowHeights` once per process and every
        // suite shares the process, so a test registering it is too late
        // whenever another suite built a table first. A second constructor
        // installs the main run loop guard (`MainRunLoopGuard.m`): Swift's
        // async test `main` exits 0 when the main run loop is stopped, and the
        // guard resumes it as `NSApplication.run()` would. A third installs a
        // SIGPIPE handler (`SIGPIPEHandler.c`), so a write to a closed pipe or
        // socket fails with EPIPE and a line on stderr instead of ending the
        // pass, while children still start with SIGPIPE at its default.
        // SwiftPM links the test bundle from every target's object files, not
        // archives, so each constructor is always in it; nothing has to call
        // into this target to keep one. Test-only.
        .target(
            name: "TestProcessDefaults",
            path: "Tests/TestProcessDefaults",
            linkerSettings: [.linkedFramework("Foundation")]
        ),
        .testTarget(
            name: "TBDSharedTests",
            dependencies: ["TBDShared", "TBDKernel", "TestSupport"],
            // `.process`, not `.copy`: process flattens the directory's files
            // into the bundle root, which is where
            // `Bundle.module.url(forResource:withExtension:)` looks. `.copy`
            // would preserve the `Fixtures/` subdirectory and every lookup
            // would return nil.
            resources: [.process("Fixtures")]
        ),
        // The kernel's own suites, depending on the kernel alone like the helpers.
        .testTarget(
            name: "TBDKernelTests",
            dependencies: ["TBDKernel"]
        ),
        .testTarget(
            name: "TBDDaemonTests",
            dependencies: [
                "TBDDaemonLib",
                "TBDShared",
                "TBDKernel",
                "TestSupport",
                "DaemonTestSupport",
                // Declared because the libghostty holder emulator's suite holds
                // the daemon's answers to the core's own constants: the frozen
                // device identity and the snapshot writer's reset prelude. The
                // sequence-boundary suite also replays a snapshot into a
                // headless viewer through the core.
                "TBDGhosttyCore",
                // The test host's SIGPIPE handler is in the bundle either way;
                // the dependency lets these suites check the handler in their
                // own two passes. See the target.
                "TestProcessDefaults",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Clocks", package: "swift-clocks"),
                // The loopback relay the URLSession relay transport's tests
                // connect to: a real HTTP and WebSocket server on 127.0.0.1
                // (PhoneBridge/LoopbackRelayServer.swift). Test-only; the
                // daemon itself never serves a WebSocket.
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        // Tier 3 (docs/specs/2026-07-24-test-hardening-design.md §3): suites whose
        // runtime depends on an external process they do not fully control — a real
        // tmux server, a spawned child racing a deadline, the replay firehose. They
        // live in their own target so CI can run them serially on an otherwise idle
        // machine instead of contending with the parallel pass. Adding a suite here
        // slows every PR; the bar is the §3 criterion, not "it feels slow".
        .testTarget(
            name: "TBDDaemonLiveTests",
            dependencies: [
                "TBDDaemonLib",
                "TBDShared",
                "TBDKernel",
                "TestSupport",
                "DaemonTestSupport",
                // Load-bearing for the same reason `TBDPeerHelperTests` depends
                // on `TBDPeerHelper` below: the suites under `Holder/` spawn the
                // real `TBDHolder` binary through the real `HolderSpawner`, so
                // the product has to be built and sit in the same products
                // directory as the test bundle. Nothing here imports it.
                "TBDHolder",
                // The attach-handoff suite replays a snapshot preamble into a
                // fresh headless libghostty terminal and compares screens,
                // which is the only honest test of a preamble: it asserts on
                // what a viewer would paint rather than on the bytes. The
                // detach-handback suite writes that terminal back out through
                // `GhosttySnapshotWriter`, the writer the app's handback uses,
                // so the round trip is the production code in both directions.
                "TBDGhosttyCore",
                // Checks the test host's SIGPIPE handler in the quiet pass's
                // own process, as `TBDDaemonTests` does in its two passes, and
                // reads its catch count across the peer link's failed write.
                "TestProcessDefaults",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Clocks", package: "swift-clocks"),
            ]
        ),
        .testTarget(
            name: "TBDAppTests",
            dependencies: [
                "TBDApp",
                "TBDKernel",
                "TestSupport",
                // Turns off NSTableView's row-height estimation for the whole
                // test process before any table exists, keeps the process
                // running through a stopped main run loop, and catches SIGPIPE;
                // see the target. Its object files are linked into the one test
                // bundle every test target shares, so it covers every pass, not
                // just this target.
                "TestProcessDefaults",
                // The engine suites build a headless libghostty terminal to
                // check what the engine does with its callbacks.
                "TBDGhosttyCore",
                "TBDGhosttyTerminal",
                // The ⌘-hover suite holds the link underline to the rect the
                // renderer draws a dotted underline with.
                "TBDGhosttyShaderTypes",
                .product(name: "Clocks", package: "swift-clocks"),
            ],
            resources: [
                .copy("Fixtures")
            ]
        ),
        // The libghostty engine's own suites. They need only the engine
        // targets (the headless core and the view over it), the view's
        // shader-types header (the renderer tests check the struct sizes the
        // shaders rely on), libghostty-vt itself (the continuation tests ask it for a
        // snapshot directly), and the generic test helpers (`TestSupport`,
        // for the fast-pass time limit), so they compile against nothing in
        // the app or the daemon.
        .testTarget(
            name: "TBDGhosttyTerminalTests",
            dependencies: [
                "TBDGhosttyCore",
                "TBDGhosttyTerminal",
                "TBDGhosttyShaderTypes",
                "GhosttyVt",
                "TestSupport",
                // The states the handover suites run.
                "TerminalCorpus",
            ]
        ),
        .testTarget(
            name: "TBDCLITests",
            dependencies: [
                "TBDCLI",
                "TBDShared",
                // The event-driven test clock, the scratch root and the
                // bounded poll, for the route lookup's stand-in children.
                "TestSupport",
            ]
        ),
        // The shadow peer helper's own suite. It depends on the EXECUTABLE
        // target for two reasons: `@testable import` reaches the parsing and
        // attribution-stripping helpers, and — the load-bearing one — the
        // integration tests spawn the real `TBDPeerHelper` binary, bind its
        // real socket and read its real record, so the product has to be built
        // and sit in the same products directory as the test bundle.
        //
        // Left in the fast PARALLEL pass deliberately, though it spawns a
        // child: `Tests/CLAUDE.md` § "Test tiers" makes the failure asymmetry
        // the tie-breaker — leaving a heavy suite in the parallel pass is the
        // status quo, while moving a suite into the serial pass taxes every PR
        // forever. The suite is `.serialized`, each helper lives for
        // milliseconds, and every wait is a bounded poll.
        .testTarget(
            name: "TBDPeerHelperTests",
            dependencies: [
                "TBDPeerHelper",
                "TBDKernel",
            ]
        ),
        // The holder's own suite. Like `TBDPeerHelperTests` above, its
        // dependency on the EXECUTABLE target is load-bearing rather than
        // cosmetic: the tests spawn the real `TBDHolder` binary, so the product
        // has to be built and sit in the same products directory as the test
        // bundle. `@testable import` reaching the holder's internals is the
        // lesser half.
        .testTarget(
            name: "TBDHolderTests",
            dependencies: [
                "TBDHolder",
                "TBDKernel",
                // `collectOutput(of:)`, which runs a spawned binary to
                // completion without parking a cooperative-pool thread on
                // `waitUntilExit()`. The alternative is a second hand-rolled
                // blocking wait in a target that spawns children, which is the
                // thing that helper exists to end. `TestSupport` holds only the
                // generic helpers, so this target depends on neither the daemon
                // library nor `TBDShared` through it.
                "TestSupport",
            ]
        ),
        // The helper's own suite: argument grammar and the bundle plist.
        .testTarget(
            name: "TBDServerTests",
            dependencies: ["TBDServer", "TBDKernel", "TestSupport"]
        ),
    ]
)
