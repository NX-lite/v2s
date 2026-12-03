# Native Realtime Per-Source Session Driver Implementation Plan

> **For agentic workers:** Use subagent-driven-development, test-driven-development, and verification-before-completion. Execute the checked steps in order against the approved 2026-09-28 design. Never use real credentials, provider calls, live capture, or unsanitized provider payloads in tests.

**Goal:** Each selected audio source owns one independently cancellable native realtime WebSocket session that may enhance only its own matching caption, never create a Chat reply.

**Architecture:** A source-scoped actor owns the transport, setup/receive loop, bounded outbound audio, one utterance, and typed events. Existing pure codecs own vendor JSON; AppModel wiring and continuous frame capture are separate follow-on plans. The actor accepts a runtime-only video flag, initially false; Gemini's required AUDIO output is discarded while its output transcription is processed.

**Tech Stack:** Swift 5.10, Swift Testing, URLSession WebSocket boundary, `scripts/test-swift.sh`, Xcode CI.

---

## File map

- Modify `Sources/V2SApp/Models/RealtimeMediaEvent.swift`: source/generation/caption attribution on correction events and typed driver errors.
- Modify `Sources/V2SApp/Services/OpenAIXAIRealtimeCodec.swift` and `Sources/V2SApp/Services/QwenGeminiRealtimeCodec.swift` only when a RED test proves the current parser loses an event needed for safe correlation.
- Create `Sources/V2SApp/Services/NativeRealtimeSessionDriver.swift`: one actor per source, no UI or capture APIs.
- Create `Tests/V2STests/NativeRealtimeSessionDriverTests.swift`: fake connector and synthetic protocol events.
- Modify `Tests/V2STests/RealtimeMediaEventTests.swift` and the codec tests when their contracts change.
- Modify `v2s.xcodeproj/project.pbxproj`: register the new production source exactly once.

## Task 1: Make output attribution explicit

- [ ] **Step 1: RED.** In `RealtimeMediaEventTests`, construct a correction event with `sourceAlias: "audio-1"`, `generation: 7`, a fixed `captionID`, `utteranceID: "turn-1"`, and `text: "corrected"`. Assert each field remains available to the consumer. Run a fresh-TMPDIR focused test and observe the missing case signature.
- [ ] **Step 2: GREEN.** Change `RealtimeProviderEvent.correctedText` to carry those five fields. Source-scoped `suggestion`, `expired`, and `failure` events must also carry alias and generation. Make `RealtimeFailureCode` conform to `Error` so the driver throws fixed, comparable codes without an associated provider message. Do not include stable source IDs or raw provider details. Re-run the focused tests.
- [ ] **Step 3: RED/GREEN.** Add parser tests for a late response identifier when a provider supplies one. Preserve the allowlisted response ID in OpenAI/xAI/Qwen typed text and done events, capped at 128 ASCII-safe characters; reject malformed IDs. The driver must reject a mismatched response ID rather than assign it to a newer utterance. Gemini uses ordered `turnComplete` because its typed output has no response ID.
- [ ] **Step 4: Review.** Inspect the changed event and codec sources for payload logging and `String(describing:)` of provider data. Run `git diff --check` and focused parser tests.

## Task 2: Fake connection and finite setup handshake

- [ ] **Step 1: RED.** Add an actor-backed fake `RealtimeWebSocketConnection` with an async synthetic receive queue, a list of test-only sent message types, and a close count. Its connector records the sanitized host/profile but never performs network I/O. A test starts the driver, confirms `start` remains suspended before server ACK, delivers `session.updated` for OpenAI/xAI/Qwen or `setupComplete` for Gemini, and confirms it becomes ready only then.
- [ ] **Step 2: RED.** Add cases for invalid alias, missing credential, invalid workspace/region, connector failure, setup error, and a 20 ms test handshake timeout. Suspend connector or setup send as well as ACK receive: the finite timeout must bound the whole setup operation, not only the post-send wait. Each failure must return an allowlisted code and leave any obtained fake socket closed; no raw URL, credential, or server message enters errors or events. Observe the expected missing-driver compile failure before implementation.
- [ ] **Step 3: GREEN.** Create `NativeRealtimeSessionDriver` as an actor conforming to `RealtimeSessionDriving`. Inject immutable `NativeRealtimeSettings`, credential, generic source role, connector, `videoEnabled: Bool = false`, and a finite handshake timeout (5 seconds in production). `start(sourceAlias:generation:)` validates via `RealtimeEndpointResolver`, connects, sends the profile's codec setup containing only the ephemeral alias and generic role, installs one receive task, and waits for the profile-specific ACK. Only a current generation/state can finish setup.
- [ ] **Step 4: GREEN.** Model states `stopped`, `connecting`, `ready`, `awaitingCommitAck`, `awaitingResponse`, `failed`, and `expired`. Arm the timeout before connector/send can suspend; ACK, stop, or failure cancels it and settles the start operation once. A late connector result is closed, and a late send/ACK cannot mark the stopped driver ready. Close the socket on every unsuccessful setup. Re-run the focused driver suite.
- [ ] **Step 5: RED/GREEN.** Suspend the fake connector or setup receive, call `stop`, then deliver a late ACK. Assert `start` cannot succeed, the socket remains closed, and no event claims readiness. Recheck generation and state after each `await`.

