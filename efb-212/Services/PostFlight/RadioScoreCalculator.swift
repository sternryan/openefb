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
    static let requestNounFollowers: Set<String> = [
        "is", "was", "approved", "denied", "unable", "received", "copied"
    ]
    static let requestNounFollowerPattern = "is|was|approved|denied|unable|received|copied"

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
            "\\b(wilco|roger|unable|affirm|negative|say again)\\b",
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    private static let candidateFrequencyRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "(?<![0-9a-z.])(\\d{3}\\.\\d{1,3})(?:\\s*mhz)?(?![0-9a-z]|\\.\\d)", options: [.caseInsensitive])
    }()

    private static let runwayDesignatorPattern = "(\\d{1,2}(?:\\s*(?:[lcr](?![0-9a-z])|(?:left|right|center|centre)(?![0-9a-z])))?)"

    private static let atcRunwayRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(hold\\s+short(?:\\s+of)?|cross|line\\s+up\\s+and\\s+wait|cleared\\s+(?:for\\s+takeoff|to\\s+land))(?:\\s*,\\s*|\\s+)runway\\s+\(runwayDesignatorPattern)(?![0-9a-z]|\\.\\d)|runway\\s+\(runwayDesignatorPattern)(?![0-9a-z]|\\.\\d)(?:(?:\\s*,\\s*(?:wind\\b[^,.;]*,\\s*)?|\\s+)(cleared\\s+(?:for\\s+takeoff|to\\s+land)|line\\s+up\\s+and\\s+wait|hold\\s+short|cross)\\b(?!\\s+(?:of\\s+)?(?:runway|rwy)\\s+\\d))?)",
            options: [.caseInsensitive]
        )
    }()

    private static let pilotRunwayRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(hold(?:ing)?\\s+short(?:\\s+of)?|cross(?:ing)?|line\\s+up\\s+and\\s+wait|cleared\\s+(?:for\\s+takeoff|to\\s+land))(?:\\s*,\\s*(?:runway|rwy)\\s+|\\s+(?:(?:runway|rwy)\\s+)?)\(runwayDesignatorPattern)(?![0-9a-z]|\\.\\d)|(?:runway|rwy)\\s+\(runwayDesignatorPattern)(?![0-9a-z]|\\.\\d)(?:(?:\\s*,\\s*(?:wind\\b[^,.;]*,\\s*)?|\\s+)(cleared\\s+(?:for\\s+takeoff|to\\s+land)|line\\s+up\\s+and\\s+wait|hold(?:ing)?\\s+short|cross(?:ing)?)\\b(?!\\s+(?:of\\s+)?(?:runway|rwy)\\s+\\d))?)",
            options: [.caseInsensitive]
        )
    }()

    private static let refusalPhraseRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(?:won['’]t|will\\s+not|cannot|can['’]t|couldn['’]t|could\\s+not|wouldn['’]t|would\\s+not|may\\s+not|might\\s+not|not\\s+going\\s+to)\\s+be\\s+able|unable|cannot|can['’]t|not\\s+able|negative|refuse|refusing|do\\s+not|don['’]t|will\\s+not|won['’]t|not\\s+(?:crossing|holding|taking|landing|climbing|descending|maintaining|turning|flying|squawking|cleared))\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let prohibitionPhraseRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:do\\s+not|don['\u{2019}]t|not\\s+cleared(?:\\s+to|\\s+for)?|unable\\s+to\\s+approve|cancel(?:led|ed)?)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let bareRefusalOpenerRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^\\s*(?:(?:roger|wilco)\\s+)?(?:unable|negative|cannot|can['\u{2019}]t|not\\s+able)\\s*$",
            options: [.caseInsensitive]
        )
    }()

    private static let refusalContrastPivotRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:but|however|instead|request(?:ing)?)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let refusalCorrectionResetRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:but|however|instead|request(?:ing)?|affirmative|wilco|roger)\\b|(?<!\\bnot\\s)(?<!\\bwe\\s)(?<!\\bi\\s)(?<!\\byou\\s)\\bable\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let queryCorrectionResetRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:but|however|instead|affirmative|wilco|roger|disregard)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let commaTrailingConfirmationQuestionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: ",\\s*(?:(?:is\\s+(?:that|this|it)\\s+)?(?:correct|right|affirmative)|confirm(?:ed)?|verify|correct|right|say\\s+again)\\s*\\?\\s*$",
            options: [.caseInsensitive]
        )
    }()

    private static let nonHeadingUnitPattern = "(?:knots|kts|kt|mach|miles|nm|minutes|min|seconds|sec)"
    private static let nonAltitudeUnitPattern = "(?:knots|kts|kt|degrees|deg|mach|miles|nm|minutes|min|seconds|sec)"

    private static let commaTrailingRefusalRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^\\s*,\\s*(?:is\\s+)?(?:unable|negative|not\\s+able|cannot|can['\u{2019}]t)\\s*(?:$|[.;!?]|,)",
            options: [.caseInsensitive]
        )
    }()

    private static let inlineTrailingRefusalRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^\\s+(?:is\\s+)?(?:unable|negative|not\\s+able|cannot|can['\u{2019}]t)\\s*(?:$|[,.;!?])",
            options: [.caseInsensitive]
        )
    }()

    private static let trailingNegationWordRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:not|no)\\s+$", options: [.caseInsensitive])
    }()

    private static let correctionMarkerRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:correction|disregard)\\b", options: [.caseInsensitive])
    }()

    private static let runwayActionKeywordRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:hold(?:ing)?\\s+short|cross(?:ing)?|line\\s+up\\s+and\\s+wait|cleared\\s+(?:for\\s+takeoff|to\\s+land))\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let coordinatedAlternativeOpenerRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^\\s*(?:or|nor)\\b", options: [.caseInsensitive])
    }()

    private static let compoundRequestOpenerRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^\\s*(?:(?:roger|wilco)\\s+)?(?:(?:(?:[a-z]+\\s+)?[a-z]{0,2}\\d[a-z0-9-]{0,6})\\s+)?(?:requesting|request(?!\\s+(?:\(requestNounFollowerPattern))\\b)|(?:can|could|may|should)\\s+(?:we|i)|(?:are|were)\\s+we|(?:am|was)\\s+i)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let imperativeInstructionOpenerRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^\\s*(?:contact|monitor|cleared\\s+(?:for|to)|hold\\s+short|line\\s+up\\s+and\\s+wait|cross\\s+(?:runway|rwy)|squawk|maintain|climb|descend|fly|turn|expect|proceed|advise|report)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let requestOrQueryPrefixRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:requesting|request(?!\\s+(?:\(requestNounFollowerPattern))\\b)|can\\s+(?:we|i|you)|could\\s+(?:we|i|you)|may\\s+(?:we|i)|are\\s+(?:we|you)|am\\s+i|were\\s+we|was\\s+i|will\\s+you|would\\s+you|is\\s+that|do\\s+you\\s+(?:want|have|copy|accept)|should\\s+(?:we|i)|confirm|verify|say\\s+again)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let bareRunwayPostCorrectionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^(\\s*,?\\s*)(?:(?:runway|rwy)\\s+)?\(runwayDesignatorPattern)(?![0-9a-z]|\\.\\d|\\s*(?:\(nonAltitudeUnitPattern)|feet|ft|msl)\\b)",
            options: [.caseInsensitive]
        )
    }()

    private static let bareFlightLevelPostCorrectionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^(\\s*,?\\s*)(?:flight\\s+level|fl)\\s*(\\d{3})(?![0-9a-z]|\\.\\d|\\s*(?:\(nonAltitudeUnitPattern)|feet|ft|msl)\\b)",
            options: [.caseInsensitive]
        )
    }()

    private static let bareNumericPostCorrectionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^(\\s*,?\\s*)(\\d{3,5})(?![0-9a-z]|\\.\\d|\\s*\(nonHeadingUnitPattern)\\b)",
            options: [.caseInsensitive]
        )
    }()

    private static let postNumericAngleUnitRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^\\s*(?:degrees|deg)\\b", options: [.caseInsensitive])
    }()

    private static let postNumericAltitudeUnitRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^\\s*(?:feet|ft|msl)\\b", options: [.caseInsensitive])
    }()

    private static let clauseSquawkHintRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:squawk|squawking|transponder)\\s+\\d{4}\\b", options: [.caseInsensitive])
    }()

    private static let clauseHeadingHintRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(?:turn\\s+)?(left|right)\\s+)?(?:heading|hdg|fly)\\s+\\d{3}\\b|\\bturn\\s+(left|right)\\s+\\d{3}\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let clauseFlightLevelHintRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(climb|descend)(?:ing)?\\s+(?:(?:and\\s+)?maintain(?:ing)?\\s+|to\\s+)?)?(?:flight\\s+level|fl)\\s*\\d{3}\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let clauseAltitudeHintRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(climb|descend)(?:ing)?(?:\\s+(?:(?:and\\s+)?maintain(?:ing)?|to))?|maintain(?:ing)?|altitude)\\s+\\d{3,5}(?!\\s*\(nonAltitudeUnitPattern)\\b)(?![0-9a-z]|\\.\\d)|\\b\\d{3,5}\\s*(?:feet|ft|msl)\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let anyAltitudeMentionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?:\\b(?:(?:maintain(?:ing)?|climb(?:ing)?|descend(?:ing)?)\\s+(?:(?:and\\s+)?maintain(?:ing)?\\s+)?(?:to\\s+)?)?(?:flight\\s+level|fl)\\s*\\d{3}(?![0-9a-z]|\\.\\d)|\\b(?:maintain|maintaining|climb(?:ing)?|descend(?:ing)?|altitude)\\s+(?:to\\s+)?(?:(?:and\\s+)?maintain(?:ing)?\\s+)?\\d{3,5}(?![0-9a-z]|\\.\\d|\\s*\(nonAltitudeUnitPattern)\\b)|(?<![0-9a-z.])\\d{3,5}\\s*(?:feet|ft|msl)\\b|(?<!\\bsquawk\\s)(?<!\\bsquawking\\s)(?<!\\btransponder\\s)(?<!\\bheading\\s)(?<!\\bhdg\\s)(?<!\\bfly\\s)(?<!\\bturn\\s)(?<!\\bleft\\s)(?<!\\bright\\s)(?<!\\brunway\\s)(?<!\\brwy\\s)(?<!\\baltimeter\\s)(?<!\\bspeed\\s)(?<!\\bairspeed\\s)(?<!\\bflight\\slevel\\s)(?<!\\bfl\\s)(?<![0-9a-z.])\\d{3,5}(?![0-9a-z]|\\.\\d|\\s*\(nonAltitudeUnitPattern)\\b))",
            options: [.caseInsensitive]
        )
    }()

    private static let clauseVerticalDirectionWordRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(climb|descend)(?:ing)?\\b", options: [.caseInsensitive])
    }()

    private static let altitudeClauseResetPivotRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:and|then|correction|disregard|maintain(?:ing)?)\\b", options: [.caseInsensitive])
    }()

    private static let anySquawkMentionRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:squawk|squawking|transponder)\\s+\\d{4}(?![0-9a-z]|\\.\\d)", options: [.caseInsensitive])
    }()

    static func normalizeRunwayAction(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lower = raw
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if lower.hasPrefix("hold") { return "hold_short" }
        if lower.hasPrefix("cross") { return "cross" }
        if lower.hasPrefix("line up") { return "line_up_and_wait" }
        if lower.contains("takeoff") { return "takeoff" }
        if lower.contains("land") { return "land" }
        return nil
    }

    private static let atcHeadingRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:(?:turn\\s+)?(left|right)\\s+)?heading\\s+(\\d{3})(?![0-9a-z]|\\.\\d)", options: [.caseInsensitive])
    }()

    private static let pilotHeadingRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b(?:(?:turn\\s+)?(left|right)\\s+(?:heading|hdg)\\s+|(?:turn\\s+)(left|right)\\s+|(?:heading|hdg|fly)\\s+)(\\d{3})(?![0-9a-z]|\\.\\d)", options: [.caseInsensitive])
    }()

    static func normalizeRunwayDesignator(_ raw: String) -> String {
        let collapsed = raw
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var numberPart = collapsed
        var side = ""
        if collapsed.hasSuffix(" left") {
            numberPart = String(collapsed.dropLast(" left".count))
            side = "l"
        } else if collapsed.hasSuffix(" right") {
            numberPart = String(collapsed.dropLast(" right".count))
            side = "r"
        } else if collapsed.hasSuffix(" center") {
            numberPart = String(collapsed.dropLast(" center".count))
            side = "c"
        } else if collapsed.hasSuffix(" centre") {
            numberPart = String(collapsed.dropLast(" centre".count))
            side = "c"
        } else if collapsed.hasSuffix(" l") {
            numberPart = String(collapsed.dropLast(" l".count))
            side = "l"
        } else if collapsed.hasSuffix(" r") {
            numberPart = String(collapsed.dropLast(" r".count))
            side = "r"
        } else if collapsed.hasSuffix(" c") {
            numberPart = String(collapsed.dropLast(" c".count))
            side = "c"
        } else if collapsed.count > 1,
                  let lastChar = collapsed.last,
                  lastChar == "l" || lastChar == "r" || lastChar == "c" {
            let prefix = String(collapsed.dropLast())
            if prefix.allSatisfy(\.isNumber) {
                numberPart = prefix
                side = String(lastChar)
            }
        }
        let trimmedNum = numberPart.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNum.isEmpty, trimmedNum.allSatisfy(\.isNumber), let canonicalNum = Int(trimmedNum) {
            return "\(canonicalNum)\(side)"
        }
        return numberPart + side
    }

    private static func extractRunwayMentions(
        from text: String,
        regex: NSRegularExpression
    ) -> [(action: String?, designator: String, range: Range<String.Index>)] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard let fullRange = Range(match.range, in: text) else { return nil }
            if match.numberOfRanges > 2,
               let designatorRange = Range(match.range(at: 2), in: text) {
                let designator = normalizeRunwayDesignator(String(text[designatorRange]))
                guard !designator.isEmpty else { return nil }
                let actionRaw = Range(match.range(at: 1), in: text).map { String(text[$0]) }
                return (action: normalizeRunwayAction(actionRaw), designator: designator, range: fullRange)
            }
            if match.numberOfRanges > 3,
               let designatorRange = Range(match.range(at: 3), in: text) {
                let designator = normalizeRunwayDesignator(String(text[designatorRange]))
                guard !designator.isEmpty else { return nil }
                let actionRaw = (match.numberOfRanges > 4 ? Range(match.range(at: 4), in: text) : nil).map { String(text[$0]) }
                return (action: normalizeRunwayAction(actionRaw), designator: designator, range: fullRange)
            }
            return nil
        }
    }

    private static func extractPilotHeadingMentions(
        from normalizedReply: String
    ) -> [(direction: String?, heading: String, range: Range<String.Index>)] {
        let range = NSRange(normalizedReply.startIndex..<normalizedReply.endIndex, in: normalizedReply)
        return pilotHeadingRegex.matches(in: normalizedReply, options: [], range: range).compactMap { match in
            guard match.numberOfRanges >= 4,
                  let fullRange = Range(match.range, in: normalizedReply),
                  let hdgRange = Range(match.range(at: 3), in: normalizedReply) else {
                return nil
            }
            let dir1 = Range(match.range(at: 1), in: normalizedReply).map { String(normalizedReply[$0]).lowercased() }
            let dir2 = Range(match.range(at: 2), in: normalizedReply).map { String(normalizedReply[$0]).lowercased() }
            return (direction: dir1 ?? dir2, heading: String(normalizedReply[hdgRange]), range: fullRange)
        }
    }

    private static func isSentenceDelimiter<S: StringProtocol>(at idx: S.Index, in text: S) -> Bool {
        let ch = text[idx]
        if ch == ";" || ch == "!" || ch == "?" {
            return true
        }
        guard ch == "." else { return false }
        let prevIsDigit = idx > text.startIndex && text[text.index(before: idx)].isNumber
        let nextIdx = text.index(after: idx)
        let nextIsDigit = nextIdx < text.endIndex && text[nextIdx].isNumber
        return !(prevIsDigit && nextIsDigit)
    }

    private static func lastSentenceDelimiterIndex<S: StringProtocol>(in text: S) -> S.Index? {
        var idx = text.endIndex
        while idx > text.startIndex {
            idx = text.index(before: idx)
            if isSentenceDelimiter(at: idx, in: text) {
                return idx
            }
        }
        return nil
    }

    private static func firstSentenceDelimiterIndex<S: StringProtocol>(in text: S) -> S.Index? {
        var idx = text.startIndex
        while idx < text.endIndex {
            if isSentenceDelimiter(at: idx, in: text) {
                return idx
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func hasPrecedingCorrectionClauseSubject(
        sentencePrefix: Substring,
        localClause: String,
        resetRegex: NSRegularExpression,
        evaluatePriorClause: (String) -> Bool
    ) -> Bool {
        let localRange = NSRange(localClause.startIndex..<localClause.endIndex, in: localClause)
        guard resetRegex.firstMatch(in: localClause, options: [], range: localRange) == nil else {
            return false
        }
        let sentencePrefixStr = String(sentencePrefix)
        let spNS = NSRange(sentencePrefixStr.startIndex..<sentencePrefixStr.endIndex, in: sentencePrefixStr)
        let markerMatches = correctionMarkerRegex.matches(in: sentencePrefixStr, options: [], range: spNS)
        guard let lastMarker = markerMatches.last,
              let markerRange = Range(lastMarker.range, in: sentencePrefixStr),
              sentencePrefixStr[markerRange].lowercased() == "correction" else {
            return false
        }
        var afterIdx = markerRange.upperBound
        while afterIdx < sentencePrefixStr.endIndex, sentencePrefixStr[afterIdx].isWhitespace {
            afterIdx = sentencePrefixStr.index(after: afterIdx)
        }
        if afterIdx < sentencePrefixStr.endIndex, sentencePrefixStr[afterIdx] == "," {
            afterIdx = sentencePrefixStr.index(after: afterIdx)
            while afterIdx < sentencePrefixStr.endIndex, sentencePrefixStr[afterIdx].isWhitespace {
                afterIdx = sentencePrefixStr.index(after: afterIdx)
            }
        }
        let postMarker = String(sentencePrefixStr[afterIdx...])
        let postNS = NSRange(postMarker.startIndex..<postMarker.endIndex, in: postMarker)
        guard !postMarker.contains(","),
              resetRegex.firstMatch(in: postMarker, options: [], range: postNS) == nil else {
            return false
        }
        var priorSub = sentencePrefixStr[..<markerRange.lowerBound]
        while let last = priorSub.last, last.isWhitespace || last == "," {
            priorSub = priorSub.dropLast()
        }
        let priorStr = String(priorSub)
        guard !priorStr.isEmpty else { return false }
        return evaluatePriorClause(priorStr)
    }

    private static func isMatchRefused(in text: String, matchRange: Range<String.Index>) -> Bool {
        let prefix = text[..<matchRange.lowerBound]
        let sentencePrefix: Substring
        if let delimIdx = lastSentenceDelimiterIndex(in: prefix) {
            sentencePrefix = prefix[prefix.index(after: delimIdx)...]
        } else {
            sentencePrefix = prefix
        }

        let localClausePrefix: Substring
        if let commaIdx = sentencePrefix.lastIndex(of: ",") {
            localClausePrefix = sentencePrefix[sentencePrefix.index(after: commaIdx)...]
        } else {
            localClausePrefix = sentencePrefix
        }

        let localStr = String(localClausePrefix)
        let localRange = NSRange(localStr.startIndex..<localStr.endIndex, in: localStr)
        let localRefusalEnd = [
            refusalPhraseRegex.matches(in: localStr, options: [], range: localRange).last,
            trailingNegationWordRegex.matches(in: localStr, options: [], range: localRange).last,
        ]
        .compactMap { $0.map { $0.range.location + $0.range.length } }
        .max()
        let localResetEnd = refusalCorrectionResetRegex
            .matches(in: localStr, options: [], range: localRange)
            .last
            .map { $0.range.location + $0.range.length }
        if let refEnd = localRefusalEnd {
            if let resetEnd = localResetEnd, resetEnd > refEnd {
                // Contrast/acknowledgment after refusal cancels refusal for subsequent items in this clause
            } else {
                return true
            }
        }

        if let lastComma = sentencePrefix.lastIndex(of: ","),
           refusalContrastPivotRegex.firstMatch(in: localStr, options: [], range: localRange) == nil {
            let beforeComma = sentencePrefix[..<lastComma]
            let prevClause: Substring
            if let prevComma = beforeComma.lastIndex(of: ",") {
                prevClause = beforeComma[beforeComma.index(after: prevComma)...]
            } else {
                prevClause = beforeComma
            }
            let prevStr = String(prevClause)
            let prevRange = NSRange(prevStr.startIndex..<prevStr.endIndex, in: prevStr)
            if bareRefusalOpenerRegex.firstMatch(in: prevStr, options: [], range: prevRange) != nil {
                return true
            }
            if refusalCorrectionResetRegex.firstMatch(in: localStr, options: [], range: localRange) == nil,
               coordinatedAlternativeOpenerRegex.firstMatch(in: localStr, options: [], range: localRange) != nil {
                let beforeCommaStr = String(beforeComma)
                if !beforeCommaStr.isEmpty,
                   isMatchRefused(in: beforeCommaStr, matchRange: beforeCommaStr.endIndex..<beforeCommaStr.endIndex) {
                    return true
                }
            }
        }

        if hasPrecedingCorrectionClauseSubject(
            sentencePrefix: sentencePrefix,
            localClause: localStr,
            resetRegex: refusalCorrectionResetRegex,
            evaluatePriorClause: { priorStr in
                isMatchRefused(in: priorStr, matchRange: priorStr.endIndex..<priorStr.endIndex)
            }
        ) {
            return true
        }

        let suffix = text[matchRange.upperBound...]
        let clauseSuffix: Substring
        if let delimIdx = firstSentenceDelimiterIndex(in: suffix) {
            clauseSuffix = suffix[..<delimIdx]
        } else {
            clauseSuffix = suffix
        }
        let suffixStr = String(clauseSuffix)
        let suffixRange = NSRange(suffixStr.startIndex..<suffixStr.endIndex, in: suffixStr)
        if commaTrailingRefusalRegex.firstMatch(in: suffixStr, options: [], range: suffixRange) != nil {
            return true
        }
        if inlineTrailingRefusalRegex.firstMatch(in: suffixStr, options: [], range: suffixRange) != nil {
            return true
        }
        return false
    }

    private static func isProhibitedInstruction(in text: String, matchRange: Range<String.Index>) -> Bool {
        let prefix = text[..<matchRange.lowerBound]
        let sentencePrefix: Substring
        if let delimIdx = lastSentenceDelimiterIndex(in: prefix) {
            sentencePrefix = prefix[prefix.index(after: delimIdx)...]
        } else {
            sentencePrefix = prefix
        }

        let localClausePrefix: Substring
        if let commaIdx = sentencePrefix.lastIndex(of: ",") {
            localClausePrefix = sentencePrefix[sentencePrefix.index(after: commaIdx)...]
        } else {
            localClausePrefix = sentencePrefix
        }

        let localStr = String(localClausePrefix)
        let localRange = NSRange(localStr.startIndex..<localStr.endIndex, in: localStr)
        if prohibitionPhraseRegex.firstMatch(in: localStr, options: [], range: localRange) != nil
            || trailingNegationWordRegex.firstMatch(in: localStr, options: [], range: localRange) != nil {
            return true
        }

        if let lastComma = sentencePrefix.lastIndex(of: ","),
           refusalContrastPivotRegex.firstMatch(in: localStr, options: [], range: localRange) == nil {
            let beforeComma = sentencePrefix[..<lastComma]
            let prevClause: Substring
            if let prevComma = beforeComma.lastIndex(of: ",") {
                prevClause = beforeComma[beforeComma.index(after: prevComma)...]
            } else {
                prevClause = beforeComma
            }
            let prevStr = String(prevClause)
            let prevRange = NSRange(prevStr.startIndex..<prevStr.endIndex, in: prevStr)
            if bareRefusalOpenerRegex.firstMatch(in: prevStr, options: [], range: prevRange) != nil {
                return true
            }
        }
        return false
    }

    private static func isRequestOrQuery(in text: String, matchRange: Range<String.Index>) -> Bool {
        let prefix = text[..<matchRange.lowerBound]
        let sentencePrefix: Substring
        if let delimIdx = lastSentenceDelimiterIndex(in: prefix) {
            sentencePrefix = prefix[prefix.index(after: delimIdx)...]
        } else {
            sentencePrefix = prefix
        }

        let clauses = sentencePrefix.split(separator: ",", omittingEmptySubsequences: false)
        for idx in stride(from: clauses.count - 1, through: 0, by: -1) {
            let clauseStr = String(clauses[idx])
            let clauseRange = NSRange(clauseStr.startIndex..<clauseStr.endIndex, in: clauseStr)
            let lastReqEnd = requestOrQueryPrefixRegex
                .matches(in: clauseStr, options: [], range: clauseRange)
                .last
                .map { $0.range.location + $0.range.length }
            let lastResetEnd = queryCorrectionResetRegex
                .matches(in: clauseStr, options: [], range: clauseRange)
                .last
                .map { $0.range.location + $0.range.length }
            if let reqEnd = lastReqEnd, let resetEnd = lastResetEnd {
                if reqEnd > resetEnd {
                    return true
                }
                break
            } else if lastReqEnd != nil {
                return true
            } else if lastResetEnd != nil {
                break
            }
            if idx > 0 {
                let isEmptyTail = idx == clauses.count - 1
                    && clauseStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let clauseLeadingText = isEmptyTail ? String(text[matchRange]) : clauseStr
                let leadingNS = NSRange(clauseLeadingText.startIndex..<clauseLeadingText.endIndex, in: clauseLeadingText)
                if imperativeInstructionOpenerRegex.firstMatch(in: clauseLeadingText, options: [], range: leadingNS) != nil {
                    var hasPrecedingCompoundRequest = false
                    for earlierIdx in stride(from: idx - 1, through: 0, by: -1) {
                        let earlierStr = String(clauses[earlierIdx])
                        let earlierNS = NSRange(earlierStr.startIndex..<earlierStr.endIndex, in: earlierStr)
                        let earlierCompEnd = compoundRequestOpenerRegex
                            .matches(in: earlierStr, options: [], range: earlierNS)
                            .last
                            .map { $0.range.location + $0.range.length }
                        let earlierResetEnd = queryCorrectionResetRegex
                            .matches(in: earlierStr, options: [], range: earlierNS)
                            .last
                            .map { $0.range.location + $0.range.length }
                        if let compEnd = earlierCompEnd, let resetEnd = earlierResetEnd {
                            hasPrecedingCompoundRequest = compEnd > resetEnd
                            break
                        } else if earlierCompEnd != nil {
                            hasPrecedingCompoundRequest = true
                            break
                        } else if earlierResetEnd != nil {
                            hasPrecedingCompoundRequest = false
                            break
                        }
                    }
                    if !hasPrecedingCompoundRequest {
                        break
                    }
                }
            }
        }

        let suffix = text[matchRange.upperBound...]
        let searchEnd = firstSentenceDelimiterIndex(in: suffix) ?? suffix.endIndex
        let sentenceSuffix = searchEnd < suffix.endIndex ? suffix[...searchEnd] : suffix
        let sentenceSuffixStr = String(sentenceSuffix)
        let sentenceSuffixNS = NSRange(sentenceSuffixStr.startIndex..<sentenceSuffixStr.endIndex, in: sentenceSuffixStr)
        if commaTrailingConfirmationQuestionRegex.firstMatch(in: sentenceSuffixStr, options: [], range: sentenceSuffixNS) != nil {
            return true
        }
        var sIdx = suffix.startIndex
        while sIdx < searchEnd {
            if suffix[sIdx] == "," {
                return false
            }
            if suffix[sIdx] == "?" {
                return true
            }
            sIdx = suffix.index(after: sIdx)
        }
        if searchEnd < suffix.endIndex && suffix[searchEnd] == "?" {
            return true
        }
        return false
    }

    private static func resolveBareNumericCorrections(in rawText: String) -> String {
        var text = rawText
        while true {
            let collapsed = text.replacingOccurrences(
                of: "(\\d),(\\d)",
                with: "$1$2",
                options: .regularExpression
            )
            if collapsed == text { break }
            text = collapsed
        }
        var searchOffset = text.startIndex
        while searchOffset < text.endIndex {
            let searchNS = NSRange(searchOffset..<text.endIndex, in: text)
            guard let markerMatch = correctionMarkerRegex.firstMatch(in: text, options: [], range: searchNS),
                  let markerRange = Range(markerMatch.range, in: text) else {
                break
            }
            let markerWord = text[markerRange].lowercased()
            guard markerWord == "correction" else {
                searchOffset = markerRange.upperBound
                continue
            }

            let prefix = text[..<markerRange.lowerBound]
            let sentencePrefix: Substring
            if let delimIdx = lastSentenceDelimiterIndex(in: prefix) {
                sentencePrefix = prefix[prefix.index(after: delimIdx)...]
            } else {
                sentencePrefix = prefix
            }
            var trimmed = sentencePrefix
            while let last = trimmed.last, last.isWhitespace || last == "," {
                trimmed = trimmed.dropLast()
            }
            let sentenceText = String(trimmed)
            let priorClause: String
            let priorClauseOffset: Int
            if let commaIdx = trimmed.lastIndex(of: ",") {
                let clauseStart = trimmed.index(after: commaIdx)
                priorClause = String(trimmed[clauseStart...])
                priorClauseOffset = trimmed.distance(from: trimmed.startIndex, to: clauseStart)
            } else {
                priorClause = sentenceText
                priorClauseOffset = 0
            }
            let priorClauseStart = sentenceText.index(
                sentenceText.startIndex,
                offsetBy: min(max(0, priorClauseOffset), sentenceText.count)
            )
            let priorNS = NSRange(priorClause.startIndex..<priorClause.endIndex, in: priorClause)

            func sentenceRange(for localRange: Range<String.Index>) -> Range<String.Index> {
                let lowerOffset = priorClauseOffset + priorClause.distance(from: priorClause.startIndex, to: localRange.lowerBound)
                let upperOffset = priorClauseOffset + priorClause.distance(from: priorClause.startIndex, to: localRange.upperBound)
                let clampedLower = min(max(0, lowerOffset), sentenceText.count)
                let clampedUpper = min(max(clampedLower, upperOffset), sentenceText.count)
                return sentenceText.index(sentenceText.startIndex, offsetBy: clampedLower)
                    ..< sentenceText.index(sentenceText.startIndex, offsetBy: clampedUpper)
            }

            func polarityPrefix(forSentenceRange fullRange: Range<String.Index>, runwayAction: String?) -> String {
                let isNegative = isProhibitedInstruction(in: sentenceText, matchRange: fullRange)
                    || isMatchRefused(in: sentenceText, matchRange: fullRange)
                let isQuery = isRequestOrQuery(in: sentenceText, matchRange: fullRange)
                let queryPrefix = isQuery ? "confirm " : ""
                let negativePrefix: String
                if isNegative {
                    switch runwayAction {
                    case "takeoff", "land":
                        negativePrefix = "not "
                    default:
                        negativePrefix = "do not "
                    }
                } else {
                    negativePrefix = ""
                }
                return queryPrefix + negativePrefix
            }

            let tail = String(text[markerRange.upperBound...])
            let tailNS = NSRange(tail.startIndex..<tail.endIndex, in: tail)

            let priorRunways = extractRunwayMentions(from: sentenceText, regex: pilotRunwayRegex)
            if let lastPriorRunway = priorRunways.last,
               lastPriorRunway.range.upperBound > priorClauseStart,
               let runwayMatch = bareRunwayPostCorrectionRegex.firstMatch(in: tail, options: [], range: tailNS),
               runwayMatch.numberOfRanges >= 3,
               let wsRange = Range(runwayMatch.range(at: 1), in: tail),
               let designatorRange = Range(runwayMatch.range(at: 2), in: tail) {
                let tailAfterWS = String(tail[wsRange.upperBound...])
                if let explicitReplacement = extractRunwayMentions(from: tailAfterWS, regex: pilotRunwayRegex).first,
                   explicitReplacement.range.lowerBound == tailAfterWS.startIndex,
                   explicitReplacement.action != nil {
                    let wsChars = tail.distance(from: tail.startIndex, to: wsRange.upperBound)
                    let advanceChars = tailAfterWS.distance(from: tailAfterWS.startIndex, to: explicitReplacement.range.upperBound)
                    searchOffset = text.index(markerRange.upperBound, offsetBy: wsChars + advanceChars)
                    continue
                }
                let designator = String(tail[designatorRange])
                let canonicalPrefix: String
                switch lastPriorRunway.action {
                case "takeoff": canonicalPrefix = "cleared for takeoff runway "
                case "land": canonicalPrefix = "cleared to land runway "
                case "hold_short": canonicalPrefix = "hold short of runway "
                case "cross": canonicalPrefix = "cross runway "
                case "line_up_and_wait": canonicalPrefix = "line up and wait runway "
                default: canonicalPrefix = "runway "
                }
                let replacement = polarityPrefix(forSentenceRange: lastPriorRunway.range, runwayAction: lastPriorRunway.action)
                    + canonicalPrefix
                    + designator
                let replaceStartOffset = tail.distance(from: tail.startIndex, to: wsRange.upperBound)
                let replaceEndOffset = tail.distance(from: tail.startIndex, to: designatorRange.upperBound)
                let startIdx = text.index(markerRange.upperBound, offsetBy: replaceStartOffset)
                let endIdx = text.index(markerRange.upperBound, offsetBy: replaceEndOffset)
                text.replaceSubrange(startIdx..<endIdx, with: replacement)
                searchOffset = text.index(startIdx, offsetBy: replacement.count)
                continue
            }

            if let flMatch = bareFlightLevelPostCorrectionRegex.firstMatch(in: tail, options: [], range: tailNS),
               flMatch.numberOfRanges >= 3,
               let wsRange = Range(flMatch.range(at: 1), in: tail),
               let digitsRange = Range(flMatch.range(at: 2), in: tail),
               let flHint = clauseFlightLevelHintRegex.firstMatch(in: priorClause, options: [], range: priorNS),
               let hintRange = Range(flHint.range, in: priorClause) {
                let digits = String(tail[digitsRange])
                let dirVerb = Range(flHint.range(at: 1), in: priorClause).map { String(priorClause[$0]).lowercased() }
                let flPrefix = dirVerb.map { "\($0) and maintain flight level " } ?? "maintain flight level "
                let replacement = polarityPrefix(forSentenceRange: sentenceRange(for: hintRange), runwayAction: nil)
                    + flPrefix + digits
                let replaceStartOffset = tail.distance(from: tail.startIndex, to: wsRange.upperBound)
                let replaceEndOffset = tail.distance(from: tail.startIndex, to: digitsRange.upperBound)
                let startIdx = text.index(markerRange.upperBound, offsetBy: replaceStartOffset)
                let endIdx = text.index(markerRange.upperBound, offsetBy: replaceEndOffset)
                text.replaceSubrange(startIdx..<endIdx, with: replacement)
                searchOffset = text.index(startIdx, offsetBy: replacement.count)
                continue
            }

            guard let bareMatch = bareNumericPostCorrectionRegex.firstMatch(in: tail, options: [], range: tailNS),
                  bareMatch.numberOfRanges >= 3,
                  let wsNS = Range(bareMatch.range(at: 1), in: tail),
                  let digitsRange = Range(bareMatch.range(at: 2), in: tail) else {
                searchOffset = markerRange.upperBound
                continue
            }
            let digits = String(tail[digitsRange])
            let postDigits = String(tail[digitsRange.upperBound...])
            let postDigitsNS = NSRange(postDigits.startIndex..<postDigits.endIndex, in: postDigits)
            let hasAngleUnit = postNumericAngleUnitRegex.firstMatch(in: postDigits, options: [], range: postDigitsNS) != nil
            let hasAltitudeUnit = postNumericAltitudeUnitRegex.firstMatch(in: postDigits, options: [], range: postDigitsNS) != nil

            var insertedKeyword: String?
            if digits.count == 4,
               !hasAngleUnit,
               !hasAltitudeUnit,
               let sqMatch = clauseSquawkHintRegex.firstMatch(in: priorClause, options: [], range: priorNS),
               let hintRange = Range(sqMatch.range, in: priorClause) {
                insertedKeyword = polarityPrefix(forSentenceRange: sentenceRange(for: hintRange), runwayAction: nil) + "squawk "
            } else if digits.count == 3,
                      !hasAltitudeUnit,
                      let hdgMatch = clauseHeadingHintRegex.firstMatch(in: priorClause, options: [], range: priorNS),
                      let hintRange = Range(hdgMatch.range, in: priorClause) {
                let dir1 = Range(hdgMatch.range(at: 1), in: priorClause).map { String(priorClause[$0]).lowercased() }
                let dir2 = Range(hdgMatch.range(at: 2), in: priorClause).map { String(priorClause[$0]).lowercased() }
                let baseHeading = (dir1 ?? dir2).map { "\($0) heading " } ?? "heading "
                insertedKeyword = polarityPrefix(forSentenceRange: sentenceRange(for: hintRange), runwayAction: nil) + baseHeading
            } else if digits.count == 3,
                      !hasAngleUnit,
                      !hasAltitudeUnit,
                      let flHint = clauseFlightLevelHintRegex.firstMatch(in: priorClause, options: [], range: priorNS),
                      let hintRange = Range(flHint.range, in: priorClause) {
                let dirVerb = Range(flHint.range(at: 1), in: priorClause).map { String(priorClause[$0]).lowercased() }
                let flPrefix = dirVerb.map { "\($0) and maintain flight level " } ?? "maintain flight level "
                insertedKeyword = polarityPrefix(forSentenceRange: sentenceRange(for: hintRange), runwayAction: nil) + flPrefix
            } else if !hasAngleUnit,
                      let altHint = clauseAltitudeHintRegex.firstMatch(in: priorClause, options: [], range: priorNS),
                      let hintRange = Range(altHint.range, in: priorClause) {
                let dirVerb = Range(altHint.range(at: 1), in: priorClause).map { String(priorClause[$0]).lowercased() }
                let altPrefix = dirVerb.map { "\($0) and maintain " } ?? "maintain "
                insertedKeyword = polarityPrefix(forSentenceRange: sentenceRange(for: hintRange), runwayAction: nil) + altPrefix
            }

            guard let keyword = insertedKeyword else {
                searchOffset = markerRange.upperBound
                continue
            }

            let wsCount = tail.distance(from: tail.startIndex, to: wsNS.upperBound)
            let digitsCount = tail.distance(from: digitsRange.lowerBound, to: digitsRange.upperBound)
            let insertionPoint = text.index(markerRange.upperBound, offsetBy: wsCount)
            text.insert(contentsOf: keyword, at: insertionPoint)
            let advanceEnd = text.index(insertionPoint, offsetBy: keyword.count + digitsCount)
            searchOffset = advanceEnd
        }
        return text
    }

    private static func immediateCorrectionClause(
        after markerRange: Range<String.Index>,
        upTo limit: String.Index,
        in text: String,
        runwayRegex: NSRegularExpression? = nil
    ) -> String {
        var idx = markerRange.upperBound
        while idx < limit, text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        if idx < limit, text[idx] == "," {
            idx = text.index(after: idx)
            while idx < limit, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
        }
        guard idx < limit else { return "" }

        let tail = text[idx..<limit]
        let sentenceEnd = firstSentenceDelimiterIndex(in: tail) ?? limit
        let bounded = String(text[idx..<sentenceEnd])

        if let runwayRegex,
           let firstRunway = extractRunwayMentions(from: bounded, regex: runwayRegex).first,
           firstRunway.range.lowerBound == bounded.startIndex {
            return String(bounded[..<firstRunway.range.upperBound])
        }
        if let commaIdx = bounded.firstIndex(of: ",") {
            return String(bounded[..<commaIdx])
        }
        return bounded
    }

    private static func filterRetractedRunwayMentions(
        _ mentions: [(action: String?, designator: String, range: Range<String.Index>)],
        in text: String,
        regex: NSRegularExpression
    ) -> [(action: String?, designator: String, range: Range<String.Index>)] {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let markers = correctionMarkerRegex.matches(in: text, options: [], range: fullRange)
        guard !markers.isEmpty else {
            return mentions
        }

        var active = mentions
        for i in 0..<markers.count {
            guard let markerRange = Range(markers[i].range, in: text) else { continue }
            let markerWord = text[markerRange].lowercased()
            let nextStart: String.Index
            if i + 1 < markers.count, let nextRange = Range(markers[i + 1].range, in: text) {
                nextStart = nextRange.lowerBound
            } else {
                nextStart = text.endIndex
            }

            if markerWord == "disregard" {
                active.removeAll { $0.range.lowerBound < markerRange.lowerBound }
                continue
            }

            let afterClause = immediateCorrectionClause(
                after: markerRange,
                upTo: nextStart,
                in: text,
                runwayRegex: regex
            )
            let postRunways = extractRunwayMentions(from: afterClause, regex: regex)
            let afterNS = NSRange(afterClause.startIndex..<afterClause.endIndex, in: afterClause)
            let hasActionKeyword = runwayActionKeywordRegex.firstMatch(in: afterClause, options: [], range: afterNS) != nil
            guard !postRunways.isEmpty || hasActionKeyword else { continue }

            let postDesignators = Set(postRunways.map(\.designator))
            let preIndices = active.indices.filter { active[$0].range.lowerBound < markerRange.lowerBound }
            guard let lastPreIdx = preIndices.last else { continue }

            var indicesToDrop = Set<Int>([lastPreIdx])
            for idx in preIndices where postDesignators.contains(active[idx].designator) {
                indicesToDrop.insert(idx)
            }
            active = active.enumerated().compactMap { offset, item in
                indicesToDrop.contains(offset) ? nil : item
            }
        }
        return active
    }

    private static func filterRetractedMentions<T>(
        _ mentions: [T],
        in text: String,
        rangeOf: (T) -> Range<String.Index>,
        hasKindReplacementAfterCorrection: (String) -> Bool
    ) -> [T] {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let markers = correctionMarkerRegex.matches(in: text, options: [], range: fullRange)
        guard !markers.isEmpty else {
            return mentions
        }
        var active = mentions
        for i in 0..<markers.count {
            guard let markerRange = Range(markers[i].range, in: text) else { continue }
            let markerWord = text[markerRange].lowercased()
            let nextStart: String.Index
            if i + 1 < markers.count, let nextRange = Range(markers[i + 1].range, in: text) {
                nextStart = nextRange.lowerBound
            } else {
                nextStart = text.endIndex
            }
            if markerWord == "disregard" {
                active = active.filter { rangeOf($0).lowerBound >= markerRange.upperBound }
                continue
            }
            let afterClause = immediateCorrectionClause(after: markerRange, upTo: nextStart, in: text)
            if hasKindReplacementAfterCorrection(afterClause) {
                active = active.filter { rangeOf($0).lowerBound >= markerRange.upperBound }
            }
        }
        return active
    }

    private static let decimalTokenRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "(?<![0-9a-z])\\d+(?:\\.\\d+)+[a-z]*", options: [.caseInsensitive])
    }()

    /// Parse a VHF airband voice communication frequency token into integer kHz (118.000...136.975 MHz).
    static func parseVHFComFrequencyKHz(_ token: String) -> Int? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].count == 3,
              (1...3).contains(parts[1].count),
              let whole = Int(parts[0]),
              let rawFrac = Int(parts[1].padding(toLength: 3, withPad: "0", startingAt: 0)) else {
            return nil
        }
        let khz = whole * 1000 + rawFrac
        return (118_000...136_975).contains(khz) ? khz : nil
    }

    static func extractVHFComFrequenciesKHz(from text: String) -> [Int] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return candidateFrequencyRegex.matches(in: text, options: [], range: range).compactMap { match in
            guard match.numberOfRanges >= 2,
                  let swiftRange = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return parseVHFComFrequencyKHz(String(text[swiftRange]))
        }
    }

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
            "\\bwe['\u{2019}]re going to\\b",
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    struct ClearanceToken: Equatable, Sendable {
        enum Kind: Equatable {
            case runway
            case heading
            case squawk
            case frequency
            case altitude
        }

        let kind: Kind
        let value: String
    }

    private static let clearanceTokenRegexes: [(kind: ClearanceToken.Kind, regex: NSRegularExpression)] = {
        let defs: [(ClearanceToken.Kind, String)] = [
            (.squawk, "\\bsquawk\\s+(\\d{4})(?![0-9a-z]|\\.\\d)"),
        ]
        return defs.compactMap { kind, pat in
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { return nil }
            return (kind, regex)
        }
    }()

    private static let atcAltitudeRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:(climb|descend)\\s+(?:(?:and\\s+)?maintain|to)|maintain)\\s+((?:\\d{1,2},?\\d{3}|\\d{3})|(?:flight\\s+level|fl)\\s*\\d{3})(?![0-9a-z]|\\.\\d|\\s*\(nonAltitudeUnitPattern)\\b)",
            options: [.caseInsensitive]
        )
    }()

    private static let passingAltitudePrefixRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:through|passing|leaving|vacating|out\\s+of|from)\\s+$",
            options: [.caseInsensitive]
        )
    }()

    private static func isPassingOrDepartingAltitude(in text: String, matchRange: Range<String.Index>) -> Bool {
        let prefix = String(text[..<matchRange.lowerBound])
        let nsRange = NSRange(prefix.startIndex..<prefix.endIndex, in: prefix)
        return passingAltitudePrefixRegex.firstMatch(in: prefix, options: [], range: nsRange) != nil
    }

    private static func inferredLocalVerticalDirection(before matchStart: String.Index, in text: String) -> String? {
        let prefix = text[..<matchStart]
        var clauseStart = prefix.startIndex
        if let punctIdx = prefix.lastIndex(where: { $0 == "," || $0 == "." || $0 == ";" || $0 == "?" || $0 == "!" }) {
            clauseStart = prefix.index(after: punctIdx)
        }
        let sub = String(prefix[clauseStart...])
        let subRange = NSRange(sub.startIndex..<sub.endIndex, in: sub)
        var scanStart = sub.startIndex
        if let lastPivot = altitudeClauseResetPivotRegex.matches(in: sub, options: [], range: subRange).last,
           let pivotRange = Range(lastPivot.range, in: sub) {
            scanStart = pivotRange.upperBound
        }
        let localStr = String(sub[scanStart...])
        let localNS = NSRange(localStr.startIndex..<localStr.endIndex, in: localStr)
        guard let dirMatch = clauseVerticalDirectionWordRegex.matches(in: localStr, options: [], range: localNS).last,
              let dirRange = Range(dirMatch.range(at: 1), in: localStr) else {
            return nil
        }
        return localStr[dirRange].lowercased()
    }

    private static func normalizeForClearanceMatch(_ text: String) -> String {
        let noDigitCommas = text.lowercased().replacingOccurrences(
            of: "(\\d),(\\d)",
            with: "$1$2",
            options: .regularExpression
        )
        return noDigitCommas
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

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

    static func isAddressedToOtherAircraft(_ text: String, ownAircraftTail: String?) -> Bool {
        guard let ownAircraftTail, !ownAircraftTail.isEmpty else { return false }
        let ownCallsigns = SpeakerMapper.extractNormalizedCallsigns(in: ownAircraftTail)
        guard !ownCallsigns.isEmpty else { return false }
        let segCallsigns = SpeakerMapper.extractNormalizedCallsigns(in: text)
        guard !segCallsigns.isEmpty else { return false }
        return !segCallsigns.contains { segCS in
            ownCallsigns.contains { ownCS in SpeakerMapper.callsignsCompatible(ownCS, segCS) }
        }
    }

    private func ownshipPilotSegments(
        _ segments: [TranscriptSegmentRecord],
        ownAircraftTail: String?
    ) -> [TranscriptSegmentRecord] {
        let usable = scorableSegments(segments)
        var filtered: [TranscriptSegmentRecord] = []
        var lastOtherATCEndTime: TimeInterval?

        for seg in usable {
            let role = speaker(of: seg)
            switch role {
            case .atc:
                lastOtherATCEndTime = Self.isAddressedToOtherAircraft(seg.text, ownAircraftTail: ownAircraftTail)
                    ? seg.audioEndTime
                    : nil
            case .pilot:
                if Self.isAddressedToOtherAircraft(seg.text, ownAircraftTail: ownAircraftTail) {
                    continue
                }
                if SpeakerMapper.extractNormalizedCallsigns(in: seg.text).isEmpty,
                   let otherEnd = lastOtherATCEndTime {
                    let gap = seg.audioStartTime - otherEnd
                    if gap >= -0.5 && gap <= Self.readbackSearchWindowSeconds {
                        lastOtherATCEndTime = nil
                        continue
                    }
                }
                lastOtherATCEndTime = nil
                filtered.append(seg)
            case .unknown, .copilot, .other:
                if !Self.isAddressedToOtherAircraft(seg.text, ownAircraftTail: ownAircraftTail) {
                    lastOtherATCEndTime = nil
                }
            }
        }
        return filtered
    }

    func calculateBrevity(
        segments: [TranscriptSegmentRecord],
        ownAircraftTail: String? = nil
    ) -> Double? {
        let pilotSegments = ownshipPilotSegments(segments, ownAircraftTail: ownAircraftTail)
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
        let pilotSegments = ownshipPilotSegments(segments, ownAircraftTail: ownAircraftTail)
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
            let validFreqCount = Self.extractVHFComFrequenciesKHz(from: text).count
            let textWithoutDecimals = Self.decimalTokenRegex.stringByReplacingMatches(
                in: text,
                options: [],
                range: range,
                withTemplate: " "
            )
            let cleanedRange = NSRange(textWithoutDecimals.startIndex..<textWithoutDecimals.endIndex, in: textWithoutDecimals)

            var bonus = 0.0
            for regex in Self.standardPhraseologyPatterns {
                bonus += Double(regex.numberOfMatches(in: textWithoutDecimals, options: [], range: cleanedRange)) * 5.0
            }
            bonus += Double(validFreqCount) * 5.0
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

    static func extractClearanceTokens(from rawText: String) -> [ClearanceToken] {
        let maskedRaw = SpeakerMapper.maskingCallsigns(in: rawText)
        let text = resolveBareNumericCorrections(in: maskedRaw)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var tokens: [ClearanceToken] = []
        for (kind, regex) in clearanceTokenRegexes {
            let rawKindMatches = regex.matches(in: text, options: [], range: range).compactMap { match -> (token: ClearanceToken, range: Range<String.Index>)? in
                guard match.numberOfRanges >= 2,
                      let fullRange = Range(match.range, in: text),
                      let swiftRange = Range(match.range(at: 1), in: text) else {
                    return nil
                }
                var normalized = normalizeForClearanceMatch(String(text[swiftRange]))
                if kind == .altitude, normalized.hasPrefix("fl") {
                    let tailDigits = normalized.dropFirst(2).trimmingCharacters(in: .whitespaces)
                    if tailDigits.count == 3, tailDigits.allSatisfy(\.isNumber) {
                        normalized = "flight level \(tailDigits)"
                    }
                }
                guard !normalized.isEmpty else { return nil }
                return (ClearanceToken(kind: kind, value: normalized), fullRange)
            }
            let replacementRegex = (kind == .squawk) ? anySquawkMentionRegex : anyAltitudeMentionRegex
            let activeKindMatches = filterRetractedMentions(
                rawKindMatches,
                in: text,
                rangeOf: { $0.range },
                hasKindReplacementAfterCorrection: { after in
                    let nsRange = NSRange(after.startIndex..<after.endIndex, in: after)
                    return replacementRegex.firstMatch(in: after, options: [], range: nsRange) != nil
                }
            )
            for item in activeKindMatches
                where !isProhibitedInstruction(in: text, matchRange: item.range)
                    && !isRequestOrQuery(in: text, matchRange: item.range) {
                tokens.append(item.token)
            }
        }

        let rawAltMatches = atcAltitudeRegex.matches(in: text, options: [], range: range).compactMap { match -> (token: ClearanceToken, range: Range<String.Index>)? in
            guard match.numberOfRanges >= 3,
                  let fullRange = Range(match.range, in: text),
                  let valRange = Range(match.range(at: 2), in: text) else {
                return nil
            }
            var normalized = normalizeForClearanceMatch(String(text[valRange]))
            if normalized.hasPrefix("fl") {
                let tailDigits = normalized.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if tailDigits.count == 3, tailDigits.allSatisfy(\.isNumber) {
                    normalized = "flight level \(tailDigits)"
                }
            }
            guard !normalized.isEmpty else { return nil }
            let tokenValue: String
            if let dirRange = Range(match.range(at: 1), in: text) {
                tokenValue = "\(text[dirRange].lowercased()):\(normalized)"
            } else {
                tokenValue = normalized
            }
            return (ClearanceToken(kind: .altitude, value: tokenValue), fullRange)
        }
        let activeAltMatches = filterRetractedMentions(
            rawAltMatches,
            in: text,
            rangeOf: { $0.range },
            hasKindReplacementAfterCorrection: { after in
                let nsRange = NSRange(after.startIndex..<after.endIndex, in: after)
                return anyAltitudeMentionRegex.firstMatch(in: after, options: [], range: nsRange) != nil
            }
        )
        for item in activeAltMatches
            where !isProhibitedInstruction(in: text, matchRange: item.range)
                && !isRequestOrQuery(in: text, matchRange: item.range) {
            tokens.append(item.token)
        }

        let activeRunways = filterRetractedRunwayMentions(
            extractRunwayMentions(from: text, regex: atcRunwayRegex),
            in: text,
            regex: atcRunwayRegex
        )
        for mention in activeRunways where !isRequestOrQuery(in: text, matchRange: mention.range) {
            let prohibited = isProhibitedInstruction(in: text, matchRange: mention.range)
            if prohibited {
                if let action = mention.action {
                    tokens.append(ClearanceToken(kind: .runway, value: "prohibit_\(action):\(mention.designator)"))
                } else {
                    tokens.append(ClearanceToken(kind: .runway, value: "prohibit:\(mention.designator)"))
                }
            } else if let action = mention.action {
                tokens.append(ClearanceToken(kind: .runway, value: "\(action):\(mention.designator)"))
            } else {
                tokens.append(ClearanceToken(kind: .runway, value: mention.designator))
            }
        }

        let rawHeadings = atcHeadingRegex.matches(in: text, options: [], range: range).compactMap { match -> (value: String, range: Range<String.Index>)? in
            guard match.numberOfRanges >= 3,
                  let fullRange = Range(match.range, in: text),
                  let hdgRange = Range(match.range(at: 2), in: text) else {
                return nil
            }
            let hdg = String(text[hdgRange])
            if let dirRange = Range(match.range(at: 1), in: text) {
                return ("\(text[dirRange].lowercased()):\(hdg)", fullRange)
            }
            return (hdg, fullRange)
        }
        let activeHeadings = filterRetractedMentions(
            rawHeadings,
            in: text,
            rangeOf: { $0.range },
            hasKindReplacementAfterCorrection: { after in
                let nsRange = NSRange(after.startIndex..<after.endIndex, in: after)
                return atcHeadingRegex.firstMatch(in: after, options: [], range: nsRange) != nil
                    || !extractPilotHeadingMentions(from: after).isEmpty
            }
        )
        for item in activeHeadings
            where !isProhibitedInstruction(in: text, matchRange: item.range)
                && !isRequestOrQuery(in: text, matchRange: item.range) {
            tokens.append(ClearanceToken(kind: .heading, value: item.value))
        }

        let rawFreqs = candidateFrequencyRegex.matches(in: text, options: [], range: range).compactMap { match -> (khz: Int, range: Range<String.Index>)? in
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range, in: text),
                  let tokRange = Range(match.range(at: 1), in: text),
                  let khz = parseVHFComFrequencyKHz(String(text[tokRange])) else {
                return nil
            }
            return (khz, fullRange)
        }
        let activeFreqs = filterRetractedMentions(
            rawFreqs,
            in: text,
            rangeOf: { $0.range },
            hasKindReplacementAfterCorrection: { after in
                !extractVHFComFrequenciesKHz(from: after).isEmpty
            }
        )
        for item in activeFreqs
            where !isProhibitedInstruction(in: text, matchRange: item.range)
                && !isRequestOrQuery(in: text, matchRange: item.range) {
            tokens.append(ClearanceToken(kind: .frequency, value: String(item.khz)))
        }
        return tokens
    }

    private static let pilotAltitudeMentionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\b(?:maintaining|climbing(?:\\s+(?:to|and\\s+maintaining?))?|descending(?:\\s+(?:to|and\\s+maintaining?))?)\\s+(?:(?:\\d{1,2},?\\d{3}|\\d{3})|(?:flight\\s+level|fl)\\s*\\d{3})(?![0-9a-z]|\\.\\d|\\s*\(nonAltitudeUnitPattern)\\b)|(?<![0-9a-z.])(?:\\d{1,2},?\\d{3}|\\d{3})\\s*(?:feet|ft|msl)\\b|\\b(?:flight\\s+level|fl)\\s*\\d{3}(?![0-9a-z]|\\.\\d|\\s*(?:\(nonAltitudeUnitPattern)|feet|ft|msl)\\b)",
            options: [.caseInsensitive]
        )
    }()

    private static let pilotSquawkMentionRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "\\bsquawking\\s+\\d{4}(?![0-9a-z]|\\.\\d)",
            options: [.caseInsensitive]
        )
    }()

    /// Value-independent detection of clearance kinds mentioned in pilot/reply wording
    /// (including gerunds like `"maintaining 6000"` or wrong values) so speaker attribution does not depend on readback correctness.
    static func detectMentionedClearanceKinds(in rawText: String) -> Set<ClearanceToken.Kind> {
        let maskedRaw = SpeakerMapper.maskingCallsigns(in: rawText)
        var kinds = Set(extractClearanceTokens(from: maskedRaw).map(\.kind))
        let text = resolveBareNumericCorrections(in: maskedRaw)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)

        for match in pilotAltitudeMentionRegex.matches(in: text, options: [], range: range) {
            if let r = Range(match.range, in: text), !isRequestOrQuery(in: text, matchRange: r) {
                kinds.insert(.altitude)
                break
            }
        }
        for match in pilotSquawkMentionRegex.matches(in: text, options: [], range: range) {
            if let r = Range(match.range, in: text), !isRequestOrQuery(in: text, matchRange: r) {
                kinds.insert(.squawk)
                break
            }
        }
        if extractPilotHeadingMentions(from: text).contains(where: { !isRequestOrQuery(in: text, matchRange: $0.range) }) {
            kinds.insert(.heading)
        }
        if extractRunwayMentions(from: text, regex: pilotRunwayRegex).contains(where: { !isRequestOrQuery(in: text, matchRange: $0.range) }) {
            kinds.insert(.runway)
        }
        return kinds
    }

    static func matchesReadback(_ token: ClearanceToken, inRawReply rawReply: String) -> Bool {
        let maskedRaw = SpeakerMapper.maskingCallsigns(in: rawReply)
        let resolved = resolveBareNumericCorrections(in: maskedRaw)
        let normalized = normalizeForClearanceMatch(resolved)
        return matchesReadback(token, in: normalized)
    }

    static func matchesReadback(_ token: ClearanceToken, in normalizedReply: String) -> Bool {
        let normalizedReply = SpeakerMapper.maskingCallsigns(in: normalizedReply)
        let escaped = NSRegularExpression.escapedPattern(for: token.value)
        let pattern: String
        switch token.kind {
        case .runway:
            let allReplyRunways = filterRetractedRunwayMentions(
                extractRunwayMentions(from: normalizedReply, regex: pilotRunwayRegex),
                in: normalizedReply,
                regex: pilotRunwayRegex
            )
            let parts = token.value.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                let expectedAction = parts[0]
                let expectedDesignator = parts[1]
                if expectedAction.hasPrefix("prohibit_") {
                    let baseAction = String(expectedAction.dropFirst("prohibit_".count))
                    return allReplyRunways.contains {
                        $0.action == baseAction
                            && $0.designator == expectedDesignator
                            && isMatchRefused(in: normalizedReply, matchRange: $0.range)
                            && !isRequestOrQuery(in: normalizedReply, matchRange: $0.range)
                    }
                }
                if expectedAction == "prohibit" {
                    return allReplyRunways.contains {
                        $0.designator == expectedDesignator
                            && isMatchRefused(in: normalizedReply, matchRange: $0.range)
                            && !isRequestOrQuery(in: normalizedReply, matchRange: $0.range)
                    }
                }
                return allReplyRunways.contains {
                    $0.action == expectedAction
                        && $0.designator == expectedDesignator
                        && !isMatchRefused(in: normalizedReply, matchRange: $0.range)
                        && !isRequestOrQuery(in: normalizedReply, matchRange: $0.range)
                }
            }
            return allReplyRunways.contains {
                $0.designator == token.value
                    && $0.action == nil
                    && !isMatchRefused(in: normalizedReply, matchRange: $0.range)
                    && !isRequestOrQuery(in: normalizedReply, matchRange: $0.range)
            }
        case .heading:
            let activeHeadings = filterRetractedMentions(
                extractPilotHeadingMentions(from: normalizedReply),
                in: normalizedReply,
                rangeOf: { $0.range },
                hasKindReplacementAfterCorrection: { after in
                    !extractPilotHeadingMentions(from: after).isEmpty
                }
            )
            let mentions = activeHeadings.filter {
                !isMatchRefused(in: normalizedReply, matchRange: $0.range)
                    && !isRequestOrQuery(in: normalizedReply, matchRange: $0.range)
            }
            let parts = token.value.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                let expectedDir = parts[0]
                let expectedHdg = parts[1]
                return mentions.contains { $0.heading == expectedHdg && $0.direction == expectedDir }
            }
            return mentions.contains { $0.heading == token.value && $0.direction == nil }
        case .squawk:
            pattern = "\\b(?:squawk|squawking|transponder)\\s+\(escaped)(?![0-9a-z]|\\.\\d)"
        case .frequency:
            guard let expectedKHz = Int(token.value) else { return false }
            let range = NSRange(normalizedReply.startIndex..<normalizedReply.endIndex, in: normalizedReply)
            let rawFreqMatches = candidateFrequencyRegex.matches(in: normalizedReply, options: [], range: range).compactMap { match -> (khz: Int, range: Range<String.Index>)? in
                guard match.numberOfRanges >= 2,
                      let fullRange = Range(match.range, in: normalizedReply),
                      let tokRange = Range(match.range(at: 1), in: normalizedReply),
                      let khz = parseVHFComFrequencyKHz(String(normalizedReply[tokRange])) else {
                    return nil
                }
                return (khz, fullRange)
            }
            let activeFreqMatches = filterRetractedMentions(
                rawFreqMatches,
                in: normalizedReply,
                rangeOf: { $0.range },
                hasKindReplacementAfterCorrection: { after in
                    !extractVHFComFrequenciesKHz(from: after).isEmpty
                }
            )
            return activeFreqMatches.contains {
                $0.khz == expectedKHz
                    && !isMatchRefused(in: normalizedReply, matchRange: $0.range)
                    && !isRequestOrQuery(in: normalizedReply, matchRange: $0.range)
            }
        case .altitude:
            let parts = token.value.split(separator: ":", maxSplits: 1).map(String.init)
            let expectedDirection: String?
            let baseValue: String
            if parts.count == 2 && (parts[0] == "climb" || parts[0] == "descend") {
                expectedDirection = parts[0]
                baseValue = parts[1]
            } else {
                expectedDirection = nil
                baseValue = token.value
            }

            let altPattern: String
            if baseValue.hasPrefix("flight level ") {
                let digits = String(baseValue.dropFirst("flight level ".count))
                let escapedDigits = NSRegularExpression.escapedPattern(for: digits)
                altPattern = "\\b(?:(?:(climb|descend)(?:ing)?|maintain(?:ing)?)\\s+(?:(?:and\\s+)?maintain(?:ing)?\\s+|to\\s+)?)?(?:flight\\s+level|fl)\\s*\(escapedDigits)(?![0-9a-z]|\\.\\d|\\s*(?:\(Self.nonAltitudeUnitPattern)|feet|ft|msl)\\b)"
            } else {
                let escapedBase = NSRegularExpression.escapedPattern(for: baseValue)
                let nonAltitudeUnitLookahead = "(?![0-9a-z]|\\.\\d|\\s*\(Self.nonAltitudeUnitPattern)\\b)"
                altPattern = "(?:\\b(?:(climb|descend)(?:ing)?(?:\\s+(?:(?:and\\s+)?maintain(?:ing)?|to|for))?|maintain(?:ing)?|altitude|to|for|at)\\s+\(escapedBase)\(nonAltitudeUnitLookahead)|(?<![0-9a-z.])\(escapedBase)\\s*(?:feet|ft|msl)\\b|(?<!\\bsquawk\\s)(?<!\\bsquawking\\s)(?<!\\btransponder\\s)(?<!\\bheading\\s)(?<!\\bhdg\\s)(?<!\\bfly\\s)(?<!\\bturn\\s)(?<!\\bleft\\s)(?<!\\bright\\s)(?<!\\brunway\\s)(?<!\\brwy\\s)(?<!\\baltimeter\\s)(?<!\\bspeed\\s)(?<!\\bairspeed\\s)(?<!\\bflight\\slevel\\s)(?<!\\bfl\\s)(?<![0-9a-z.])\(escapedBase)\(nonAltitudeUnitLookahead))"
            }
            guard let altRegex = try? NSRegularExpression(pattern: altPattern, options: [.caseInsensitive]) else {
                return false
            }
            let altRange = NSRange(normalizedReply.startIndex..<normalizedReply.endIndex, in: normalizedReply)
            let rawAltMatches = altRegex.matches(in: normalizedReply, options: [], range: altRange).compactMap { match -> (range: Range<String.Index>, direction: String?)? in
                guard let fullRange = Range(match.range, in: normalizedReply) else { return nil }
                let capturedDir = match.numberOfRanges >= 2
                    ? Range(match.range(at: 1), in: normalizedReply).map { normalizedReply[$0].lowercased() }
                    : nil
                let direction = capturedDir ?? Self.inferredLocalVerticalDirection(before: fullRange.lowerBound, in: normalizedReply)
                return (fullRange, direction)
            }
            let activeAltMatches = filterRetractedMentions(
                rawAltMatches,
                in: normalizedReply,
                rangeOf: { $0.range },
                hasKindReplacementAfterCorrection: { after in
                    let nsRange = NSRange(after.startIndex..<after.endIndex, in: after)
                    return Self.anyAltitudeMentionRegex.firstMatch(in: after, options: [], range: nsRange) != nil
                }
            )
            return activeAltMatches.contains { item in
                guard !Self.isPassingOrDepartingAltitude(in: normalizedReply, matchRange: item.range),
                      !isMatchRefused(in: normalizedReply, matchRange: item.range),
                      !isRequestOrQuery(in: normalizedReply, matchRange: item.range) else {
                    return false
                }
                if let expectedDirection, let actualDirection = item.direction {
                    return actualDirection == expectedDirection
                }
                return true
            }
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(normalizedReply.startIndex..<normalizedReply.endIndex, in: normalizedReply)
        let rawMatches = regex.matches(in: normalizedReply, options: [], range: range).compactMap { match -> Range<String.Index>? in
            Range(match.range, in: normalizedReply)
        }
        let replacementRegex = (token.kind == .squawk) ? Self.anySquawkMentionRegex : Self.anyAltitudeMentionRegex
        let activeMatches = filterRetractedMentions(
            rawMatches,
            in: normalizedReply,
            rangeOf: { $0 },
            hasKindReplacementAfterCorrection: { after in
                let nsRange = NSRange(after.startIndex..<after.endIndex, in: after)
                return replacementRegex.firstMatch(in: after, options: [], range: nsRange) != nil
            }
        )
        return activeMatches.contains {
            !isMatchRefused(in: normalizedReply, matchRange: $0)
                && !isRequestOrQuery(in: normalizedReply, matchRange: $0)
        }
    }

    func calculateReadbackAccuracy(
        segments: [TranscriptSegmentRecord],
        ownAircraftTail: String? = nil
    ) -> Double? {
        let usable = scorableSegments(segments)
        guard usable.count >= 2 else { return nil }

        var pairScores: [Double] = []
        for i in 0..<usable.count {
            let atcSeg = usable[i]
            guard speaker(of: atcSeg) == .atc else { continue }
            if Self.isAddressedToOtherAircraft(atcSeg.text, ownAircraftTail: ownAircraftTail) {
                continue
            }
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
                    if SpeakerMapper.hasConflictingExplicitCallsigns(atcText: atcSeg.text, replyText: candidate.text)
                        || Self.isAddressedToOtherAircraft(candidate.text, ownAircraftTail: ownAircraftTail) {
                        continue
                    }
                    matchedPilot = candidate
                    break
                }
                if gap > Self.readbackSearchWindowSeconds { break }
            }

            guard let pilotSeg = matchedPilot else { continue }
            let maskedPilotText = SpeakerMapper.maskingCallsigns(in: pilotSeg.text)
            let normalizedReply = Self.resolveBareNumericCorrections(
                in: Self.normalizeForClearanceMatch(maskedPilotText)
            )
            let hitCount = expectedTokens.filter { Self.matchesReadback($0, in: normalizedReply) }.count
            pairScores.append((Double(hitCount) / Double(expectedTokens.count)) * 100.0)
        }

        guard !pairScores.isEmpty else { return nil }
        return pairScores.reduce(0.0, +) / Double(pairScores.count)
    }

    func calculateResponseLatency(
        segments: [TranscriptSegmentRecord],
        ownAircraftTail: String? = nil
    ) -> Double? {
        let usable = scorableSegments(segments)
        guard usable.count >= 2 else { return nil }

        var latencies: [Double] = []
        for i in 0..<(usable.count - 1) {
            let atcSeg = usable[i]
            guard speaker(of: atcSeg) == .atc else { continue }
            if Self.isAddressedToOtherAircraft(atcSeg.text, ownAircraftTail: ownAircraftTail) {
                continue
            }
            for j in (i + 1)..<usable.count {
                let candidate = usable[j]
                let candidateRole = speaker(of: candidate)
                let latency = candidate.audioStartTime - atcSeg.audioEndTime
                if latency > Self.plausibleReplyWindow.upperBound { break }
                if candidateRole == .unknown {
                    if SpeakerMapper.hasConflictingExplicitCallsigns(atcText: atcSeg.text, replyText: candidate.text)
                        || Self.isAddressedToOtherAircraft(candidate.text, ownAircraftTail: ownAircraftTail) {
                        continue
                    }
                    break
                }
                guard candidateRole == .pilot else { break }
                if SpeakerMapper.hasConflictingExplicitCallsigns(atcText: atcSeg.text, replyText: candidate.text)
                    || Self.isAddressedToOtherAircraft(candidate.text, ownAircraftTail: ownAircraftTail) {
                    continue
                }
                if Self.plausibleReplyWindow.contains(latency) {
                    latencies.append(latency)
                }
                break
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
        let brevity = calculateBrevity(segments: segments, ownAircraftTail: ownAircraftTail)
        let phraseology = calculatePhraseology(segments: segments, ownAircraftTail: ownAircraftTail)
        let readback = calculateReadbackAccuracy(segments: segments, ownAircraftTail: ownAircraftTail)
        let latency = calculateResponseLatency(segments: segments, ownAircraftTail: ownAircraftTail)

        var weightedSum = 0.0
        var totalWeight = 0.0
        if let brevity { weightedSum += brevity * 0.20; totalWeight += 0.20 }
        if let phraseology { weightedSum += phraseology * 0.30; totalWeight += 0.30 }
        if let readback { weightedSum += readback * 0.35; totalWeight += 0.35 }
        if let latency { weightedSum += latency * 0.15; totalWeight += 0.15 }

        let overall: Double? = totalWeight > 0 ? (weightedSum / totalWeight) : nil
        let usable = scorableSegments(segments)
        let pilotCount = ownshipPilotSegments(segments, ownAircraftTail: ownAircraftTail).count
        let atcCount = usable.filter {
            speaker(of: $0) == .atc && !Self.isAddressedToOtherAircraft($0.text, ownAircraftTail: ownAircraftTail)
        }.count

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
