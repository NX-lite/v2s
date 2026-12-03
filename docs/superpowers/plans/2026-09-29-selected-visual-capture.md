# Selected Visual Capture and Realtime Sharing Implementation Plan

> **For agentic workers:** Use subagent-driven-development, test-driven-development, and verification-before-completion. This plan implements the approved 2026-09-28 design. Automated tests use synthetic frames and fake capture/driver seams only; never initiate live ScreenCaptureKit capture or a provider call.

**Goal:** With an active audio source and explicit session-only consent, capture only up to four selected display/application/window sources, retain bounded fresh frames for ordinary Chat, and share one labeled composite sequence with each eligible realtime audio session. Continuous video is off on every launch.

**Architecture:** A source catalog resolves a fresh, selected `VisualSource` only. A fakeable capture boundary owns ScreenCaptureKit in production; a source-scoped in-memory cache owns newest frames and OCR with monotonic timestamps. A coordinator normalizes frames, builds a bounded labeled composite, and fans it out to Qwen/Gemini session drivers at no more than 1 fps per eligible session. AppModel owns selection and lifecycle; revocation invalidates generation before awaits and clears all pixels, OCR, composites, and pending sends.

**Tech Stack:** Swift 5.10, ScreenCaptureKit production seam, Swift Testing fakes, AppKit/CoreGraphics image normalization, Xcode CI.

---

## File map

- Extend `Sources/V2SApp/Models/VisualSource.swift` for ephemeral aliases and session-only selection, preserving the existing four-source cap.
- Extend `Sources/V2SApp/Services/VisualSourceCatalog.swift` to resolve selected sources against fresh ScreenCaptureKit results, never by a stale window title.
- Add a fakeable visual frame capture protocol and production ScreenCaptureKit adapter; keep `ScreenContextProvider` as the existing on-demand, off-mode path.
- Add a pure frame normalizer/compositor and in-memory selected-frame cache with injectable clock.
- Add a visual capture coordinator that owns start/stop, source availability, generation, frame rate, and driver fan-out.
- Wire `Sources/V2SApp/App/AppModel.swift` only after the pure components pass; update settings UI, privacy strings, and `Config/Info.plist` before enabling capture.
- Add focused `Tests/V2STests/*Tests.swift`; register every new production source in `v2s.xcodeproj/project.pbxproj`.

## Task 1: Selection and source-resolution safety

- [ ] **RED.** Test no visual selection after a new launch, independent display/application/window selection in stable user order, a fifth selection visibly rejected, and all choices cleared on stop or video-off. Use fake catalog entries only.
- [ ] **RED.** Test a selected window disappearing or being replaced by a new window with the same title. It must become unavailable; no title-based rebinding, alternate window, full-display, or camera fallback is allowed.
- [ ] **GREEN.** Resolve each selection by its current ScreenCaptureKit identity only while its session is active. Produce provider-facing `display-1`/`window-1` aliases and approved friendly labels; never pass raw display, window, bundle, or device IDs to a provider.
- [ ] **VERIFY.** Run focused source-model/catalog tests with fresh `TMPDIR` and `--skip-update --no-parallel`.

## Task 2: Strict, fakeable frame boundary

- [ ] **RED.** Fake capture must record the exact requested selected source IDs. Assert no capture with video off, no successful audio source, missing permission, removed source, or unavailable selected source. Permission loss during an await invalidates the frame.
- [ ] **GREEN.** Implement a capture protocol returning timestamped pixels and a production ScreenCaptureKit adapter. A selected-window or selected-application filter captures only that target; a display filter hard-excludes every v2s-owned window, including settings and overlay. Confirm exclusions after each fresh catalog refresh, not only once at startup.
- [ ] **VERIFY.** Inspect the actual `SCContentFilter` construction. Tests must never construct production capture or request macOS screen permission. No fallback to the legacy one-shot screenshot inside this continuous-capture boundary.

## Task 3: Bounded latest-frame cache and compositor

- [ ] **RED.** Synthetic 0/1/4-source frames preserve selection order, alias, friendly label, capture time, and matching OCR. Chat snapshot admits only fresh frames, each <=1024x1024 and <=1 MiB, total <=4 MiB; older than five seconds and oversize frames become visibly unavailable, not silently omitted.
- [ ] **RED.** A composite contains at most four labeled source tiles, <=1920x1080 and <=1 MiB. For Qwen, encode stricter so base64 remains <=256 KiB (roughly <=192 KiB raw). If it cannot meet an endpoint's bound, fail that frame visibly; do not silently drop a selected source or leak an unlabeled tile.
- [ ] **GREEN.** Keep only newest normalized bytes and bounded OCR per selected source in memory. Make an immutable per-action snapshot for Ask/Follow Up; subsequent live cache changes cannot mutate it. Hold at most the newest unsent composite per eligible driver.
- [ ] **VERIFY.** Run pure normalizer/cache/compositor tests with fake clocks and synthetic bytes. No image fixtures from a real screen or disk cache.

## Task 4: Runtime video gate and shared fan-out

- [ ] **RED.** With two active audio sources, Qwen/Gemini receive one composite per session per second, not a stream per visual source. OpenAI/xAI receive no realtime frame, but selected fresh frames remain eligible for ordinary Chat. No driver receives media before an active source and explicit video enablement.
- [ ] **RED.** Test enable/disable, audio-source removal, provider/model change, capture stop, permission loss, and selected-window disappearance while capture or send is suspended. Generation invalidation must prevent late pixels or OCR reaching a driver or a later Chat action; clear every affected cache and pending composite atomically.
- [ ] **GREEN.** Connect the coordinator to active source-scoped realtime drivers via a bounded, nonblocking send. Never await network I/O on the capture callback. Keep session-only toggle and selection out of persisted settings; video is off after relaunch.
- [ ] **VERIFY.** Run focused lifecycle and AppModel integration tests; audit absence of raw frame, OCR, source identity, or provider response logging.

## Task 5: User disclosure and GitHub gate

- [ ] **RED/GREEN.** Present active audio/visual sources, exact recipients, duplicate per-session visual sends, a nonnumeric cost warning, and separate ordinary Chat recipient for Ask/Follow Up. State that Gemini generated audio can still be billed though v2s never plays it. Update all supported localizations and the macOS screen-capture permission description before exposing the toggle.
- [ ] **VERIFY.** Run fresh-TMPDIR full Swift tests, `node --test Tests/Docs/*.test.cjs`, `git diff --check`, and a source audit for no real provider or capture in tests. Register all new Swift sources in Xcode.
- [ ] **CI.** Commit and push only scoped changes on the approved feature branch, then verify exact-SHA GitHub macOS tests, Debug/Release builds, universal binary, and artifact. CI success is offline evidence, not live capture or provider acceptance. Do not merge, open a PR, or release.
