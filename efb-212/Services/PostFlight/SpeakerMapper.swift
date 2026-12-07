//
//  SpeakerMapper.swift
//  efb-212
//
//  Aviation speaker role detector (Pilot / ATC / Copilot) and deterministic
//  diarization-to-transcript speaker mapping with collision resolution.
//

import Foundation

nonisolated struct CockpitSpeakerDetector: Sendable {
    private static let requestingWordRegex = try! NSRegularExpression(
        pattern: "\\brequesting\\b",
        options: [.caseInsensitive]
    )
    private static let requestWordRegex = try! NSRegularExpression(
        pattern: "\\brequest\\b",
        options: [.caseInsensitive]
    )
    private static let requestNounPredecessors: Set<String> = [
        "my", "your", "our", "his", "her", "their", "the", "a", "an",
        "this", "that", "any", "no", "on", "per", "for", "upon", "with",
        "regarding", "about", "copy", "have", "got", "received", "confirm", "verify"
    ]
    private static let requestNounFollowers: Set<String> = RadioScoreCalculator.requestNounFollowers

    private static func hasActiveRequestVerb(in lower: String) -> Bool {
        let clauseBoundaries = CharacterSet(charactersIn: ",.;?!")
        let fullNS = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        for match in requestWordRegex.matches(in: lower, options: [], range: fullNS) {
            guard let swiftRange = Range(match.range, in: lower) else { continue }
            let rawBefore = lower[..<swiftRange.lowerBound]
            let beforeStart = rawBefore.rangeOfCharacter(from: clauseBoundaries, options: .backwards)?.upperBound
                ?? rawBefore.startIndex
            let beforeWords = rawBefore[beforeStart...]
                .split { !$0.isLetter && !$0.isNumber }
                .map { String($0) }
            let prevWord = beforeWords.last

            let rawAfter = lower[swiftRange.upperBound...]
            let afterEnd = rawAfter.rangeOfCharacter(from: clauseBoundaries)?.lowerBound
                ?? rawAfter.endIndex
            let afterWords = rawAfter[..<afterEnd]
                .split { !$0.isLetter && !$0.isNumber }
                .map { String($0) }
            let nextWord = afterWords.first

            let precededByNounMarker = prevWord.map { requestNounPredecessors.contains($0) } ?? false
            let followedByNounMarker = nextWord.map { requestNounFollowers.contains($0) } ?? false
            if !precededByNounMarker && !followedByNounMarker {
                return true
            }
        }
        return false
    }

    let confidenceThreshold: Float

    init(confidenceThreshold: Float = 0.45) {
        self.confidenceThreshold = confidenceThreshold
    }

    func detectSpeaker(
        text: String,
        audioLevels: [Float] = [],
        audioStartTime: TimeInterval = 0,
        audioEndTime: TimeInterval = 0
    ) -> SpeakerRole {
        _ = (audioStartTime, audioEndTime)
        let lower = text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()

        var atcScore: Float = 0
        var pilotScore: Float = 0
        var copilotScore: Float = 0

        let atcPatterns: [(String, Float)] = [
            ("cleared for", 0.9),
            ("cleared to", 0.85),
            ("cleared the", 0.85),
            ("maintain ", 0.7),
            ("climb and maintain", 0.9),
            ("descend and maintain", 0.9),
            ("turn left heading", 0.9),
            ("turn right heading", 0.9),
            ("fly heading", 0.85),
            ("contact ", 0.6),
            ("contact tower", 0.85),
            ("contact approach", 0.85),
            ("contact departure", 0.85),
            ("contact center", 0.85),
            ("radar contact", 0.9),
            ("radar service terminated", 0.9),
            ("squawk ", 0.75),
            ("ident", 0.6),
            ("say altitude", 0.85),
            ("say heading", 0.85),
            ("report ", 0.6),
            ("traffic ", 0.65),
            ("caution ", 0.7),
            ("wind ", 0.5),
            ("altimeter ", 0.7),
            ("expect ", 0.65),
            ("hold short", 0.7),
            ("taxi to", 0.7),
            ("cross runway", 0.8),
            ("line up and wait", 0.9),
            ("frequency change approved", 0.9),
        ]
        let hasClimbDescendMaintain = lower.contains("climb and maintain") || lower.contains("descend and maintain")
        let hasSpecificContact = lower.contains("contact tower")
            || lower.contains("contact approach")
            || lower.contains("contact departure")
            || lower.contains("contact center")
            || lower.contains("radar contact")
        for (pattern, weight) in atcPatterns where lower.contains(pattern) {
            if pattern == "maintain " && hasClimbDescendMaintain { continue }
            if pattern == "contact " && hasSpecificContact { continue }
            atcScore += weight
        }

        let pilotPatterns: [(String, Float)] = [
            ("roger", 0.7),
            ("wilco", 0.8),
            ("unable", 0.7),
            ("affirm", 0.65),
            ("negative", 0.5),
            ("cannot", 0.55),
            ("can't", 0.55),
            ("will not", 0.55),
            ("won't", 0.55),
            ("with you", 0.8),
            ("looking for", 0.6),
            ("we have", 0.5),
            ("we're ", 0.5),
            ("checking in", 0.75),
            ("ready for", 0.6),
            ("ready to", 0.6),
            ("say again", 0.55),
            ("read back", 0.6),
            ("holding short", 0.65),
            ("inbound", 0.55),
            ("turning final", 0.65),
            ("downwind", 0.6),
        ]
        for (pattern, weight) in pilotPatterns where lower.contains(pattern) {
            pilotScore += weight
        }
        let fullLowerNS = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        if Self.requestingWordRegex.firstMatch(in: lower, options: [], range: fullLowerNS) != nil {
            pilotScore += 0.75
        } else if Self.hasActiveRequestVerb(in: lower) {
            pilotScore += 0.7
        }
        // Pilot readbacks often start with a standard acknowledgment and repeat ATC clearance words.
        let trimmedLower = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPilotAckOpener = trimmedLower.range(
            of: "^(?:roger|wilco|affirm|unable|negative|cannot|can't|will\\s+not|won't|requesting|request(?!\\s+(?:\(RadioScoreCalculator.requestNounFollowerPattern))\\b))\\b",
            options: .regularExpression
        ) != nil
        if hasPilotAckOpener {
            pilotScore += 0.5
            // Pilot readbacks echo ATC clearance phrases verbatim; attenuate echoed ATC weight cleanly.
            atcScore *= 0.25
        }

        let copilotPatterns: [(String, Float)] = [
            ("v1", 0.7),
            ("rotate", 0.7),
            ("positive rate", 0.8),
            ("gear up", 0.7),
            ("gear down", 0.7),
            ("airspeed alive", 0.8),
            ("hundred above", 0.8),
            ("minimums", 0.8),
            ("checklist complete", 0.8),
        ]
        for (pattern, weight) in copilotPatterns where lower.contains(pattern) {
            copilotScore += weight
        }

        var textPilot = pilotScore
        var textATC = atcScore
        var textCopilot = copilotScore
        var textOther: Float = 0

        if !audioLevels.isEmpty {
            let avg = audioLevels.reduce(0, +) / Float(audioLevels.count)
            if avg >= 0.005 && avg <= 0.08 {
                textATC = textATC * 0.7 + 0.3 * 0.6
                textPilot *= 0.7
                textCopilot *= 0.7
            } else if avg > 0.08 {
                textPilot = textPilot * 0.7 + 0.3 * 0.6
                textATC *= 0.7
                textCopilot *= 0.7
            } else {
                textOther += 0.1
            }
        }

        let candidates: [(SpeakerRole, Float)] = [
            (.pilot, textPilot),
            (.atc, textATC),
            (.copilot, textCopilot),
            (.other, textOther),
        ]
        let sorted = candidates.sorted { $0.1 > $1.1 }
        guard let best = sorted.first, best.1 >= confidenceThreshold else {
            return .unknown
        }
        if sorted.count > 1 && abs(sorted[0].1 - sorted[1].1) < 0.05 {
            return .unknown
        }
        return best.0
    }
}

