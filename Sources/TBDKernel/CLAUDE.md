# TBDKernel

The contract the helper programs share with the daemon: the holder's wire protocol, framing, rendezvous paths and creation lock, the descriptor channel, the peer helper's frame codec and shadow peer record, and the process helpers and paths those need, and TBD Server's launch contract: the helper's paths, launch-job label and environment names, the `launchctl` runner, resource-coalition reads and the responsible-process lookup. `TBDHolder`, `TBDPeerHelper` and `TBDServer` depend on this module alone. Design: [`docs/specs/2026-10-30-helper-kernel-design.md`](../../docs/specs/2026-10-30-helper-kernel-design.md).

- **A declaration goes into the kernel only if a helper program or its tests need it,** directly or through another kernel declaration. Everything else goes into `TBDShared`.
- **The kernel depends on no other module,** first-party or package.
- **The wire shapes stay byte-identical.**
  - For the holder, these are the Codable names and shapes, the rendezvous directory and file names, `HolderRendezvous.sunPathLimit` and `HolderProtocolVersion.busySentinel`. The daemon must work with every holder version that has ever shipped, as the protocol section of [`docs/specs/2026-08-30-pty-holder-session-transport-design.md`](../../docs/specs/2026-08-30-pty-holder-session-transport-design.md) says.
  - For the peer helper, Claude Code's side fixes `PeerBridgeFrameCodec.peerProtocol` and the shape of the shadow peer record.
- **TBD Server's helper version guard hashes `BoundedRun.swift`, `HelperLaunchJob.swift`, `KernelPaths.swift`, `KernelPaths+TBDServer.swift` and `ProcessCoalition.swift`** along with `Sources/TBDServer` (`Tests/TBDServerTests/HelperVersionGuardTests.swift`), so a change to any of them needs a `HelperVersion.current` bump, and a new `TBDServer` use of another kernel file must add that file to the guard's list. Keep those files to the helper's contract: a declaration only the holder or the peer helper uses goes in a file of its own, as the holders directory does in `KernelPaths+Holder.swift`, so that editing it never forces a bump.

A file outside the kernel that names a kernel declaration imports `TBDKernel` itself, and its target lists `TBDKernel`; nothing re-exports it.
