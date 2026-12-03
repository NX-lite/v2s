# OpenAI and xAI Realtime Codec Implementation Plan

> Implement with the executing-plans and test-driven-development skills. This is an offline protocol slice, not a claim of live provider acceptance.

**Goal:** Build pure, fakeable encoders and allowlisted event parsers for the OpenAI GA realtime and xAI Grok Voice WebSocket protocols. Neither codec opens a socket, touches the microphone, stores media, or starts a session.

**References:** [OpenAI realtime conversations](https://developers.openai.com/api/docs/guides/realtime-conversations), [xAI realtime reference](https://docs.x.ai/developers/rest-api-reference/inference/voice), [xAI Speech to Speech](https://docs.x.ai/developers/model-capabilities/audio/speech-to-speech). The xAI text-only response shape is prepared for offline tests; live acceptance is unverified and must fail visibly rather than play audio.

## Task 1: Red codec tests

**Files:** `Tests/V2STests/OpenAIXAIRealtimeCodecTests.swift`, `Tests/Isolated/OpenAIXAIRealtimeCodecSmoke.swift`.

- [ ] Assert exact `session.update` shape for a source alias, PCM16 16 kHz, manual turn detection, and text-only output/instructions. Never include stable source identifiers.
- [ ] Assert audio appends encode only a valid, even-byte PCM16 chunk of the matching alias and sample rate; reject empty/oversize/mismatched chunks.
- [ ] Assert commit and text-only `response.create` events are distinct; OpenAI uses `output_modalities`, xAI uses `modalities` as approved, with a live-acceptance caveat.
- [ ] Assert OpenAI `response.output_text.delta/.done`, xAI `response.text.delta` and `response.output_text.delta`, committed/ready/done/error, output-audio rejection, binary-message refusal, and malformed/large payload refusal. Only allowlisted status/code reaches callers; no raw provider message or audio bytes.
- [ ] Compile the isolated smoke test *before* implementing the source; expect missing codec symbol (red).

## Task 2: Minimal pure codec

**File:** `Sources/V2SApp/Services/OpenAIXAIRealtimeCodec.swift`.

- [ ] Encode JSON using `JSONSerialization` with a generic typed failure, never interpolate raw payload into an error.
- [ ] Validate all outbound audio boundaries before base64 encoding; source aliases are ephemeral and bounded; no native video method for either provider.
- [ ] Parse only capped JSON text events and return typed ready/updated/committed/text/audio-output/done/failure/ignored events; unknown provider error details must map to fixed failure codes.
- [ ] Keep outgoing and incoming buffers ephemeral; no print/log/diagnostics of payload or key.
- [ ] Re-run isolated smoke with fresh temporary module cache, source parse, and `git diff --check`.

## Task 3: Xcode and GitHub CI

- [ ] Register the new production source exactly once in `v2s.xcodeproj/project.pbxproj` (file ref, build file, group, Sources phase).
- [ ] Run `node --test Tests/Docs/*.test.cjs`; confirm Xcode registry test passes.
- [ ] Commit only finished code/tests/plan, push the approved feature branch for the user-requested GitHub build verification, and verify the run's exact SHA/test/build conclusions.
- [ ] Treat CI as offline build/test evidence, not a live provider acceptance test or completed app feature.
