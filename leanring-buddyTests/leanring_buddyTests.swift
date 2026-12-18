//
//  leanring_buddyTests.swift
//  leanring-buddyTests
//
//  Created by thorfinn on 3/2/26.
//

import Foundation
import Testing
@testable import leanring_buddy

struct leanring_buddyTests {

    @Test func firstPermissionRequestUsesSystemPromptOnly() async throws {
        let presentationDestination = WindowPositionManager.permissionRequestPresentationDestination(
            hasPermissionNow: false,
            hasAttemptedSystemPrompt: false
        )

        #expect(presentationDestination == .systemPrompt)
    }

    @Test func repeatedPermissionRequestOpensSystemSettings() async throws {
        let presentationDestination = WindowPositionManager.permissionRequestPresentationDestination(
            hasPermissionNow: false,
            hasAttemptedSystemPrompt: true
        )

        #expect(presentationDestination == .systemSettings)
    }

    @Test func knownGrantedScreenRecordingPermissionSkipsTheGate() async throws {
        let shouldTreatPermissionAsGranted = WindowPositionManager.shouldTreatScreenRecordingPermissionAsGrantedForSessionLaunch(
            hasScreenRecordingPermissionNow: false,
            hasPreviouslyConfirmedScreenRecordingPermission: true
        )

        #expect(shouldTreatPermissionAsGranted)
    }

    @Test func claudeCLIInputFoldsHistoryIntoOneUserMessageLine() async throws {
        let contentBlocks = ClaudeAPI.buildContentBlocks(
            images: [(data: Data([0x89, 0x50, 0x4E, 0x47, 0x00]), label: "screen 1")],
            conversationHistory: [(userPlaceholder: "hi", assistantResponse: "hello")],
            userPrompt: "what is this?"
        )
        let standardInputLine = try ClaudeAPI.makeStandardInputLine(contentBlocks: contentBlocks)

        let lineText = String(decoding: standardInputLine, as: UTF8.self)
        #expect(lineText.hasSuffix("\n"))
        #expect(lineText.dropLast().contains("\n") == false)

        let parsedLine = try JSONSerialization.jsonObject(with: standardInputLine) as? [String: Any]
        let message = parsedLine?["message"] as? [String: Any]
        let parsedContentBlocks = message?["content"] as? [[String: Any]] ?? []
        let blockTypes = parsedContentBlocks.compactMap { $0["type"] as? String }

        #expect(parsedLine?["type"] as? String == "user")
        #expect(blockTypes == ["text", "image", "text", "text"])
        #expect(parsedContentBlocks[0]["text"] as? String == "Earlier in this conversation:\nUser: hi\nYou: hello")
        let imageSource = parsedContentBlocks[1]["source"] as? [String: Any]
        #expect(imageSource?["media_type"] as? String == "image/png")
        #expect(parsedContentBlocks[3]["text"] as? String == "what is this?")
    }

