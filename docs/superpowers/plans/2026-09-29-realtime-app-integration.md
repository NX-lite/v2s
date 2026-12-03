# Native Realtime App Integration Implementation Plan

> **For agentic workers:** Use subagent-driven-development, test-driven-development, and verification-before-completion. Follow the approved 2026-09-28 design. All tests use fake drivers, synthetic PCM/captions, and no real provider or capture.

**Goal:** Start one native realtime enhancement session for each successfully captured, opted-in audio source; map its validated correction only to the matching local caption, while preserving local Speech/Translation, legacy sentence-HTTP correction, and ordinary Chat.

**Architecture:** A session owner at the AppModel boundary keeps a per-source driver/input/task/generation record. `CaptionEnhancementPolicy` selects exactly one enhancement mode per source. The existing `LiveTranscriptionSession` bounded PCM16 fan-out feeds only its corresponding driver; local recognized sentence callbacks create precise source/caption/utterance associations. Typed events cross the main actor only after generation and caption validation. Teardown revokes the generation before awaiting child tasks and clears all audio/media state.

**Tech Stack:** Swift 5.10, Swift concurrency, Swift Testing with fake driver and fake live-session factory, Xcode CI.

---

## File map

- Extend `Sources/V2SApp/App/AppModel.swift` only at existing successful-source registration, transcript/caption enqueue, correction submission, stop/provider-change, and test seams.
- Add `Sources/V2SApp/Services/NativeRealtimeSessionCoordinator.swift` for the per-source driver/input/reader/event-task ownership; inject a `RealtimeSessionDriving` factory and credential store.
- Extend `Sources/V2SApp/Services/LiveTranscriptionSession.swift` only if a RED test shows timestamp or delivery data missing for exact utterance mapping. Never await WebSocket work on its capture queue.
- Extend `Sources/V2SApp/Services/CaptionEnhancementPolicy.swift` and app settings/UI for explicit mutually exclusive per-source modes.
- Add fake-driven integration tests under `Tests/V2STests/`, and register any new production Swift source in `v2s.xcodeproj/project.pbxproj`.

## Task 1: One policy and one opted-in session per successful source

- [ ] **RED.** With two selected sources and one start failure, only successfully started, native-opted-in sources get a driver. Each gets its own alias, generation, PCM input, and independent start/stop. Zero native-selected sources create no connection; ordinary Chat use alone never starts one.
- [ ] **RED.** Legacy sentence correction and native realtime cannot both receive audio or issue provider requests for the same source. Switching a source between modes revokes the previous mode before enabling the next; other sources continue unaffected.
- [ ] **GREEN.** Add a fakeable coordinator/factory and wire it only after `LiveTranscriptionSession.start` succeeded and current AppModel lifecycle generation still matches. Load Keychain credential through the existing credential reference. A missing/invalid key affects only that source and shows a localized allowlisted status; local captions remain available.
- [ ] **VERIFY.** Focused AppModel/policy tests with fresh `TMPDIR`, `--skip-update --no-parallel`.

## Task 2: Bounded per-source PCM routing

- [ ] **RED.** Feed synthetic chunk streams from two source tokens; each driver receives only its source's chunks, in order, with 16-kHz PCM and monotonic times. A fan-out overflow, invalid chunk, or driver backpressure degrades/stops just that native source and never blocks capture, local Speech, another source, or Chat.
- [ ] **GREEN.** Create one reader task per source from `makeRealtimePCM16AudioInput()` after successful capture start. The reader converts only to the matching `RealtimeAudioChunk`; it does not copy provider-bound audio into ordinary settings or diagnostics. Stop cancels readers, closes fan-outs and drivers, and awaits cleanup outside the capture queue.
- [ ] **VERIFY.** Fake-driven tests explicitly suspend driver send and perform stop/source removal; no stale chunk may cross generation boundaries.

## Task 3: Local caption to utterance correlation

- [ ] **RED.** A local recognized sentence retains source token, source ID, caption ID, language pair, and monotonic audio interval. Commit only the PCM interval belonging to that caption. Two interleaved source captions cannot exchange audio or correction; two successive captions from one source cannot exchange a late response.
- [ ] **RED.** Suppressed duplicate/promoted local sentences must not consume or reassign another caption's audio interval. A missing/ambiguous interval yields a source-labeled suggestion or local-only caption, never a correction overwrite.
- [ ] **GREEN.** Extend the local committed-sentence metadata only as needed; use the existing capture-generation and sentence boundary data to make `RealtimeUtterance`. Enqueue/commit promptly when an accepted local final sentence gets its caption ID, not after potentially slow translation or for each partial draft. Do not infer a boundary from wall-clock `Date` alone.
- [ ] **VERIFY.** Test both legacy and modern Speech paths with synthetic boundaries and translation delayed across a provider result.

## Task 4: Apply validated correction and retranslation

- [ ] **RED.** A `correctedText` event updates exactly the matching current-generation source+caption, preserves original local text as history, and triggers local translation of corrected source text. It cannot mutate another source, a pruned caption, a later caption, or a different generation. A suggestion, failure, and expiry never overwrite caption text or append a Chat reply.
- [ ] **GREEN.** Reuse the existing translation/overlay/transcript update invariants, but keep native event handling separate from `CorrectionResult` because this is source-text correction and has its own trust/correlation contract. Track bounded outstanding caption IDs and prune on transcript/session changes.
- [ ] **VERIFY.** Focused AppModel integration tests cover stale event after stop/restart and after provider/model/source change, even when the event arrives during an `await`.

## Task 5: Lifecycle, disclosure, and complete offline verification

- [ ] **RED/GREEN.** Stop, app termination, source removal, video/realtime off, region/provider/model/key change, and capture failure revoke all relevant driver generations and queued media. The UI shows each active source and recipient, distinct localized failure states, and before-start session-count/cost warning. No native session auto-starts at app launch.
- [ ] **VERIFY.** Run full Swift tests with fresh `TMPDIR` and `--skip-update --no-parallel`, Node docs tests, `git diff --check`, source/Xcode registry and privacy scans. Tests must contain only synthetic media and fake transports.
- [ ] **CI.** Commit and push scoped branch changes, verify GitHub exact-SHA macOS Swift, Debug/Release, universal binary and artifact. Do not claim live provider acceptance or merge/PR/release.
