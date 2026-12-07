//
//  RadioScoreCalculator.swift
//  efb-212
//
//  Pure-computation radio technique scorer across four dimensions:
//  brevity, phraseology, readback accuracy, and response latency.
//  Every dimension returns nil when scorable data is insufficient (never 0).
//

import Foundation

nonisolated struct RadioScoreSummary: Codable, Sendable, Equatable {
    let overallScore: Double?
    let brevityScore: Double?
    let phraseologyScore: Double?
    let readbackAccuracyScore: Double?
    let responseLatencyScore: Double?
    let pilotSegmentCount: Int
    let atcSegmentCount: Int
    let totalSegmentCount: Int
}

nonisolated struct RadioScoreCalculator: Sendable {
    static let plausibleReplyWindow: ClosedRange<Double> = 0.0...10.0
    static let readbackSearchWindowSeconds: Double = 15.0
    static let minimumLatencyPairs: Int = 3

    private static let fillerWords: Set<String> = [
        "uh", "um", "like", "so", "yeah", "well", "basically", "actually", "just"
    ]

    private static let readbackOpeners: [String] = [
        "roger", "wilco", "affirm", "cleared", "maintaining", "heading", "squawk", "hold short"
    ]

    private static let standardPhraseologyPatterns: [NSRegularExpression] = {
        let patterns = [
            "\\b[A-Z]?\\d{3,5}[A-Z]?\\b",
            "\\bheading\\s+\\d{3}\\b",
            "\\bflight\\s+level\\b",
            "\\b\\d{1,2},?\\d{3}'?\\s*(feet|ft)?\\b",
            "\\b1[12]\\d\\.\\d{1,2}\\b",
            "\\b(wilco|roger|unable|affirm|negative|say again)\\b",
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    private static let informalPatterns: [NSRegularExpression] = {
        let patterns = [
            "\\bhey\\b",
            "\\bthanks\\b",
            "\\bplease\\b",
            "\\bokay\\b",
            "\\bbye\\b",
            "\\bgonna\\b",
            "\\bwanna\\b",
            "\\bgotta\\b",
            "\\bcan we\\b",
            "\\bcould you\\b",
            "\\bwe're going to\\b",
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    private static let clearanceTokenRegexes: [(label: String, regex: NSRegularExpression)] = {
        let defs: [(String, String)] = [
            ("runway", "\\brunway\\s+(\\d{1,2}[LCR]?)\\b"),
            ("heading", "\\bheading\\s+(\\d{3})\\b"),
            ("squawk", "\\bsquawk\\s+(\\d{4})\\b"),
            ("freq", "\\b(1[12]\\d\\.\\d{1,2})\\b"),
            ("altitude", "\\b(?:maintain|climb\\s+(?:and\\s+)?maintain|descend\\s+(?:and\\s+)?maintain)\\s+(\\d{1,2},?\\d{3}|flight level \\d{3})\\b"),
        ]
        return defs.compactMap { label, pat in
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { return nil }
            return (label, regex)
        }
    }()

    static func fillerCount(in words: [String]) -> Int {
        let punct = CharacterSet.punctuationCharacters.union(.symbols)
        return words.filter { word in
            let cleaned = word.trimmingCharacters(in: punct).lowercased()
            return fillerWords.contains(cleaned)
        }.count
    }

    private func speaker(of segment: TranscriptSegmentRecord) -> SpeakerRole {
        guard let raw = segment.speaker else { return .unknown }
        return SpeakerRole(rawValue: raw) ?? .unknown
    }

    private func scorableSegments(_ segments: [TranscriptSegmentRecord]) -> [TranscriptSegmentRecord] {
        segments.filter { seg in
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !trimmed.hasPrefix("[INTERRUPTION:")
        }
    }

    private func textBearingSegments(_ segments: [TranscriptSegmentRecord], role: SpeakerRole) -> [TranscriptSegmentRecord] {
        scorableSegments(segments).filter { speaker(of: $0) == role }
    }

    func calculateBrevity(segments: [TranscriptSegmentRecord]) -> Double? {
        let pilotSegments = textBearingSegments(segments, role: .pilot)
        guard !pilotSegments.isEmpty else { return nil }

        var totalPenalty = 0.0
        for segment in pilotSegments {
            let words = segment.text.lowercased().split(separator: " ").map(String.init)
            let fillers = Self.fillerCount(in: words)
            totalPenalty += Double(fillers) * 7.0

            let lower = segment.text.lowercased()
            let isReadback = Self.readbackOpeners.contains { lower.contains($0) }
            let expectedMax = isReadback ? 8.0 : 15.0
            let wordCount = Double(words.count)
            if wordCount > expectedMax {
                totalPenalty += (wordCount - expectedMax) * 3.0
            }
        }

        let avgPenalty = totalPenalty / Double(pilotSegments.count)
        return max(0.0, min(100.0, 100.0 - avgPenalty))
    }

    func calculatePhraseology(
        segments: [TranscriptSegmentRecord],
        ownAircraftTail: String? = nil
    ) -> Double? {
        let pilotSegments = textBearingSegments(segments, role: .pilot)
        guard !pilotSegments.isEmpty else { return nil }

        let normalizedTail = ownAircraftTail?
            .uppercased()
            .filter { $0.isLetter || $0.isNumber }
        let tailSuffix = normalizedTail.flatMap { $0.count >= 3 ? String($0.suffix(3)) : nil }

        var scores: [Double] = []
        for segment in pilotSegments {
            var segScore = 50.0
            let text = segment.text
            let range = NSRange(text.startIndex..<text.endIndex, in: text)

            var bonus = 0.0
            for regex in Self.standardPhraseologyPatterns {
                bonus += Double(regex.numberOfMatches(in: text, options: [], range: range)) * 5.0
            }
            segScore += min(bonus, 40.0)

            for regex in Self.informalPatterns {
                segScore -= Double(regex.numberOfMatches(in: text, options: [], range: range)) * 10.0
            }

            if let tail = normalizedTail, !tail.isEmpty {
                let compactUpper = text.uppercased().filter { $0.isLetter || $0.isNumber }
                if compactUpper.contains(tail) || (tailSuffix != nil && compactUpper.contains(tailSuffix!)) {
                    segScore += 10.0
                }
            }

            scores.append(max(0.0, min(100.0, segScore)))
        }

        return scores.reduce(0.0, +) / Double(scores.count)
    }

    private static func extractClearanceTokens(from text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var tokens: [String] = []
        for (label, regex) in clearanceTokenRegexes {
            let matches = regex.matches(in: text, options: [], range: range)
            for match in matches where match.numberOfRanges >= 2 {
                if let swiftRange = Range(match.range(at: 1), in: text) {
                    let normalized = text[swiftRange]
                        .lowercased()
                        .replacingOccurrences(of: ",", with: "")
                    tokens.append("\(label):\(normalized)")
                }
            }
        }
        return tokens
    }

    func calculateReadbackAccuracy(segments: [TranscriptSegmentRecord]) -> Double? {
        let usable = scorableSegments(segments)
        guard usable.count >= 2 else { return nil }

        var pairScores: [Double] = []
        for i in 0..<usable.count {
            let atcSeg = usable[i]
            guard speaker(of: atcSeg) == .atc else { continue }
            let expectedTokens = Self.extractClearanceTokens(from: atcSeg.text)
            guard !expectedTokens.isEmpty else { continue }

            // Pair with nearest subsequent pilot response within readbackSearchWindowSeconds before next ATC turn
            var matchedPilot: TranscriptSegmentRecord?
            for j in (i + 1)..<usable.count {
                let candidate = usable[j]
                let candidateRole = speaker(of: candidate)
                if candidateRole == .atc { break }
                guard candidateRole == .pilot else { continue }
                let gap = candidate.audioStartTime - atcSeg.audioEndTime
                if gap >= -0.5 && gap <= Self.readbackSearchWindowSeconds {
                    matchedPilot = candidate
                    break
                }
                if gap > Self.readbackSearchWindowSeconds { break }
            }

            guard let pilotSeg = matchedPilot else { continue }
            let normalizedReply = pilotSeg.text.lowercased().replacingOccurrences(of: ",", with: "")
            let hitCount = expectedTokens.filter { token in
                let rawValue = token.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                return !rawValue.isEmpty && normalizedReply.contains(rawValue)
            }.count
            pairScores.append((Double(hitCount) / Double(expectedTokens.count)) * 100.0)
        }

        guard !pairScores.isEmpty else { return nil }
        return pairScores.reduce(0.0, +) / Double(pairScores.count)
    }

    func calculateResponseLatency(segments: [TranscriptSegmentRecord]) -> Double? {
        let usable = scorableSegments(segments)
        guard usable.count >= 2 else { return nil }

        var latencies: [Double] = []
        for i in 0..<(usable.count - 1) {
            let atcSeg = usable[i]
            let replySeg = usable[i + 1]
            guard speaker(of: atcSeg) == .atc && speaker(of: replySeg) == .pilot else { continue }
            let latency = replySeg.audioStartTime - atcSeg.audioEndTime
            if Self.plausibleReplyWindow.contains(latency) {
                latencies.append(latency)
            }
        }

        guard latencies.count >= Self.minimumLatencyPairs else { return nil }
        let average = latencies.reduce(0.0, +) / Double(latencies.count)
        if average <= 2.0 {
            return 100.0
        } else if average <= 4.0 {
            return 80.0
        } else if average <= 6.0 {
            return 60.0
        } else {
            return 40.0
        }
    }

    func score(
        segments: [TranscriptSegmentRecord],
        ownAircraftTail: String? = nil
    ) -> RadioScoreSummary {
        let brevity = calculateBrevity(segments: segments)
        let phraseology = calculatePhraseology(segments: segments, ownAircraftTail: ownAircraftTail)
        let readback = calculateReadbackAccuracy(segments: segments)
        let latency = calculateResponseLatency(segments: segments)

        var weightedSum = 0.0
        var totalWeight = 0.0
        if let brevity { weightedSum += brevity * 0.20; totalWeight += 0.20 }
        if let phraseology { weightedSum += phraseology * 0.30; totalWeight += 0.30 }
        if let readback { weightedSum += readback * 0.35; totalWeight += 0.35 }
        if let latency { weightedSum += latency * 0.15; totalWeight += 0.15 }

        let overall: Double? = totalWeight > 0 ? (weightedSum / totalWeight) : nil
        let usable = scorableSegments(segments)
        let pilotCount = usable.filter { speaker(of: $0) == .pilot }.count
        let atcCount = usable.filter { speaker(of: $0) == .atc }.count

        return RadioScoreSummary(
            overallScore: overall,
            brevityScore: brevity,
            phraseologyScore: phraseology,
            readbackAccuracyScore: readback,
            responseLatencyScore: latency,
            pilotSegmentCount: pilotCount,
            atcSegmentCount: atcCount,
            totalSegmentCount: usable.count
        )
    }
}
