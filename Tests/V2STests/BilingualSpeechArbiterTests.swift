import Testing
@testable import v2s

@Suite struct BilingualSpeechArbiterTests {
    @Test func picksSecondaryChineseWhenPrimaryEmitsLowConfidencePhonetics() {
        var arbiter = BilingualSpeechArbiter()

        let primaryPhonetic = BilingualRecognitionCandidate(
            languageID: "en",
            text: "knee how ma jin tian",
            averageConfidence: 0.34,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 2.0,
            isPrimary: true
        )
        let secondaryChinese = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "你好吗，今天天气不错",
            averageConfidence: 0.91,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 2.0,
            isPrimary: false
        )

        let initialWinner = arbiter.ingest(primaryPhonetic)
        #expect(initialWinner == primaryPhonetic)

        let winner = arbiter.ingest(secondaryChinese)
        #expect(winner == secondaryChinese)
        #expect(winner?.languageID == "zh-Hans")
        #expect(arbiter.lastWinningIsPrimary == false)
    }

    @Test func picksPrimaryEnglishWhenSecondaryEmitsLowerConfidenceHomophones() {
        var arbiter = BilingualSpeechArbiter()

        let secondaryHomophone = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "哈喽艾瑞万",
            averageConfidence: 0.42,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 2.0,
            isPrimary: false
        )
        let primaryEnglish = BilingualRecognitionCandidate(
            languageID: "en",
            text: "Hello everyone, let us begin the review",
            averageConfidence: 0.92,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 2.0,
            isPrimary: true
        )

        _ = arbiter.ingest(secondaryHomophone)
        let winner = arbiter.ingest(primaryEnglish)

        #expect(winner == primaryEnglish)
        #expect(winner?.languageID == "en")
        #expect(arbiter.lastWinningIsPrimary == true)
    }

    @Test func picksSecondaryWhenPrimaryIsEmptyOrWhitespace() {
        var arbiter = BilingualSpeechArbiter()

        let emptyPrimary = BilingualRecognitionCandidate(
            languageID: "en",
            text: "   \n\t ",
            averageConfidence: 0.95,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 1.5,
            isPrimary: true
        )
        let clearSecondary = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "我们现在开始吧",
            averageConfidence: 0.88,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 1.5,
            isPrimary: false
        )

        #expect(arbiter.ingest(emptyPrimary) == nil)

        let winner = arbiter.ingest(clearSecondary)
        #expect(winner == clearSecondary)
        #expect(winner?.languageID == "zh-Hans")
        #expect(arbiter.lastWinningIsPrimary == false)
    }

    @Test func primaryBiasAndHysteresisPreventFlickerWhenConfidenceIsClose() {
        // Two-character strings avoid NaturalLanguage length >= 3 bonuses so scoring
        // isolates primaryBias and hysteresisMargin deterministically.
        var arbiter = BilingualSpeechArbiter()

        let primaryFinal = BilingualRecognitionCandidate(
            languageID: "en",
            text: "Hi",
            averageConfidence: 0.80,
            isFinal: true,
            startSeconds: 0.0,
            endSeconds: 1.0,
            isPrimary: true
        )
        let secondaryEqualFinal = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "你好",
            averageConfidence: 0.80,
            isFinal: true,
            startSeconds: 0.0,
            endSeconds: 1.0,
            isPrimary: false
        )

        #expect(BilingualSpeechArbiter.score(primaryFinal) > BilingualSpeechArbiter.score(secondaryEqualFinal))
        #expect(arbiter.ingest(primaryFinal) == primaryFinal)
        #expect(arbiter.ingest(secondaryEqualFinal) == nil)

        var partialArbiter = BilingualSpeechArbiter()
        let primaryPartial = BilingualRecognitionCandidate(
            languageID: "en",
            text: "Hi",
            averageConfidence: 0.80,
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 1.0,
            isPrimary: true
        )
        let slightlyHigherSecondaryPartial = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "你好",
            averageConfidence: 0.80 + BilingualSpeechArbiter.primaryBias + (BilingualSpeechArbiter.hysteresisMargin / 2.0),
            isFinal: false,
            startSeconds: 0.0,
            endSeconds: 1.0,
            isPrimary: false
        )

        #expect(partialArbiter.ingest(primaryPartial) == primaryPartial)
        #expect(partialArbiter.ingest(slightlyHigherSecondaryPartial) == nil)
        #expect(partialArbiter.lastWinningIsPrimary == true)
    }

    @Test func losingTrackNoisyPartialDoesNotOverwriteWinningDraft() {
        var arbiter = BilingualSpeechArbiter()

        let winningPrimary = BilingualRecognitionCandidate(
            languageID: "en",
            text: "Please share the updated metrics",
            averageConfidence: 0.93,
            isFinal: false,
            startSeconds: 1.0,
            endSeconds: 3.0,
            isPrimary: true
        )
        let noisySecondaryPartial = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "啊嗯",
            averageConfidence: 0.28,
            isFinal: false,
            startSeconds: 1.2,
            endSeconds: 2.8,
            isPrimary: false
        )

        #expect(arbiter.ingest(winningPrimary) == winningPrimary)
        #expect(arbiter.ingest(noisySecondaryPartial) == nil)
        #expect(arbiter.lastWinningIsPrimary == true)

        var reverseArbiter = BilingualSpeechArbiter()
        let winningSecondary = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "请看最新的数据报表",
            averageConfidence: 0.93,
            isFinal: false,
            startSeconds: 1.0,
            endSeconds: 3.0,
            isPrimary: false
        )
        let noisyPrimaryPartial = BilingualRecognitionCandidate(
            languageID: "en",
            text: "uh",
            averageConfidence: 0.25,
            isFinal: false,
            startSeconds: 1.1,
            endSeconds: 2.9,
            isPrimary: true
        )

        #expect(reverseArbiter.ingest(winningSecondary) == winningSecondary)
        #expect(reverseArbiter.ingest(noisyPrimaryPartial) == nil)
        #expect(reverseArbiter.lastWinningIsPrimary == false)
    }

    @Test func switchesCleanlyAcrossNonOverlappingConsecutiveTimeWindows() {
        var arbiter = BilingualSpeechArbiter()

        // Window 1 (0..<2s): English wins.
        let win1Primary = BilingualRecognitionCandidate(
            languageID: "en",
            text: "Good morning everyone",
            averageConfidence: 0.92,
            isFinal: true,
            startSeconds: 0.0,
            endSeconds: 2.0,
            isPrimary: true
        )
        let win1Secondary = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "古德毛宁",
            averageConfidence: 0.36,
            isFinal: true,
            startSeconds: 0.0,
            endSeconds: 2.0,
            isPrimary: false
        )
        #expect(arbiter.ingest(win1Primary) == win1Primary)
        #expect(arbiter.ingest(win1Secondary) == nil)
        #expect(arbiter.lastWinningIsPrimary == true)

        // Window 2 (3..<5s): Chinese wins.
        let win2Primary = BilingualRecognitionCandidate(
            languageID: "en",
            text: "shian zai kai shi",
            averageConfidence: 0.32,
            isFinal: false,
            startSeconds: 3.0,
            endSeconds: 5.0,
            isPrimary: true
        )
        let win2Secondary = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "我们现在开始讨论",
            averageConfidence: 0.93,
            isFinal: true,
            startSeconds: 3.0,
            endSeconds: 5.0,
            isPrimary: false
        )
        _ = arbiter.ingest(win2Primary)
        let win2Winner = arbiter.ingest(win2Secondary)
        #expect(win2Winner == win2Secondary)
        #expect(win2Winner?.languageID == "zh-Hans")
        #expect(arbiter.lastWinningIsPrimary == false)

        // Window 3 (6..<8s): English wins again.
        let win3Secondary = BilingualRecognitionCandidate(
            languageID: "zh-Hans",
            text: "来特阿斯",
            averageConfidence: 0.31,
            isFinal: false,
            startSeconds: 6.0,
            endSeconds: 8.0,
            isPrimary: false
        )
        let win3Primary = BilingualRecognitionCandidate(
            languageID: "en",
            text: "Let us review the action items",
            averageConfidence: 0.94,
            isFinal: true,
            startSeconds: 6.0,
            endSeconds: 8.0,
            isPrimary: true
        )
        _ = arbiter.ingest(win3Secondary)
        let win3Winner = arbiter.ingest(win3Primary)
        #expect(win3Winner == win3Primary)
        #expect(win3Winner?.languageID == "en")
        #expect(arbiter.lastWinningIsPrimary == true)
    }
}
