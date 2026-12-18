//
//  TimedGestureParsing.swift
//  leanring-buddy
//
//  Claude writes pointing and drawing tags right after the sentence that
//  mentions the thing. This file parses them out of a reply together with the
//  index of the sentence each one follows, converts them to screen positions,
//  and applies each one when the voice reaches that sentence.
//

import CoreGraphics
import Foundation

/// One pointing or drawing tag, with the sentence it follows.
struct TimedGesture: Equatable {
    enum Kind: Equatable {
        case point(coordinate: CGPoint, label: String?, screenNumber: Int?)
        case drawing(CompanionManager.DrawingTag)
    }

    /// Index into the reply's sentences, as split by `splitTextIntoSentences`,
    /// which is also how the voice splits them.
    let sentenceIndex: Int
    let kind: Kind
}

struct TimedGestureParseResult {
    /// The response text with every gesture tag removed — this is what gets spoken.
    let spokenText: String
    /// The valid gestures in order of appearance.
    let gestures: [TimedGesture]
}

/// A gesture converted to global AppKit screen coordinates, waiting for the
/// voice to reach its sentence.
struct ScreenGesture {
    enum Kind {
        case pointer(screenLocation: CGPoint, displayFrame: CGRect)
        case shape(DrawnShape)
    }

    let sentenceIndex: Int
    let kind: Kind
}

extension CompanionManager {

    /// The most pointer flights for one response; extra tags are dropped.
    static let maximumPointCount = 5

    // MARK: - Parsing

    /// Finds every [POINT:...], [CIRCLE:...], [BOX:...] and [ARROW:...] tag
    /// anywhere in the response, removes all of them (including [POINT:none])
    /// from the spoken text, and returns the valid ones. Malformed tags and
    /// tags over the caps are removed too but produce no gesture.
    static func parseTimedGestures(from responseText: String) -> TimedGestureParseResult {
        let anyGestureTagPattern = #"\[(POINT|CIRCLE|BOX|ARROW):([^\]]*)\]"#

        guard let anyGestureTagRegex = try? NSRegularExpression(pattern: anyGestureTagPattern, options: []) else {
            return TimedGestureParseResult(spokenText: responseText, gestures: [])
        }

        let fullTextRange = NSRange(responseText.startIndex..., in: responseText)
        let tagMatches = anyGestureTagRegex.matches(in: responseText, range: fullTextRange)

        var gestures: [TimedGesture] = []
        var pointCount = 0
        var shapeCount = 0
        var spokenTextBeforeTag = ""
        var textStartIndex = responseText.startIndex

        for tagMatch in tagMatches {
            guard let tagRange = Range(tagMatch.range, in: responseText) else { continue }

            spokenTextBeforeTag += responseText[textStartIndex..<tagRange.lowerBound]
            textStartIndex = tagRange.upperBound

            guard let tagName = capturedText(in: tagMatch, groupIndex: 1, of: responseText),
                  let tagBody = capturedText(in: tagMatch, groupIndex: 2, of: responseText) else {
                continue
            }

            // The tag follows the last sentence of the text before it
            let sentenceCountBeforeTag = splitTextIntoSentences(spokenTextBeforeTag).count
            let sentenceIndex = max(0, sentenceCountBeforeTag - 1)

            if tagName == "POINT" {
                guard pointCount < maximumPointCount,
                      let pointKind = makePointGestureKind(fromTagBody: tagBody) else {
                    continue
                }
                gestures.append(TimedGesture(sentenceIndex: sentenceIndex, kind: pointKind))
                pointCount += 1
            } else {
                guard shapeCount < maximumDrawnShapeCount,
                      let drawingTag = makeDrawingTag(tagName: tagName, tagBody: tagBody) else {
                    continue
                }
                gestures.append(TimedGesture(sentenceIndex: sentenceIndex, kind: .drawing(drawingTag)))
                shapeCount += 1
            }
        }

        spokenTextBeforeTag += responseText[textStartIndex...]

        // A removed tag leaves the spaces on both sides of it
        let spokenTextWithSingleSpaces = spokenTextBeforeTag.replacingOccurrences(
            of: #"[ \t]{2,}"#,
            with: " ",
            options: .regularExpression
        )
        let spokenText = spokenTextWithSingleSpaces.trimmingCharacters(in: .whitespacesAndNewlines)

        return TimedGestureParseResult(spokenText: spokenText, gestures: gestures)
    }