nonisolated struct SpeakerMapper: Sendable {
    private let detector: CockpitSpeakerDetector

    init(detector: CockpitSpeakerDetector = CockpitSpeakerDetector()) {
        self.detector = detector
    }

    /// Compute the union duration of one speaker's diarization intervals clipped to [windowStart, windowEnd]
    /// so overlapping diarization segments for the same speaker are never double-counted.
    private static func clippedUnionDuration(
        intervals: [(start: Double, end: Double)],
        within windowStart: Double,
        and windowEnd: Double
    ) -> Double {
        guard windowEnd > windowStart else { return 0 }
        let clipped = intervals.compactMap { interval -> (start: Double, end: Double)? in
            let s = max(windowStart, interval.start)
            let e = min(windowEnd, interval.end)
            return e > s ? (s, e) : nil
        }
        guard !clipped.isEmpty else { return 0 }

        let sorted = clipped.sorted { lhs, rhs in
            lhs.start == rhs.start ? lhs.end < rhs.end : lhs.start < rhs.start
        }
        var total = 0.0
        var curStart = sorted[0].start
        var curEnd = sorted[0].end
        for interval in sorted.dropFirst() {
            if interval.start <= curEnd {
                curEnd = max(curEnd, interval.end)
            } else {
                total += curEnd - curStart
                curStart = interval.start
                curEnd = interval.end
            }
        }
        total += curEnd - curStart
        return total
    }

    private static func intervalsGroupedBySpeaker(
        from diarizationSegments: [DiarizationSegment]
    ) -> [Int: [(start: Double, end: Double)]] {
        var grouped: [Int: [(start: Double, end: Double)]] = [:]
        for diar in diarizationSegments {
            grouped[diar.speakerID, default: []].append((start: diar.startTime, end: diar.endTime))
        }
        return grouped
    }

    /// Select the single primary overlap winner for `segment` (ties broken deterministically by lowest speakerID).
    private static func primarySpeakerID(
        for segment: TranscriptSegmentRecord,
        intervalsBySpeaker: [Int: [(start: Double, end: Double)]]
    ) -> Int? {
        var bestSpeakerID: Int?
        var bestOverlap = 0.0
        for (speakerID, intervals) in intervalsBySpeaker {
            let unionDuration = clippedUnionDuration(
                intervals: intervals,
                within: segment.audioStartTime,
                and: segment.audioEndTime
            )
            guard unionDuration > 0 else { continue }
            if unionDuration > bestOverlap || (unionDuration == bestOverlap && (bestSpeakerID == nil || speakerID < bestSpeakerID!)) {
                bestOverlap = unionDuration
                bestSpeakerID = speakerID
            }
        }
        return bestSpeakerID
    }

    /// Deterministically map numeric diarization speaker IDs onto domain SpeakerRole values.
    /// Role evidence is gathered strictly from each transcript's primary overlap winner so
    /// evidence gathering and final role application always agree.
    func mapSpeakers(
        diarizationSegments: [DiarizationSegment],
        transcriptSegments: [TranscriptSegmentRecord]
    ) -> [Int: SpeakerRole] {
        let intervalsBySpeaker = Self.intervalsGroupedBySpeaker(from: diarizationSegments)
        var speakerTexts: [Int: [String]] = [:]
        var speakerTextLengths: [Int: Int] = [:]

        for speakerID in intervalsBySpeaker.keys {
            speakerTexts[speakerID] = []
            speakerTextLengths[speakerID] = 0
        }

        let usableTranscripts = transcriptSegments.filter {
            let trimmed = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !$0.text.hasPrefix("[INTERRUPTION:")
        }

        for ts in usableTranscripts {
            if let winner = Self.primarySpeakerID(for: ts, intervalsBySpeaker: intervalsBySpeaker) {
                speakerTexts[winner, default: []].append(ts.text)
            }
        }

        var rawMapping: [Int: SpeakerRole] = [:]
        for (speakerID, texts) in speakerTexts {
            let combined = texts.joined(separator: " ")
            speakerTextLengths[speakerID] = combined.count
            if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rawMapping[speakerID] = .unknown
            } else {
                rawMapping[speakerID] = detector.detectSpeaker(text: combined)
            }
        }

        var finalMapping: [Int: SpeakerRole] = [:]
        var roleWinners: [SpeakerRole: (speakerID: Int, textLength: Int)] = [:]

        for (speakerID, role) in rawMapping.sorted(by: { $0.key < $1.key }) {
            guard role != .unknown && role != .other else {
                finalMapping[speakerID] = role
                continue
            }
            let textLength = speakerTextLengths[speakerID] ?? 0
            if let existing = roleWinners[role] {
                if textLength > existing.textLength {
                    finalMapping[existing.speakerID] = .unknown
                    roleWinners[role] = (speakerID: speakerID, textLength: textLength)
                    finalMapping[speakerID] = role
                } else {
                    finalMapping[speakerID] = .unknown
                }
            } else {
                roleWinners[role] = (speakerID: speakerID, textLength: textLength)
                finalMapping[speakerID] = role
            }
        }

        return finalMapping
    }

    enum NormalizedCallsign: Hashable, Sendable {
        case gaFull(String)
        case gaType(String)
        case airline(String, String)
    }

    private static let usTailCallsignRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\bn(?=[1-9][0-9a-z]{0,4}\\b)([1-9][0-9]{0,4}[a-z]{0,2})\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let novemberCallsignRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\bnovember\\s+n?(?=[1-9][0-9a-z]{0,4}\\b)([1-9][0-9]{0,4}[a-z]{0,2})\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let spokenTypeCallsignRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:skyhawk|cessna|cherokee|piper|cirrus|bonanza|baron|mooney|beechcraft)\\s+(n)?(?=[0-9a-z]{2,5}\\b)([0-9][0-9]{0,4}[a-z]{0,2})\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let airlineCallsignRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(united|delta|american|southwest|alaska|jetblue|skywest|speedbird|cactus|brickyard)\\s+(\\d{1,4}[a-z]?)\\b(?!\\.\\d)",
            options: [.caseInsensitive]
        )
    }()

    static func extractNormalizedCallsigns(in text: String) -> Set<NormalizedCallsign> {
        let lower = text.lowercased()
        let fullNS = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        var result = Set<NormalizedCallsign>()

        for match in usTailCallsignRegex.matches(in: lower, options: [], range: fullNS) {
            if let r = Range(match.range(at: 1), in: lower) {
                result.insert(.gaFull(String(lower[r])))
            }
        }
        for match in novemberCallsignRegex.matches(in: lower, options: [], range: fullNS) {
            if let r = Range(match.range(at: 1), in: lower) {
                result.insert(.gaFull(String(lower[r])))
            }
        }
        for match in spokenTypeCallsignRegex.matches(in: lower, options: [], range: fullNS) {
            if let r = Range(match.range(at: 2), in: lower) {
                let tail = String(lower[r])
                if Range(match.range(at: 1), in: lower) != nil {
                    result.insert(.gaFull(tail))
                } else {
                    result.insert(.gaType(tail))
                }
            }
        }
        for match in airlineCallsignRegex.matches(in: lower, options: [], range: fullNS) {
            if let carrierRange = Range(match.range(at: 1), in: lower),
               let numRange = Range(match.range(at: 2), in: lower) {
                result.insert(.airline(String(lower[carrierRange]), String(lower[numRange])))
            }
        }
        return result
    }

    /// Replace recognized aircraft callsign spans with spaces of equal character length so
    /// digits inside airline flight numbers or tail numbers cannot satisfy altitude/heading checks.
    static func maskingCallsigns(in text: String) -> String {
        let fullNS = NSRange(text.startIndex..<text.endIndex, in: text)
        var ranges: [Range<String.Index>] = []
        for regex in [usTailCallsignRegex, novemberCallsignRegex, spokenTypeCallsignRegex, airlineCallsignRegex] {
            for match in regex.matches(in: text, options: [], range: fullNS) {
                if let r = Range(match.range, in: text) {
                    ranges.append(r)
                }
            }
        }
        guard !ranges.isEmpty else { return text }

        let sorted = ranges.sorted { lhs, rhs in
            lhs.lowerBound == rhs.lowerBound ? lhs.upperBound < rhs.upperBound : lhs.lowerBound < rhs.lowerBound
        }
        var merged: [Range<String.Index>] = []
        for r in sorted {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }

        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        for r in merged {
            if cursor < r.lowerBound {
                result.append(contentsOf: text[cursor..<r.lowerBound])
            }
            let spanLen = text.distance(from: r.lowerBound, to: r.upperBound)
            result.append(String(repeating: " ", count: spanLen))
            cursor = r.upperBound
        }
        if cursor < text.endIndex {
            result.append(contentsOf: text[cursor..<text.endIndex])
        }
        return result
    }

    static func callsignsCompatible(_ lhs: NormalizedCallsign, _ rhs: NormalizedCallsign) -> Bool {
        switch (lhs, rhs) {
        case (.gaFull(let a), .gaFull(let b)):
            return a == b
        case (.gaFull(let full), .gaType(let typeSuffix)), (.gaType(let typeSuffix), .gaFull(let full)):
            if full == typeSuffix { return true }
            return typeSuffix.count >= 2 && typeSuffix.count <= 3 && full.count > typeSuffix.count && full.hasSuffix(typeSuffix)
        case (.gaType(let a), .gaType(let b)):
            if a == b { return true }
            let shorter = a.count <= b.count ? a : b
            let longer = a.count <= b.count ? b : a
            return shorter.count >= 2 && shorter.count <= 3 && longer.count > shorter.count && longer.hasSuffix(shorter)
        case (.airline(let c1, let n1), .airline(let c2, let n2)):
            return c1 == c2 && n1 == n2
        default:
            return false
        }
    }

    static func hasConflictingExplicitCallsigns(atcText: String, replyText: String) -> Bool {
        let atcCallsigns = extractNormalizedCallsigns(in: atcText)
        let replyCallsigns = extractNormalizedCallsigns(in: replyText)
        guard !atcCallsigns.isEmpty, !replyCallsigns.isEmpty else {
            return false
        }
        return !atcCallsigns.contains { atcCS in
            replyCallsigns.contains { replyCS in callsignsCompatible(atcCS, replyCS) }
        }
    }

    private static func isLikelyVerbatimReadback(
        _ segment: TranscriptSegmentRecord,
        following previous: TranscriptSegmentRecord
    ) -> Bool {
        let gap = segment.audioStartTime - previous.audioEndTime
        guard gap >= -0.5, gap <= RadioScoreCalculator.readbackSearchWindowSeconds else {
            return false
        }
        if hasConflictingExplicitCallsigns(atcText: previous.text, replyText: segment.text) {
            return false
        }
        let lower = segment.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let markerRange = lower.range(of: "\\b(?:correction|disregard)\\b", options: .regularExpression) {
            let beforeMarker = String(lower[..<markerRange.lowerBound])
            if RadioScoreCalculator.detectMentionedClearanceKinds(in: beforeMarker).isEmpty {
                return false
            }
        }
        let atcAdvisoryMarkers = [
            "radar contact", "radar service terminated", "traffic ", "wind ",
            "altimeter ", "caution ", "say altitude", "say heading", "frequency change approved"
        ]
        if atcAdvisoryMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        let prevTokens = RadioScoreCalculator.extractClearanceTokens(from: previous.text)
        guard !prevTokens.isEmpty else {
            return false
        }
        let prevKinds = Set(prevTokens.map(\.kind))
        let curKinds = RadioScoreCalculator.detectMentionedClearanceKinds(in: segment.text)
        if !curKinds.isEmpty {
            return curKinds.isSubset(of: prevKinds)
        }
        return prevTokens.contains(where: { RadioScoreCalculator.matchesReadback($0, inRawReply: segment.text) })
    }

    /// Annotate transcript segments with resolved speaker roles using the same primary overlap winner
    /// as role mapping, or direct text classification on fallback / non-overlapping segments.
    func applySpeakerMapping(
        segments: [TranscriptSegmentRecord],
        diarization: DiarizationResult
    ) -> [TranscriptSegmentRecord] {
        let canUseDiarization = !diarization.usedFallback && !diarization.segments.isEmpty
        let intervalsBySpeaker = canUseDiarization
            ? Self.intervalsGroupedBySpeaker(from: diarization.segments)
            : [:]
        let speakerMap = canUseDiarization
            ? mapSpeakers(diarizationSegments: diarization.segments, transcriptSegments: segments)
            : [:]

        var mapped: [TranscriptSegmentRecord] = []
        mapped.reserveCapacity(segments.count)
        var pendingATCSegment: TranscriptSegmentRecord?

        for seg in segments {
            var matchedDiarizationRole: SpeakerRole?
            if canUseDiarization,
               let bestSpeakerID = Self.primarySpeakerID(for: seg, intervalsBySpeaker: intervalsBySpeaker),
               let role = speakerMap[bestSpeakerID] {
                matchedDiarizationRole = role
            }
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var assignedRole: SpeakerRole
            if let matchedDiarizationRole {
                assignedRole = matchedDiarizationRole
                if !trimmed.isEmpty {
                    if assignedRole == .atc {
                        pendingATCSegment = seg
                    } else if (assignedRole == .pilot || assignedRole == .unknown),
                              let pending = pendingATCSegment,
                              Self.hasConflictingExplicitCallsigns(atcText: pending.text, replyText: seg.text) {
                        // Unrelated pilot/unknown turn leaves pending ATC clearance active for the addressed aircraft
                    } else {
                        pendingATCSegment = nil
                    }
                }
            } else if !trimmed.isEmpty {
                assignedRole = detector.detectSpeaker(text: seg.text)
                if (assignedRole == .atc || assignedRole == .unknown),
                   let pending = pendingATCSegment,
                   Self.isLikelyVerbatimReadback(seg, following: pending) {
                    assignedRole = .pilot
                    pendingATCSegment = nil
                } else if assignedRole == .atc {
                    pendingATCSegment = seg
                } else if (assignedRole == .pilot || assignedRole == .unknown),
                          let pending = pendingATCSegment,
                          Self.hasConflictingExplicitCallsigns(atcText: pending.text, replyText: seg.text) {
                    // Keep pending ATC clearance open across an explicitly unrelated aircraft's turn
                } else {
                    pendingATCSegment = nil
                }
            } else {
                assignedRole = .unknown
            }

            mapped.append(TranscriptSegmentRecord(
                id: seg.id,
                flightID: seg.flightID,
                timestamp: seg.timestamp,
                text: seg.text,
                confidence: seg.confidence,
                audioStartTime: seg.audioStartTime,
                audioEndTime: seg.audioEndTime,
                flightPhase: seg.flightPhase,
                speaker: assignedRole.rawValue
            ))
        }
        return mapped
    }
}
