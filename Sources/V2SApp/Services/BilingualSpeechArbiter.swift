import CoreMedia
import Foundation
import NaturalLanguage

struct BilingualRecognitionCandidate: Equatable, Sendable {
    let languageID: String
    let text: String
    let averageConfidence: Double
    let isFinal: Bool
    let startSeconds: Double?
    let endSeconds: Double?
    let isPrimary: Bool
}

struct BilingualSpeechArbiter: Sendable {
    private(set) var primaryCandidate: BilingualRecognitionCandidate?
    private(set) var secondaryCandidate: BilingualRecognitionCandidate?
    private(set) var lastWinningIsPrimary: Bool?

    static let primaryBias: Double = 0.06
    static let hysteresisMargin: Double = 0.04
    static let overlapProximitySeconds: Double = 1.5

    mutating func reset() {
        primaryCandidate = nil
        secondaryCandidate = nil
        lastWinningIsPrimary = nil
    }

    static func score(_ candidate: BilingualRecognitionCandidate) -> Double {
        let trimmed = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return -1.0
        }

        let clampedConfidence: Double
        if candidate.averageConfidence.isNaN {
            clampedConfidence = 0.0
        } else {
            clampedConfidence = min(max(candidate.averageConfidence, 0.0), 1.0)
        }

        var totalScore = clampedConfidence
        let candidateBaseCode = baseLanguageCode(candidate.languageID)

        if hasScriptMismatch(in: trimmed, forBaseLanguage: candidateBaseCode) {
            totalScore -= 0.25
        }

        if trimmed.count >= 3 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(trimmed)
            let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
            if let top = hypotheses.max(by: { $0.value < $1.value }),
               top.key != .undetermined {
                let nlBaseCode = baseLanguageCode(top.key.rawValue)
                if nlBaseCode == candidateBaseCode, top.value >= 0.65 {
                    totalScore += 0.08
                } else if nlBaseCode != candidateBaseCode,
                          top.value >= 0.80,
                          scriptFamily(forBaseLanguage: nlBaseCode) != scriptFamily(forBaseLanguage: candidateBaseCode) {
                    totalScore -= 0.12
                }
            }
        }

        if candidate.isPrimary {
            totalScore += primaryBias
        }

        return totalScore
    }

    mutating func ingest(_ candidate: BilingualRecognitionCandidate) -> BilingualRecognitionCandidate? {
        if candidate.isPrimary {
            primaryCandidate = candidate
        } else {
            secondaryCandidate = candidate
        }

        let trimmed = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let otherCandidate = candidate.isPrimary ? secondaryCandidate : primaryCandidate
        guard let other = otherCandidate,
              !other.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.overlaps(candidate, other),
              let primary = primaryCandidate,
              let secondary = secondaryCandidate else {
            lastWinningIsPrimary = candidate.isPrimary
            return candidate
        }

        var primaryScore = Self.score(primary)
        var secondaryScore = Self.score(secondary)

        // Hysteresis prevents rapid flickering between live partial hypotheses.
        if !candidate.isFinal, let lastWinningIsPrimary {
            if lastWinningIsPrimary {
                primaryScore += Self.hysteresisMargin
            } else {
                secondaryScore += Self.hysteresisMargin
            }
        }

        let primaryWins = primaryScore >= secondaryScore
        if primaryWins == candidate.isPrimary {
            lastWinningIsPrimary = primaryWins
            return candidate
        }

        return nil
    }

    private enum ScriptFamily: Equatable {
        case chinese
        case japanese
        case korean
        case latin
        case cyrillic
        case arabic
        case greek
        case hebrew
        case thai
        case devanagari
        case other(String)
    }

    private static let latinBaseCodes: Set<String> = [
        "en", "es", "fr", "de", "it", "pt", "nl", "sv",
        "da", "no", "fi", "pl", "tr", "vi", "id", "ms"
    ]

    private static func baseLanguageCode(_ languageID: String) -> String {
        languageID
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first?
            .lowercased() ?? languageID.lowercased()
    }

    private static func scriptFamily(forBaseLanguage baseCode: String) -> ScriptFamily {
        if baseCode == "zh" { return .chinese }
        if baseCode == "ja" { return .japanese }
        if baseCode == "ko" { return .korean }
        if latinBaseCodes.contains(baseCode) { return .latin }
        switch baseCode {
        case "ru", "uk", "bg", "sr", "be", "mk":
            return .cyrillic
        case "ar", "fa", "ur":
            return .arabic
        case "el":
            return .greek
        case "he", "iw":
            return .hebrew
        case "th":
            return .thai
        case "hi", "mr", "ne":
            return .devanagari
        default:
            return .other(baseCode)
        }
    }

    private static func hasScriptMismatch(in text: String, forBaseLanguage baseCode: String) -> Bool {
        let scalars = text.unicodeScalars
        let hasLetters = scalars.contains { $0.properties.isAlphabetic }

        switch baseCode {
        case "zh":
            guard hasLetters else { return false }
            return !scalars.contains(where: isCJKIdeograph)
        case "ja":
            guard hasLetters else { return false }
            return !scalars.contains(where: isJapaneseScript)
        case "ko":
            guard hasLetters else { return false }
            return !scalars.contains(where: isHangul)
        default:
            guard latinBaseCodes.contains(baseCode), hasLetters else {
                return false
            }
            return !scalars.contains(where: isLatinLetter)
        }
    }

    private static func isCJKIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,
             0x3400...0x4DBF,
             0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    private static func isJapaneseScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x309F,
             0x30A0...0x30FF,
             0x31F0...0x31FF,
             0xFF66...0xFF9D:
            return true
        default:
            return isCJKIdeograph(scalar)
        }
    }

    private static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xAC00...0xD7AF,
             0x1100...0x11FF,
             0x3130...0x318F:
            return true
        default:
            return false
        }
    }

    private static func isLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0041...0x005A,
             0x0061...0x007A,
             0x00C0...0x00D6,
             0x00D8...0x00F6,
             0x00F8...0x024F,
             0x1E00...0x1EFF:
            return true
        default:
            return false
        }
    }

    private static func overlaps(
        _ lhs: BilingualRecognitionCandidate,
        _ rhs: BilingualRecognitionCandidate
    ) -> Bool {
        guard let lhsStart = lhs.startSeconds,
              let lhsEnd = lhs.endSeconds,
              let rhsStart = rhs.startSeconds,
              let rhsEnd = rhs.endSeconds else {
            return true
        }
        return max(lhsStart, rhsStart) <= min(lhsEnd, rhsEnd) + overlapProximitySeconds
    }
}
