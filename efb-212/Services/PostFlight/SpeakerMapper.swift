//
//  SpeakerMapper.swift
//  efb-212
//
//  Aviation speaker role detector (Pilot / ATC / Copilot) and deterministic
//  diarization-to-transcript speaker mapping with collision resolution.
//

import Foundation

nonisolated struct CockpitSpeakerDetector: Sendable {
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
        let lower = text.lowercased()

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
        for (pattern, weight) in atcPatterns where lower.contains(pattern) {
            atcScore += weight
        }

        let pilotPatterns: [(String, Float)] = [
            ("roger", 0.7),
            ("wilco", 0.8),
            ("unable", 0.7),
            ("affirm", 0.65),
            ("negative", 0.5),
            ("request", 0.7),
            ("requesting", 0.75),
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
        // Pilot readbacks often start with a standard acknowledgment and repeat ATC clearance words.
        let trimmedLower = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedLower.hasPrefix("roger")
            || trimmedLower.hasPrefix("wilco")
            || trimmedLower.hasPrefix("affirm")
            || trimmedLower.hasPrefix("unable") {
            pilotScore += 0.5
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

    /// Deterministically map numeric diarization speaker IDs onto domain SpeakerRole values.
    /// Role collisions pick the speaker with the most text (tie broken cleanly by lowest speakerID).
    func mapSpeakers(
        diarizationSegments: [DiarizationSegment],
        transcriptSegments: [TranscriptSegmentRecord]
    ) -> [Int: SpeakerRole] {
        let speakerIDs = Set(diarizationSegments.map(\.speakerID))
        var speakerTexts: [Int: [String]] = [:]
        var speakerTextLengths: [Int: Int] = [:]

        for speakerID in speakerIDs {
            speakerTexts[speakerID] = []
            speakerTextLengths[speakerID] = 0
        }

        let usableTranscripts = transcriptSegments.filter {
            let trimmed = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !$0.text.hasPrefix("[INTERRUPTION:")
        }

        var seenBySpeaker: [Int: Set<UUID>] = [:]
        for diar in diarizationSegments {
            let matching = usableTranscripts.filter { ts in
                ts.audioStartTime < diar.endTime && ts.audioEndTime > diar.startTime
            }
            for ts in matching {
                if seenBySpeaker[diar.speakerID, default: []].insert(ts.id).inserted {
                    speakerTexts[diar.speakerID, default: []].append(ts.text)
                }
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

    /// Annotate transcript segments with resolved speaker roles using diarization overlap when present
    /// or direct text classification on fallback.
    func applySpeakerMapping(
        segments: [TranscriptSegmentRecord],
        diarization: DiarizationResult
    ) -> [TranscriptSegmentRecord] {
        let canUseDiarization = !diarization.usedFallback && !diarization.segments.isEmpty
        let speakerMap = canUseDiarization
            ? mapSpeakers(diarizationSegments: diarization.segments, transcriptSegments: segments)
            : [:]

        return segments.map { seg in
            var matchedDiarizationRole: SpeakerRole?
            if canUseDiarization {
                var overlapBySpeaker: [Int: Double] = [:]
                for diar in diarization.segments {
                    let overlap = min(seg.audioEndTime, diar.endTime) - max(seg.audioStartTime, diar.startTime)
                    if overlap > 0 {
                        overlapBySpeaker[diar.speakerID, default: 0] += overlap
                    }
                }
                var bestOverlap: Double = 0
                var bestSpeakerID: Int?
                for (speakerID, totalOverlap) in overlapBySpeaker {
                    if totalOverlap > bestOverlap || (totalOverlap == bestOverlap && (bestSpeakerID == nil || speakerID < bestSpeakerID!)) {
                        bestOverlap = totalOverlap
                        bestSpeakerID = speakerID
                    }
                }
                if let bestSpeakerID, let role = speakerMap[bestSpeakerID] {
                    matchedDiarizationRole = role
                }
            }
            let assignedRole: SpeakerRole
            if let matchedDiarizationRole {
                assignedRole = matchedDiarizationRole
            } else if !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                assignedRole = detector.detectSpeaker(text: seg.text)
            } else {
                assignedRole = .unknown
            }
            return TranscriptSegmentRecord(
                id: seg.id,
                flightID: seg.flightID,
                timestamp: seg.timestamp,
                text: seg.text,
                confidence: seg.confidence,
                audioStartTime: seg.audioStartTime,
                audioEndTime: seg.audioEndTime,
                flightPhase: seg.flightPhase,
                speaker: assignedRole.rawValue
            )
        }
    }
}
