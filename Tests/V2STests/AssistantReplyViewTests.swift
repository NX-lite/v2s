import Foundation
import Testing
@testable import v2s

@Suite struct AssistantReplyViewTests {
    @Test func presentationSelectsNewestReplyMinusOffsetAndKeepsProviderText() {
        let older = AssistantReply(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            action: .followUp,
            content: .response("Provider reply: do not translate this.")
        )
        let newer = AssistantReply(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            action: .ask,
            content: .thinking
        )

        let presentation = AssistantReplyPresentation.resolve(
            replies: [older, newer],
            replyScrollOffset: 1,
            screenStatus: .ocrFailed,
            languageID: "zh-Hans"
        )

        #expect(presentation?.reply == older)
        #expect(presentation?.actionTitle == "追问")
        #expect(presentation?.text == "Provider reply: do not translate this.")
        #expect(presentation?.warning == "已发送当前屏幕，但无法识别其中的文字。")
    }

    @Test func presentationOnlyIncludesWarningForWarningStatuses() {
        let reply = AssistantReply(id: UUID(), action: .ask, content: .thinking)

        let presentation = AssistantReplyPresentation.resolve(
            replies: [reply],
            replyScrollOffset: 0,
            screenStatus: .screenshotSent,
            languageID: "en"
        )

        #expect(presentation?.actionTitle == "Ask")
        #expect(presentation?.text == "Thinking…")
        #expect(presentation?.warning == nil)
    }

    @Test func presentationReturnsNilForEmptyReplyHistory() {
        #expect(
            AssistantReplyPresentation.resolve(
                replies: [],
                replyScrollOffset: 0,
                screenStatus: .ready,
                languageID: "en"
            ) == nil
        )
    }

    @Test func liveTranscriptionStripReturnsNilWhenStateIsNil() {
        let reply = AssistantReply(id: UUID(), action: .ask, content: .response("Reply only"))
        let replyPresentation = AssistantReplyPresentation.resolve(
            replies: [reply],
            replyScrollOffset: 0,
            screenStatus: .ready,
            languageID: "en"
        )

        #expect(replyPresentation != nil)
        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: nil,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: true
            ) == nil
        )
    }

    @Test func liveTranscriptionStripPrefersActiveDraftDuringThinkingAndResponse() {
        var state = OverlayPreviewState(
            translatedText: "已提交译文",
            sourceText: "Committed source",
            sourceName: "System Audio",
            draftSourceText: "Draft source"
        )
        state.setDraftTranslation("草稿译文", sourceText: "Draft source", promotionID: nil)

        for content in [AssistantReplyContent.thinking, .response("Model answer")] {
            let reply = AssistantReply(id: UUID(), action: .ask, content: content)
            let replyPresentation = AssistantReplyPresentation.resolve(
                replies: [reply],
                replyScrollOffset: 0,
                screenStatus: .ready,
                languageID: "en"
            )
            #expect(replyPresentation != nil)

            let strip = OverlayLiveTranscriptionStripPresentation.resolve(
                state: state,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: true
            )
            #expect(
                strip == OverlayLiveTranscriptionStripPresentation(
                    primaryText: "草稿译文",
                    secondaryText: "Draft source",
                    isDraft: true
                )
            )
        }
    }

    @Test func liveTranscriptionStripFallsBackToCommittedCaptionWhenNoDraftIsActive() {
        let nilDraftState = OverlayPreviewState(
            translatedText: "已提交译文",
            sourceText: "Committed source",
            sourceName: "System Audio",
            draftSourceText: nil
        )
        let whitespaceDraftState = OverlayPreviewState(
            translatedText: "已提交译文",
            sourceText: "Committed source",
            sourceName: "System Audio",
            draftSourceText: "   \n "
        )

        for state in [nilDraftState, whitespaceDraftState] {
            let strip = OverlayLiveTranscriptionStripPresentation.resolve(
                state: state,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: true
            )
            #expect(
                strip == OverlayLiveTranscriptionStripPresentation(
                    primaryText: "已提交译文",
                    secondaryText: "Committed source",
                    isDraft: false
                )
            )
        }
    }

    @Test func liveTranscriptionStripFallsBackToCommittedTranslationWhenDraftHasNoTranslationAndOriginalIsHidden() {
        let state = OverlayPreviewState(
            translatedText: "已提交译文",
            sourceText: "Committed source",
            sourceName: "System Audio",
            draftSourceText: "Draft source",
            draftTranslatedText: nil
        )

        let strip = OverlayLiveTranscriptionStripPresentation.resolve(
            state: state,
            showsOriginal: false,
            showsTranslated: true,
            translatedFirst: true
        )
        #expect(
            strip == OverlayLiveTranscriptionStripPresentation(
                primaryText: "已提交译文",
                secondaryText: nil,
                isDraft: false
            )
        )
    }

    @Test func liveTranscriptionStripRespectsLanguageOrderVisibilityAndEmptyStrings() {
        let state = OverlayPreviewState(
            translatedText: "Translated line",
            sourceText: "Source line",
            sourceName: "Mic"
        )

        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: state,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: false
            ) == OverlayLiveTranscriptionStripPresentation(
                primaryText: "Source line",
                secondaryText: "Translated line",
                isDraft: false
            )
        )

        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: state,
                showsOriginal: true,
                showsTranslated: false,
                translatedFirst: true
            ) == OverlayLiveTranscriptionStripPresentation(
                primaryText: "Source line",
                secondaryText: nil,
                isDraft: false
            )
        )

        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: state,
                showsOriginal: false,
                showsTranslated: true,
                translatedFirst: false
            ) == OverlayLiveTranscriptionStripPresentation(
                primaryText: "Translated line",
                secondaryText: nil,
                isDraft: false
            )
        )

        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: state,
                showsOriginal: false,
                showsTranslated: false,
                translatedFirst: true
            ) == nil
        )

        let sourceOnlyState = OverlayPreviewState(
            translatedText: "   \n",
            sourceText: "  Source only  ",
            sourceName: "Mic"
        )
        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: sourceOnlyState,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: true
            ) == OverlayLiveTranscriptionStripPresentation(
                primaryText: "Source only",
                secondaryText: nil,
                isDraft: false
            )
        )

        let translatedOnlyState = OverlayPreviewState(
            translatedText: "  Translated only  ",
            sourceText: "",
            sourceName: "Mic"
        )
        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: translatedOnlyState,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: false
            ) == OverlayLiveTranscriptionStripPresentation(
                primaryText: "Translated only",
                secondaryText: nil,
                isDraft: false
            )
        )

        let emptyState = OverlayPreviewState(
            translatedText: "",
            sourceText: "   ",
            sourceName: "Mic"
        )
        #expect(
            OverlayLiveTranscriptionStripPresentation.resolve(
                state: emptyState,
                showsOriginal: true,
                showsTranslated: true,
                translatedFirst: true
            ) == nil
        )
    }
}