    @Test func claudeCLIOutputParsingReadsTextDeltasAndResult() async throws {
        let textDeltaLine = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}}"#
        let resultLine = #"{"type":"result","is_error":false,"result":"Hello"}"#
        let errorResultLine = #"{"type":"result","is_error":true,"result":"Not logged in"}"#
        let systemLine = #"{"type":"system","subtype":"init"}"#

        #expect(ClaudeAPI.parseOutputLine(textDeltaLine) == .textDelta("Hel"))
        #expect(ClaudeAPI.parseOutputLine(resultLine) == .result(text: "Hello", isError: false))
        #expect(ClaudeAPI.parseOutputLine(errorResultLine) == .result(text: "Not logged in", isError: true))
        #expect(ClaudeAPI.parseOutputLine(systemLine) == .ignored)
        #expect(ClaudeAPI.parseOutputLine("not json") == .ignored)
    }

    @Test func drawingTagParserReadsCircleBoxAndArrowWithOptionalLabelAndScreen() async throws {
        let responseText = "look here [CIRCLE:100,200,40:logo] and here [BOX:10,20,310,120:toolbar:screen2] then [ARROW:5,6,70,80]"
        let parseResult = CompanionManager.parseDrawingTags(from: responseText)

        let expectedDrawingTags = [
            CompanionManager.DrawingTag(
                kind: .circle(center: CGPoint(x: 100, y: 200), radius: 40),
                label: "logo",
                screenNumber: nil
            ),
            CompanionManager.DrawingTag(
                kind: .box(rect: CGRect(x: 10, y: 20, width: 300, height: 100)),
                label: "toolbar",
                screenNumber: 2
            ),
            CompanionManager.DrawingTag(
                kind: .arrow(start: CGPoint(x: 5, y: 6), end: CGPoint(x: 70, y: 80)),
                label: nil,
                screenNumber: nil
            )
        ]

        #expect(parseResult.drawingTags == expectedDrawingTags)
        #expect(parseResult.spokenText == "look here  and here  then")
    }

    @Test func drawingTagParserDropsMalformedTagsFromSpokenTextAndDrawsNothing() async throws {
        let responseText = "check this [CIRCLE:100,200] and [BOX:1,2,3,x] and [ARROW:1,2,3,4,5]"
        let parseResult = CompanionManager.parseDrawingTags(from: responseText)

        #expect(parseResult.drawingTags.isEmpty)
        #expect(parseResult.spokenText == "check this  and  and")
    }

    @Test func drawingTagParserKeepsAtMostFiveShapes() async throws {
        let sixCircleTags = (1...6).map { "[CIRCLE:\($0),\($0),10]" }.joined()
        let parseResult = CompanionManager.parseDrawingTags(from: "hello " + sixCircleTags)

        #expect(parseResult.drawingTags.count == 5)
        #expect(parseResult.spokenText == "hello")
    }

    @Test func pointTagStillParsesAfterDrawingTagsAreRemoved() async throws {
        let responseText = "see the toolbar. [BOX:10,20,310,120:toolbar] [POINT:285,11:source control:screen2]"
        let drawingParseResult = CompanionManager.parseDrawingTags(from: responseText)
        let pointParseResult = CompanionManager.parsePointingCoordinates(from: drawingParseResult.spokenText)

        #expect(drawingParseResult.drawingTags.count == 1)
        #expect(pointParseResult.spokenText == "see the toolbar.")
        #expect(pointParseResult.coordinate == CGPoint(x: 285, y: 11))
        #expect(pointParseResult.elementLabel == "source control")
        #expect(pointParseResult.screenNumber == 2)
    }

    @Test func sentenceSplitterSeparatesSentencesAndTrimsWhitespace() async throws {
        let sentences = splitTextIntoSentences("  First one here. Is this the second?  And a third!\n")

        #expect(sentences == ["First one here.", "Is this the second?", "And a third!"])
    }

    @Test func sentenceSplitterKeepsAbbreviationsInsideASentence() async throws {
        let sentences = splitTextIntoSentences("Use a shortcut, e.g. command c. Then paste it.")

        #expect(sentences == ["Use a shortcut, e.g. command c.", "Then paste it."])
    }

    @Test func sentenceSplitterReturnsNothingForEmptyOrBlankText() async throws {
        #expect(splitTextIntoSentences("").isEmpty)
        #expect(splitTextIntoSentences("  \n ").isEmpty)
    }

    @Test func sentenceSplitterReturnsTextWithoutPunctuationAsOneSentence() async throws {
        #expect(splitTextIntoSentences("just some words") == ["just some words"])
    }

    @Test func pipeLineSplitterJoinsALineSplitAcrossChunks() async throws {
        var pendingData = Data("hel".utf8)
        let linesAfterFirstChunk = extractCompleteLines(from: &pendingData)
        #expect(linesAfterFirstChunk.isEmpty)

        pendingData.append(Data("lo\nwor".utf8))
        let linesAfterSecondChunk = extractCompleteLines(from: &pendingData)
        #expect(linesAfterSecondChunk == ["hello"])
        #expect(String(decoding: pendingData, as: UTF8.self) == "wor")
    }

    @Test func pipeLineSplitterReturnsMultipleLinesFromOneChunk() async throws {
        var pendingData = Data("one\ntwo\n\nthree\n".utf8)
        let completeLines = extractCompleteLines(from: &pendingData)

        #expect(completeLines == ["one", "two", "", "three"])
        #expect(pendingData.isEmpty)
    }

    @Test func pipeLineSplitterKeepsFinalLineWithoutNewlineForEndOfFile() async throws {
        var pendingData = Data("first\nlast".utf8)
        let completeLines = extractCompleteLines(from: &pendingData)

        #expect(completeLines == ["first"])
        #expect(extractFinalPartialLine(from: pendingData) == "last")
        #expect(extractFinalPartialLine(from: Data()) == nil)
    }

    @Test func pipeLineSplitterKeepsMultiByteCharacterSplitAcrossChunks() async throws {
        let wholeLineData = Data("café\n".utf8)
        let splitIndex = wholeLineData.count - 2
        var pendingData = Data(wholeLineData[0..<splitIndex])
        #expect(extractCompleteLines(from: &pendingData).isEmpty)

        pendingData.append(wholeLineData[splitIndex...])
        #expect(extractCompleteLines(from: &pendingData) == ["café"])
    }

    // MARK: - Transcript Card Corner Placement

    private let transcriptCardTestScreenRect = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private let transcriptCardTestCardSize = CGSize(width: 360, height: 200)

    @Test func transcriptCardStaysInItsCornerWhenNothingBlocksIt() async throws {
        let farAwayObstacle = CGRect(x: 100, y: 300, width: 200, height: 200)

        let chosenCorner = chooseTranscriptCardCorner(
            screenRect: transcriptCardTestScreenRect,
            cardSize: transcriptCardTestCardSize,
            currentCorner: .bottomRight,
            obstacleRects: [farAwayObstacle]
        )

        #expect(chosenCorner == .bottomRight)
    }

    @Test func transcriptCardMovesToTheNearestClearCornerWhenBlocked() async throws {
        let obstacleOnBottomRight = CGRect(x: 700, y: 50, width: 100, height: 100)

        let chosenCorner = chooseTranscriptCardCorner(
            screenRect: transcriptCardTestScreenRect,
            cardSize: transcriptCardTestCardSize,
            currentCorner: .bottomRight,
            obstacleRects: [obstacleOnBottomRight]
        )

        // The top right corner is closer to the bottom right than the bottom left is.
        #expect(chosenCorner == .topRight)

        let obstacleOnWholeRightSide = CGRect(x: 600, y: 0, width: 400, height: 800)
        let cornerWhenRightSideIsBlocked = chooseTranscriptCardCorner(
            screenRect: transcriptCardTestScreenRect,
            cardSize: transcriptCardTestCardSize,
            currentCorner: .bottomRight,
            obstacleRects: [obstacleOnWholeRightSide]
        )

        #expect(cornerWhenRightSideIsBlocked == .bottomLeft)
    }

    @Test func transcriptCardPicksTheCornerWithTheLeastOverlapWhenEveryCornerIsBlocked() async throws {
        let obstacles = [
            CGRect(x: 0, y: 0, width: 1000, height: 230),
            CGRect(x: 600, y: 560, width: 400, height: 100),
            CGRect(x: 0, y: 560, width: 400, height: 240)
        ]

        let chosenCorner = chooseTranscriptCardCorner(
            screenRect: transcriptCardTestScreenRect,
            cardSize: transcriptCardTestCardSize,
            currentCorner: .bottomRight,
            obstacleRects: obstacles
        )

        #expect(chosenCorner == .topRight)
    }

    @Test func transcriptCardObstaclesCoverThePointerTargetAndDrawnShapesWithAMargin() async throws {
        let circleShape = DrawnShape(
            kind: .circle(center: CGPoint(x: 300, y: 300), radius: 50),
            label: nil,
            displayFrame: transcriptCardTestScreenRect
        )

        let obstacleRects = transcriptCardObstacleRects(
            pointerTargetScreenLocation: CGPoint(x: 500, y: 400),
            drawnShapes: [circleShape]
        )

        #expect(obstacleRects == [
            CGRect(x: 416, y: 316, width: 168, height: 168),
            CGRect(x: 226, y: 226, width: 148, height: 148)
        ])
        #expect(transcriptCardObstacleRects(pointerTargetScreenLocation: nil, drawnShapes: []).isEmpty)
    }

    @Test func captionRevealShowsNothingBeforeTheSentenceStartsAndAllOfItAfter() async throws {
        let sentence = "The totals row is highlighted."

        #expect(revealedPrefix(ofSentence: sentence, playbackProgress: 0) == "")
        #expect(revealedPrefix(ofSentence: sentence, playbackProgress: -0.5) == "")
        #expect(revealedPrefix(ofSentence: sentence, playbackProgress: 1) == sentence)
        #expect(revealedPrefix(ofSentence: sentence, playbackProgress: 1.5) == sentence)
    }

    @Test func captionRevealMidwayEndsOnAWordBoundary() async throws {
        let sentence = "one two three four"

        let revealedWordsAtEachStep = stride(from: 0.05, to: 1.0, by: 0.05).map { playbackProgress in
            revealedPrefix(ofSentence: sentence, playbackProgress: playbackProgress)
        }
        let allowedPrefixes = ["one", "one two", "one two three", "one two three four"]

        for revealedWords in revealedWordsAtEachStep {
            #expect(allowedPrefixes.contains(revealedWords))
        }
        #expect(revealedPrefix(ofSentence: sentence, playbackProgress: 0.4) == "one two")
    }

    @Test func captionRevealWeighsWordsByTheirCharacterCount() async throws {
        let sentence = "a extraordinarily b"

        // Half of the audio has played, which is about character 9 of 19: inside
        // the long word, so the short word after it has not been reached yet.
        let revealedAtHalfway = revealedPrefix(ofSentence: sentence, playbackProgress: 0.5)
        #expect(revealedAtHalfway == "a extraordinarily")

        // The last short word starts at character 18 of 19, so it arrives only at the very end.
        let revealedJustBeforeTheEnd = revealedPrefix(ofSentence: sentence, playbackProgress: 0.9)
        #expect(revealedJustBeforeTheEnd == "a extraordinarily")
        #expect(revealedPrefix(ofSentence: sentence, playbackProgress: 0.99) == sentence)
    }

}
