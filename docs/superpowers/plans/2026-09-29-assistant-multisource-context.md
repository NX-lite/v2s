# Multi-Source Visual Context for Ordinary Chat Implementation Plan

> **For agentic workers:** Use subagent-driven-development, test-driven-development, and verification-before-completion. This plan implements the already approved 2026-09-28 design; it does not authorize live capture or provider calls in automated tests.

**Goal:** Ask and Follow Up continue to produce one ordinary Chat reply per invocation, using one immutable source-attributed transcript snapshot and either selected recent visual frames or the legacy one-shot screenshot.

**Architecture:** A request-scoped context value owns ordered image records and transcript labels. The assistant coordinator chooses exactly one visual path for an action, builds the action-specific prompt once, and passes bounded images through the existing Chat/Responses/Gemini HTTP client. A typed image-capability failure permits one text-only, source-labeled OCR retry without appending an extra reply.

**Tech Stack:** Swift 5.10, Swift Testing with fake image/provider seams, existing HTTP transport stubs, Xcode CI.

---

## File map

- Extend `Sources/V2SApp/Models/AssistantModels.swift` with request-scoped, ephemeral image records and source alias/category fields for transcript entries.
- Extend `Sources/V2SApp/Services/AssistantPromptBuilder.swift` with ordered source/visual attribution without changing Ask versus Follow Up instructions.
- Extend `Sources/V2SApp/Services/OpenAIResponsesClient.swift` and `Sources/V2SApp/Services/AssistantCoordinator.swift` for bounded multi-image ordinary Chat input; preserve the current single-screenshot entry point.
- Add a fakeable selected-frame provider adapter, not a second Chat responder or realtime-provider reply path.
- Update `Sources/V2SApp/App/AppModel.swift` only to construct the immutable action snapshot and pass the session's selected visual context.
- Update matching `Tests/V2STests/*Tests.swift` files; register every new production source in `v2s.xcodeproj/project.pbxproj`.

## Task 1: Immutable request context and limits

- [ ] **RED.** Test zero, one, and four ordered selected images with synthetic PNG/JPEG bytes, ephemeral `display-1`/`window-1` aliases, friendly labels, capture times, and OCR. Reject a fifth image, a frame older than five seconds, a frame larger than 1 MiB or 1024×1024, and aggregate bytes over 4 MiB. No test opens ScreenCaptureKit.
- [ ] **GREEN.** Add `AssistantVisualImage` and `AssistantRequestContext` as `Sendable` values. Construct them once for an Ask/Follow Up invocation; selected image order and matching OCR travel together in the same record. Keep raw display/window IDs and bundle IDs out of provider-facing fields.
- [ ] **VERIFY.** Run fresh-TMPDIR focused model tests and `git diff --check`. Check the value remains unchanged when the live transcript or frame cache changes after invocation.

## Task 2: Source-attributed prompts remain action-specific

- [ ] **RED.** Assert each transcript entry serializes ephemeral alias, friendly source label, category, timestamp, original text, and translation in stored order. With multiple selected images, assert their aliases/labels and source-labeled OCR appear in the prompt. Assert Ask and Follow Up still have different instructions and suffixes for identical context.
- [ ] **GREEN.** Extend the existing prompt builder with bounded metadata only; do not embed raw base64 images in prompt text. Make attached-image wording reflect the actual image count and fallback state. Preserve all prior one-shot screenshot wording when continuous visual mode is off.
- [ ] **VERIFY.** Re-run `AssistantPromptBuilderTests` and `AppModelAssistantIntegrationTests` with fresh `TMPDIR`; existing ordinary Chat source/language behavior must remain unchanged.

## Task 3: One ordinary Chat request with ordered multi-image parts

- [ ] **RED.** Stub `HTTPTransport` and assert Chat Completions, Responses, and Gemini `generateContent` each serialize the same text once followed by exactly the selected 0/1/4 image parts in order. A separate test proves the old single-image API still sends exactly one image.
- [ ] **RED.** Make a provider 400 response echo both padded and unpadded base64 from different synthetic images. Assert UI-visible errors contain none of those exact tokens, data URLs, authorization values, or raw provider media, while ordinary non-media text is not erased.
- [ ] **GREEN.** Extend `OpenAIResponsesClient.respond` with a bounded ordered image-array overload. Reuse the existing URL/configuration and sanitized-error path; pass every encoded image token to exact-token redaction. Preserve existing `screenshotPNGData` callers via a one-image adapter rather than changing old behavior.
- [ ] **VERIFY.** Run focused `OpenAIResponsesClientTests` and correction-provider regression tests; no real HTTP request is allowed.

## Task 4: Coordinator chooses one visual path and one reply

- [ ] **RED.** With continuous video off, assert one legacy current-display screenshot/OCR capture per action. With enabled selected images, assert no legacy screenshot call, exactly one ordered selected-frame snapshot, and one ordinary Chat send/reply. A native realtime subtitle event must not call the assistant responder.
- [ ] **RED.** On a typed image-unsupported response, assert one retry only with the same immutable transcript/action/time, labeled OCR and no images; mark visibly that images were not sent. Auth, rate-limit, malformed, and server errors must not trigger this retry. Cancellation or source revocation between first send and retry must prevent a stale reply.
- [ ] **GREEN.** Inject the selected-frame snapshot provider into `AssistantCoordinator`, retain the existing `AssistantScreenContextProviding` for the off/default path, and preserve request-generation guards around every await. Replace the pending reply once on success/failure; never append one reply per source or conflate Ask with Follow Up.
- [ ] **VERIFY.** Run `AssistantCoordinatorTests`, `AppModelAssistantIntegrationTests`, and status presentation tests with synthetic data only.

## Task 5: Integration and CI boundary

- [ ] **VERIFY.** Run focused suites, then full Swift tests with fresh `TMPDIR`, `--skip-update --no-parallel`; run `node --test Tests/Docs/*.test.cjs` and `git diff --check`.
- [ ] **AUDIT.** Confirm no stable source IDs, raw frames/OCR/transcript prompt, provider body, URL query key, or base64 media enter logs, exceptions, settings, or fixtures. Inspect new and changed production files and use only fake transport/capture tests.
- [ ] **CI.** Register every new production file, stage only scoped changes, commit and push the approved feature branch, then verify exact-SHA GitHub Swift, Xcode Debug/Release, universal binary, and artifact results. Do not claim live provider acceptance, merge, PR, release, or launch an incomplete build as a finished feature.