    /// Parses "x,y", "x,y:label" or "x,y:label:screenN". "none" and anything
    /// else gives nil, which means nothing to point at.
    private static func makePointGestureKind(fromTagBody tagBody: String) -> TimedGesture.Kind? {
        // The label may not be just "screenN", so "x,y:screen2" reads as a screen number
        let pointBodyPattern = #"^(\d+)\s*,\s*(\d+)(?::((?!screen\d+$)[^:\s][^:]*?))?(?::screen(\d+))?$"#
        let trimmedTagBody = tagBody.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let pointBodyRegex = try? NSRegularExpression(pattern: pointBodyPattern, options: []),
              let bodyMatch = pointBodyRegex.firstMatch(
                in: trimmedTagBody,
                range: NSRange(trimmedTagBody.startIndex..., in: trimmedTagBody)
              ),
              let xText = capturedText(in: bodyMatch, groupIndex: 1, of: trimmedTagBody),
              let yText = capturedText(in: bodyMatch, groupIndex: 2, of: trimmedTagBody),
              let x = Double(xText),
              let y = Double(yText) else {
            return nil
        }

        let label = capturedText(in: bodyMatch, groupIndex: 3, of: trimmedTagBody)?
            .trimmingCharacters(in: .whitespaces)
        let screenNumber = capturedText(in: bodyMatch, groupIndex: 4, of: trimmedTagBody).flatMap { Int($0) }
        return .point(coordinate: CGPoint(x: x, y: y), label: label, screenNumber: screenNumber)
    }

    /// Parses the body of a CIRCLE, BOX or ARROW tag, or returns nil if it is malformed.
    static func makeDrawingTag(tagName: String, tagBody: String) -> DrawingTag? {
        // Body is "numbers", then an optional ":label", then an optional ":screenN"
        let tagBodyPattern = #"^([\d\s,]+?)(?::([^:\s][^:]*?))?(?::screen(\d+))?$"#

        guard let tagBodyRegex = try? NSRegularExpression(pattern: tagBodyPattern, options: []) else {
            return nil
        }

        let tagBodyRange = NSRange(tagBody.startIndex..., in: tagBody)
        guard let bodyMatch = tagBodyRegex.firstMatch(in: tagBody, range: tagBodyRange),
              let numbersText = capturedText(in: bodyMatch, groupIndex: 1, of: tagBody) else {
            return nil
        }

        let numbers = numbersText
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !numbers.contains(where: { $0 == nil }) else { return nil }
        let coordinates = numbers.compactMap { $0 }.map { CGFloat($0) }

        guard let kind = makeDrawnShapeKind(tagName: tagName, coordinates: coordinates) else { return nil }

        let label = capturedText(in: bodyMatch, groupIndex: 2, of: tagBody)?
            .trimmingCharacters(in: .whitespaces)
        let screenNumber = capturedText(in: bodyMatch, groupIndex: 3, of: tagBody).flatMap { Int($0) }
        return DrawingTag(kind: kind, label: label, screenNumber: screenNumber)
    }

    // MARK: - Screen Positions

    /// Converts each gesture from screenshot pixels to global AppKit coordinates.
    /// A gesture on a screen that does not exist is dropped.
    static func makeScreenGestures(
        from timedGestures: [TimedGesture],
        screenCaptures: [CompanionScreenCapture]
    ) -> [ScreenGesture] {
        return timedGestures.compactMap { timedGesture in
            switch timedGesture.kind {
            case .point(let coordinate, _, let screenNumber):
                guard let screenCapture = pickScreenCapture(screenNumber: screenNumber, from: screenCaptures) else {
                    return nil
                }
                let screenLocation = convertScreenshotPointToGlobalAppKitPoint(
                    coordinate,
                    screenCapture: screenCapture
                )
                return ScreenGesture(
                    sentenceIndex: timedGesture.sentenceIndex,
                    kind: .pointer(screenLocation: screenLocation, displayFrame: screenCapture.displayFrame)
                )
            case .drawing(let drawingTag):
                guard let drawnShape = makeDrawnShape(from: drawingTag, screenCaptures: screenCaptures) else {
                    return nil
                }
                return ScreenGesture(sentenceIndex: timedGesture.sentenceIndex, kind: .shape(drawnShape))
            }
        }
    }

    // MARK: - Applying

    /// Applies, in order, every waiting gesture whose sentence has started
    /// playing. `startedSentenceCount` is how many sentences the voice has
    /// started; pass `Int.max` to apply everything that is left.
    func applyTimedGesturesReached(startedSentenceCount: Int) {
        while let nextGesture = pendingTimedGestures.first,
              nextGesture.sentenceIndex < startedSentenceCount {
            pendingTimedGestures.removeFirst()

            switch nextGesture.kind {
            case .pointer(let screenLocation, let displayFrame):
                // The spinner (processing state) hides the blue triangle, so the state
                // must leave processing before the target is set, or the flight is invisible.
                if voiceState == .processing {
                    voiceState = .idle
                }
                detectedElementScreenLocation = screenLocation
                detectedElementDisplayFrame = displayFrame
            case .shape(let drawnShape):
                drawnShapes.append(drawnShape)
            }
        }
    }
}
