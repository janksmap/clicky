//
//  leanring_buddyTests.swift
//  leanring-buddyTests
//
//  Created by thorfinn on 3/2/26.
//

import CoreGraphics
import Foundation
import Testing
@testable import leanring_buddy

@MainActor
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

    @Test func gestureParserReadsCircleBoxAndArrowWithOptionalLabelAndScreen() async throws {
        let responseText = "look here [CIRCLE:100,200,40:logo] and here [BOX:10,20,310,120:toolbar:screen2] then [ARROW:5,6,70,80]"
        let parseResult = CompanionManager.parseTimedGestures(from: responseText)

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

        let expectedKinds = expectedDrawingTags.map { TimedGesture.Kind.drawing($0) }
        #expect(parseResult.gestures.map { $0.kind } == expectedKinds)
        #expect(parseResult.spokenText == "look here and here then")
    }

    @Test func gestureParserDropsMalformedTagsFromSpokenTextAndDrawsNothing() async throws {
        let responseText = "check this [CIRCLE:100,200] and [BOX:1,2,3,x] and [ARROW:1,2,3,4,5] and [POINT:oops]"
        let parseResult = CompanionManager.parseTimedGestures(from: responseText)

        #expect(parseResult.gestures.isEmpty)
        #expect(parseResult.spokenText == "check this and and and")
    }

    @Test func gestureParserKeepsAtMostFiveShapesAndFivePoints() async throws {
        let sixCircleTags = (1...6).map { "[CIRCLE:\($0),\($0),10]" }.joined()
        let shapeParseResult = CompanionManager.parseTimedGestures(from: "hello " + sixCircleTags)
        #expect(shapeParseResult.gestures.count == 5)
        #expect(shapeParseResult.spokenText == "hello")

        let sevenPointTags = (1...7).map { "[POINT:\($0),\($0):thing]" }.joined()
        let pointParseResult = CompanionManager.parseTimedGestures(from: "hello " + sevenPointTags)
        #expect(pointParseResult.gestures.count == 5)
        #expect(pointParseResult.spokenText == "hello")
    }

    @Test func gestureParserReadsPointCoordinateLabelAndScreen() async throws {
        let parseResult = CompanionManager.parseTimedGestures(from: "see the toolbar. [POINT:285,11:source control:screen2]")

        let expectedKind = TimedGesture.Kind.point(coordinate: CGPoint(x: 285, y: 11), label: "source control", screenNumber: 2)
        #expect(parseResult.gestures == [TimedGesture(sentenceIndex: 0, kind: expectedKind)])
        #expect(parseResult.spokenText == "see the toolbar.")
    }

    @Test func gestureParserGivesEachTagTheIndexOfTheSentenceItFollows() async throws {
        let responseText = "open the menu. [POINT:10,20:menu] then pick save. [POINT:30,40:save] you are done. [BOX:1,2,3,4]"
        let parseResult = CompanionManager.parseTimedGestures(from: responseText)

        #expect(parseResult.gestures.map { $0.sentenceIndex } == [0, 1, 2])
        #expect(parseResult.spokenText == "open the menu. then pick save. you are done.")
        #expect(splitTextIntoSentences(parseResult.spokenText).count == 3)
    }

    @Test func gestureParserStripsPointNoneAndLeavesNoTagsInTheSpokenText() async throws {
        let parseResult = CompanionManager.parseTimedGestures(from: "html is a markup language. [POINT:none]")

        #expect(parseResult.gestures.isEmpty)
        #expect(parseResult.spokenText == "html is a markup language.")
    }

    @Test func gestureParserPutsATagAtTheStartOnTheFirstSentence() async throws {
        let parseResult = CompanionManager.parseTimedGestures(from: "[POINT:5,6:thing] this one first. and then this.")

        #expect(parseResult.gestures.map { $0.sentenceIndex } == [0])
        #expect(parseResult.spokenText == "this one first. and then this.")
    }

    @Test func pointTagStillParsesForTheOnboardingDemo() async throws {
        let pointParseResult = CompanionManager.parsePointingCoordinates(from: "see the toolbar. [POINT:285,11:source control:screen2]")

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

    // MARK: - Agent Mode

    @Test func actTagIsReadAnywhereAndRemovedFromSpokenText() async throws {
        let responseText = "sure, that takes a few clicks. want me to do that for you? [ACT:turn on dark mode] [POINT:10,20:settings]"
        let parseResult = CompanionManager.parseAgentActTag(from: responseText)

        #expect(parseResult.taskDescription == "turn on dark mode")
        #expect(parseResult.spokenText == "sure, that takes a few clicks. want me to do that for you?  [POINT:10,20:settings]")
    }

    @Test func actTagParserLeavesTextWithoutATagUntouched() async throws {
        let parseResult = CompanionManager.parseAgentActTag(from: "html is a markup language. [POINT:none]")

        #expect(parseResult.taskDescription == nil)
        #expect(parseResult.spokenText == "html is a markup language. [POINT:none]")
    }

    @Test func agentReplyParserReadsEachActionKind() async throws {
        let clickTarget = AgentScreenTarget(screenshotPoint: CGPoint(x: 120, y: 340), label: "save button", screenNumber: 2)
        let plainTarget = AgentScreenTarget(screenshotPoint: CGPoint(x: 5, y: 6), label: nil, screenNumber: nil)
        let screenOnlyTarget = AgentScreenTarget(screenshotPoint: CGPoint(x: 7, y: 8), label: nil, screenNumber: 2)

        let expectedActionsByReply: [(String, AgentStepAction)] = [
            ("clicking save. [CLICK:120,340:save button:screen2]", .click(clickTarget)),
            ("opening it. [DOUBLECLICK:5,6]", .doubleClick(plainTarget)),
            ("clicking. [CLICK:7,8:screen2]", .click(screenOnlyTarget)),
            ("typing the name. [TYPE:hello world]", .type("hello world")),
            ("opening the address bar. [KEY:cmd+l]", .key("cmd+l")),
            ("scrolling down. [SCROLL:300,400:down]", .scroll(AgentScreenTarget(screenshotPoint: CGPoint(x: 300, y: 400), label: nil, screenNumber: nil), scrollsUp: false)),
            ("scrolling up. [SCROLL:300,400:up:screen2]", .scroll(AgentScreenTarget(screenshotPoint: CGPoint(x: 300, y: 400), label: nil, screenNumber: 2), scrollsUp: true)),
            ("moving the file. [DRAG:10,20,300,400:report file:screen2]", .drag(
                fromTarget: AgentScreenTarget(screenshotPoint: CGPoint(x: 10, y: 20), label: "report file", screenNumber: 2),
                toTarget: AgentScreenTarget(screenshotPoint: CGPoint(x: 300, y: 400), label: nil, screenNumber: 2)
            )),
            ("dragging. [DRAG:10,20,300,400]", .drag(
                fromTarget: AgentScreenTarget(screenshotPoint: CGPoint(x: 10, y: 20), label: nil, screenNumber: nil),
                toTarget: AgentScreenTarget(screenshotPoint: CGPoint(x: 300, y: 400), label: nil, screenNumber: nil)
            )),
            ("all set. [DONE:the file is saved]", .done("the file is saved")),
            ("can't go on. [STUCK:the page needs a password]", .stuck("the page needs a password"))
        ]

        for (replyText, expectedAction) in expectedActionsByReply {
            let parseResult = CompanionManager.parseAgentReply(from: replyText)
            #expect(parseResult.action == expectedAction)
            #expect(parseResult.confirmText == nil)
        }

        let clickReply = CompanionManager.parseAgentReply(from: "clicking save. [CLICK:120,340:save button:screen2]")
        #expect(clickReply.spokenLine == "clicking save.")
    }

    @Test func agentReplyParserReadsConfirmTagBeforeTheAction() async throws {
        let parseResult = CompanionManager.parseAgentReply(
            from: "sending the email. [CONFIRM:send the email to sam] [CLICK:900,50:send]"
        )

        #expect(parseResult.spokenLine == "sending the email.")
        #expect(parseResult.confirmText == "send the email to sam")
        #expect(parseResult.action == .click(AgentScreenTarget(screenshotPoint: CGPoint(x: 900, y: 50), label: "send", screenNumber: nil)))
    }

    @Test func agentReplyParserKeepsClosingBracketsInsideTypedText() async throws {
        let parseResult = CompanionManager.parseAgentReply(from: "typing the list. [TYPE:items[0] = [1, 2]]")

        #expect(parseResult.action == .type("items[0] = [1, 2]"))
        #expect(parseResult.spokenLine == "typing the list.")
    }

    @Test func agentReplyParserReturnsNoActionWhenTheTagIsMissingOrMalformed() async throws {
        let missingTagResult = CompanionManager.parseAgentReply(from: "i think i should click the button")
        #expect(missingTagResult.action == nil)
        #expect(missingTagResult.spokenLine == "i think i should click the button")

        let malformedTagResult = CompanionManager.parseAgentReply(from: "clicking. [CLICK:somewhere]")
        #expect(malformedTagResult.action == nil)

        let malformedDragResult = CompanionManager.parseAgentReply(from: "dragging. [DRAG:10,20:report file]")
        #expect(malformedDragResult.action == nil)
    }

    @Test func agentOfferQuestionTrimsTrailingPunctuationAndLowercasesTheFirstLetter() async throws {
        #expect(CompanionManager.makeAgentOfferQuestionText(taskDescription: "save this page as a pdf") == "want me to save this page as a pdf?")
        #expect(CompanionManager.makeAgentOfferQuestionText(taskDescription: "  Save this page as a PDF.  ") == "want me to save this page as a PDF?")
        #expect(CompanionManager.makeAgentOfferQuestionText(taskDescription: "Turn on dark mode?!") == "want me to turn on dark mode?")
    }

    @Test func answerClassifierReadsShortYesAndNoAnswers() async throws {
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("Yes.") == .allow)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("yeah, go ahead") == .allow)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("Go for it!") == .allow)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("No") == .decline)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("don't do it") == .decline)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("not now") == .decline)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("never mind") == .decline)
    }

    @Test func answerClassifierTreatsLongOrUnrelatedAnswersAsOther() async throws {
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("what time is it") == .other)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("yes but first tell me more") == .other)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("") == .other)
        #expect(CompanionManager.classifyAnswerToAgentPermissionRequest("nothing") == .other)
    }

    @Test func riskyWordCheckMatchesWholeWordsOnly() async throws {
        #expect(CompanionManager.containsRiskyWord("clicking Send"))
        #expect(CompanionManager.containsRiskyWord("moving it to the trash."))
        #expect(!CompanionManager.containsRiskyWord("opening the sender list"))
        #expect(!CompanionManager.containsRiskyWord("clicking the save button"))
    }

    @Test func keyComboParserReadsModifiersAndKey() async throws {
        let commandShiftT = ScreenActionPerformer.parseKeyCombo("cmd+shift+t")
        #expect(commandShiftT?.keyCode == 17)
        #expect(commandShiftT?.modifierFlags == [.maskCommand, .maskShift])

        let plainReturn = ScreenActionPerformer.parseKeyCombo("Return")
        #expect(plainReturn?.keyCode == 36)
        #expect(plainReturn?.modifierFlags == [])

        let optionDown = ScreenActionPerformer.parseKeyCombo("alt+down")
        #expect(optionDown?.keyCode == 125)
        #expect(optionDown?.modifierFlags == .maskAlternate)
    }

    @Test func keyComboParserRejectsUnknownKeysAndModifiers() async throws {
        #expect(ScreenActionPerformer.parseKeyCombo("cmd+banana") == nil)
        #expect(ScreenActionPerformer.parseKeyCombo("hyper+t") == nil)
        #expect(ScreenActionPerformer.parseKeyCombo("") == nil)
    }

    @Test func appKitPointConvertsToQuartzPointByFlippingTheYAxis() async throws {
        let quartzPoint = ScreenActionPerformer.quartzPoint(
            fromAppKitPoint: CGPoint(x: 300, y: 900),
            primaryDisplayHeight: 1000
        )

        #expect(quartzPoint == CGPoint(x: 300, y: 100))
    }

}