## Task 3: Bound audio without blocking capture

- [ ] **Step 1: RED.** Test that `sendAudioChunk` rejects wrong alias/generation, non-16 kHz, empty/odd PCM, and codec-overlimit chunks before any socket send. A valid chunk is admitted promptly but remains local until its utterance is committed.
- [ ] **Step 2: RED.** Fill a per-source 512,000-byte / 128-chunk audio mailbox before commit. The next chunk must yield `.backpressure`, clear that source's queued media, and not affect a second driver. Assert no unbounded pending continuations.
- [ ] **Step 3: GREEN.** Admit chunks into one actor-owned FIFO with byte and chunk accounting. A single sender task drains only the committed time interval, then sends its manual boundary; actor methods never await socket I/O while admitting the next chunk. Recheck state/generation when each send resumes. Do not drop old audio to make room; fail/degrade that source visibly on overflow.
- [ ] **Step 4: GREEN.** Keep chunks later than a committed utterance's end timestamp queued for the next utterance. Reject a commit whose interval does not contain the audio being committed; never send a later chunk before the earlier commit boundary. Add tests for ordered timestamps and stop clearing the mailbox.

## Task 4: One mapped utterance and one completed correction

- [ ] **Step 1: RED.** Build a `RealtimeUtterance` with a fixed caption ID and monotonic interval. Commit it while valid audio is queued; assert audio is sent before the manual boundary. A second concurrent commit must fail without sending another boundary. A text delta alone must never emit `correctedText`.
- [ ] **Step 2: RED.** For OpenAI/xAI/Qwen, fake `input_audio_buffer.committed`, then verify exactly one text-only `response.create`. For Qwen, verify it is not sent before the ACK. For Gemini, verify `activityStart`, audio, `activityEnd`, and no `response.create`; a generated audio payload is discarded rather than played or treated as text.
- [ ] **Step 3: GREEN.** Store only one pending record: alias, generation, caption ID, utterance ID, interval, provider response ID if available, and up to 8,192 characters of accumulated text. Accept text only after the current commit/response phase. Emit `correctedText` only after successful `response.done` or Gemini `turnComplete`, and only for the current pending record. Clear the record on success or failure.
- [ ] **Step 4: RED/GREEN.** Feed unsolicited text, a mismatched/late response ID, malformed JSON, a cancelled response, or text that is empty, overlong, or an obvious conversational answer. None may overwrite a caption. A safe, source-labeled `suggestion` is allowed only when it does not imply a validated correction. Test a response arriving after stop/restart and one source failing while another continues.
- [ ] **Step 5: RED/GREEN.** For text-only OpenAI/xAI/Qwen, any output-audio event fails that source with `.capabilityRejected` and never plays audio. For Gemini, discard required generated AUDIO payload, use only bounded `outputTranscription`, and emit `expired` on `goAway`; a new generation is required after expiry, with no automatic media replay.

## Task 5: Runtime-only video gate

- [ ] **Step 1: RED.** `sendVideoFrame` with the default-off flag or no active audio session must send nothing. With an explicit flag and active audio, only Qwen/Gemini accept `visual-composite` JPEG frames within the codec cap; OpenAI/xAI reject native video. A frame before any Qwen audio is held until the first audio append, matching the provider's documented ordering.
- [ ] **Step 2: RED/GREEN.** Rate-limit to one composite per second per driver, retain at most the newest unsent frame, and drop an older frame under pressure without dropping audio. Stop/permission revocation clears the frame. The frame queue is in-memory only and never emits pixels into diagnostics.

## Task 6: Verification and GitHub gate

- [ ] **Step 1: Verify.** Run focused fake-socket and parser tests with a fresh `TMPDIR`, `--skip-update --no-parallel`; run the full Swift suite the same way, then `node --test Tests/Docs/*.test.cjs` and `git diff --check`. All provider data is synthetic.
- [ ] **Step 2: Register.** Add `NativeRealtimeSessionDriver.swift` exactly once to Xcode's file reference, build file, group, and Sources phase; confirm the dynamic Xcode registry test detects no omissions.
- [ ] **Step 3: Audit.** Search changed production files for secret/media logging, raw provider errors, real capture, and real network calls in tests. Confirm only the production connector can instantiate URLSession WebSocket tasks.
- [ ] **Step 4: CI.** Stage only scoped source/tests/project changes, commit to the approved `codex/upstream-rebuild-impl` line, push that branch for GitHub macOS Swift, Debug, Release, and universal checks, and verify the run's exact HEAD SHA. Do not create a PR, merge, release, or call a paid provider. A green CI run proves offline compilation/tests, not live protocol acceptance.
