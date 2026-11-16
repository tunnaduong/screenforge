# Contributing

Thanks for helping! A few ground rules keep ScreenForge fast and maintainable.

## Workflow
1. `swift build && swift test`. All tests must pass.
2. `xcodegen && xcodebuild -scheme ScreenForge-iOS -destination 'generic/platform=iOS Simulator' build`
   and the same for `ScreenForge-macOS`.
3. For engine changes, run `scripts/demo_vnc_server.py` with `swift run vnc-probe … --metal` and include the numbers in your PR.
4. Keep commits focused and update `CHANGELOG.md` and the docs.

## Code rules
- Protocol logic never lives in SwiftUI views. New protocols implement `RemoteConnection` (see docs/ARCHITECTURE.md).
- Nothing pixel-related runs on the main thread. No per-frame allocations in the render path.
- No `try!`, `fatalError()` or force unwraps in production paths (the only `fatalError` is the unavailable
  `init(coder:)`). Treat everything from the network as hostile: bounds-check it.
- Never log secrets, clipboard contents or keystrokes.
- Swift 5 language mode with `ExistentialAny`. Prefer `async/await`, actors and locks over ad-hoc queues.
- Dependencies: Apple frameworks only unless discussed first. Any third-party code must be MIT/BSD/Apache-compatible and listed in the README.
