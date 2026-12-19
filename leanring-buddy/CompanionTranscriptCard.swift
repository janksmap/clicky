//
//  CompanionTranscriptCard.swift
//  leanring-buddy
//
//  A small floating card that shows the recent conversation while Clicky
//  answers, with buttons to pause or stop the voice. It sits in a corner of
//  the screen the question was asked on and glides to another corner when
//  the blue cursor points at, or draws on, the spot it covers.
//  A separate non-activating NSPanel is used (not the click-through cursor
//  overlay) because the buttons on the card must accept clicks.
//

import AppKit
import Combine
import SwiftUI

// MARK: - Corner Placement

enum TranscriptCardCorner: CaseIterable {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft
}

/// How far the card sits from the edges of the screen's visible frame.
let transcriptCardCornerInset: CGFloat = 20

/// The frame (global AppKit coordinates) the card occupies when docked in `corner`.
func transcriptCardFrame(screenRect: CGRect, cardSize: CGSize, corner: TranscriptCardCorner) -> CGRect {
    let leftEdgeX = screenRect.minX + transcriptCardCornerInset
    let rightEdgeX = screenRect.maxX - transcriptCardCornerInset - cardSize.width
    let bottomEdgeY = screenRect.minY + transcriptCardCornerInset
    let topEdgeY = screenRect.maxY - transcriptCardCornerInset - cardSize.height

    let cardOrigin: CGPoint
    switch corner {
    case .bottomRight:
        cardOrigin = CGPoint(x: rightEdgeX, y: bottomEdgeY)
    case .bottomLeft:
        cardOrigin = CGPoint(x: leftEdgeX, y: bottomEdgeY)
    case .topRight:
        cardOrigin = CGPoint(x: rightEdgeX, y: topEdgeY)
    case .topLeft:
        cardOrigin = CGPoint(x: leftEdgeX, y: topEdgeY)
    }
    return CGRect(origin: cardOrigin, size: cardSize)
}

/// Picks the corner the card should sit in. The card stays in its current corner
/// unless that corner overlaps an obstacle; then it moves to the nearest corner
/// that is clear, or, if every corner overlaps something, the corner with the
/// least overlapping area. Ties go to the earlier corner in `allCases`.
func chooseTranscriptCardCorner(
    screenRect: CGRect,
    cardSize: CGSize,
    currentCorner: TranscriptCardCorner,
    obstacleRects: [CGRect]
) -> TranscriptCardCorner {
    func totalOverlapArea(of corner: TranscriptCardCorner) -> CGFloat {
        let cornerFrame = transcriptCardFrame(screenRect: screenRect, cardSize: cardSize, corner: corner)
        return obstacleRects.reduce(0) { overlapSoFar, obstacleRect in
            let overlappingRect = cornerFrame.intersection(obstacleRect)
            guard !overlappingRect.isNull else { return overlapSoFar }
            return overlapSoFar + overlappingRect.width * overlappingRect.height
        }
    }

    if totalOverlapArea(of: currentCorner) == 0 {
        return currentCorner
    }

    let currentCenter = transcriptCardFrame(screenRect: screenRect, cardSize: cardSize, corner: currentCorner).center
    func distanceFromCurrentCorner(to corner: TranscriptCardCorner) -> CGFloat {
        let cornerCenter = transcriptCardFrame(screenRect: screenRect, cardSize: cardSize, corner: corner).center
        return hypot(cornerCenter.x - currentCenter.x, cornerCenter.y - currentCenter.y)
    }

    let clearCorners = TranscriptCardCorner.allCases.filter { totalOverlapArea(of: $0) == 0 }
    if let nearestClearCorner = clearCorners.min(by: { distanceFromCurrentCorner(to: $0) < distanceFromCurrentCorner(to: $1) }) {
        return nearestClearCorner
    }

    let cornerWithLeastOverlap = TranscriptCardCorner.allCases.min { totalOverlapArea(of: $0) < totalOverlapArea(of: $1) }
    return cornerWithLeastOverlap ?? currentCorner
}

/// The size of the square the pointer triangle and its label bubble occupy.
let transcriptCardPointerTargetSize: CGFloat = 120

/// The space kept clear around each obstacle.
let transcriptCardObstacleMargin: CGFloat = 24

/// The areas the card must stay away from: the pointer target and every
/// drawn shape, each with a margin around it.
func transcriptCardObstacleRects(pointerTargetScreenLocation: CGPoint?, drawnShapes: [DrawnShape]) -> [CGRect] {
    var obstacleRects: [CGRect] = []

    if let pointerTargetScreenLocation {
        let halfSize = transcriptCardPointerTargetSize / 2
        let pointerTargetRect = CGRect(
            x: pointerTargetScreenLocation.x - halfSize,
            y: pointerTargetScreenLocation.y - halfSize,
            width: transcriptCardPointerTargetSize,
            height: transcriptCardPointerTargetSize
        )
        obstacleRects.append(pointerTargetRect)
    }

    for drawnShape in drawnShapes {
        obstacleRects.append(drawnShape.boundingRect)
    }

    return obstacleRects.map { obstacleRect in
        obstacleRect.insetBy(dx: -transcriptCardObstacleMargin, dy: -transcriptCardObstacleMargin)
    }
}

private extension CGRect {
    var center: CGPoint {
        CGPoint(x: midX, y: midY)
    }
}

// MARK: - Caption Reveal

/// The start of `sentence` that should be on screen once `playbackProgress`
/// (0 to 1) of the sentence's audio has played. A word appears when the voice
/// reaches it, so the result always ends on a word boundary. Progress is
/// measured in characters, not words, so a long word takes longer to arrive
/// than a short one, matching how long it takes to say.
func revealedPrefix(ofSentence sentence: String, playbackProgress: Double) -> String {
    guard playbackProgress > 0 else { return "" }
    guard playbackProgress < 1 else { return sentence }

    let spokenCharacterCount = Double(sentence.count) * playbackProgress

    var revealedEndIndex = sentence.startIndex
    var previousCharacterWasWhitespace = true
    for (characterOffset, characterIndex) in sentence.indices.enumerated() {
        let character = sentence[characterIndex]
        let isFirstCharacterOfWord = !character.isWhitespace && previousCharacterWasWhitespace
        let voiceHasNotReachedThisWord = Double(characterOffset) >= spokenCharacterCount
        if isFirstCharacterOfWord && voiceHasNotReachedThisWord {
            break
        }

        if !character.isWhitespace {
            revealedEndIndex = sentence.index(after: characterIndex)
        }
        previousCharacterWasWhitespace = character.isWhitespace
    }
    return String(sentence[..<revealedEndIndex])
}

// MARK: - Card Manager

private enum TranscriptCardLayout {
    static let width: CGFloat = 360
    static let maximumHeight: CGFloat = 260
    /// The row at the top of the card that holds the pause and stop buttons.
    static let controlsRowHeight: CGFloat = 30
    /// The controls row plus room for one line of text, so the card never
    /// shows up as just the buttons even before there is any text.
    static let minimumHeight: CGFloat = controlsRowHeight + 40
    static let transcriptHorizontalPadding: CGFloat = 14
    static let transcriptBottomPadding: CGFloat = 12
}

@MainActor
final class CompanionTranscriptCardManager {
    private let companionManager: CompanionManager
    private var cardPanel: NSPanel?
    private var obstacleCancellable: AnyCancellable?
    private var transcriptContentCancellable: AnyCancellable?

    /// Lays out the transcript text at the card's width without a scroll view,
    /// to learn how tall the card needs to be. It is never put in a window, so
    /// its size does not depend on whether the card is on screen. Its root view
    /// is replaced with the current text before every measurement, because a
    /// view that is not in a window does not refresh itself when the manager changes.
    private lazy var transcriptMeasuringController = NSHostingController(
        rootView: makeTranscriptMeasuringView()
    )

    /// The visible frame (global AppKit coordinates) of the screen the question was asked on.
    private var screenVisibleFrame: CGRect = .zero
    private var currentCorner: TranscriptCardCorner = .bottomRight
    private var cardSize = CGSize(width: TranscriptCardLayout.width, height: TranscriptCardLayout.minimumHeight)
    private var pointerTargetScreenLocation: CGPoint?
    private var drawnShapes: [DrawnShape] = []

    /// Bumped whenever the card is shown or hidden, so a fade-out that finishes
    /// after the card was shown again does not hide it.
    private var fadeGeneration = 0

    private let glideDurationInSeconds: Double = 0.45
    private let fadeInDurationInSeconds: Double = 0.25
    private let fadeOutDurationInSeconds: Double = 0.4

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager

        // Published values change just before they are stored, so the new
        // values are taken from the publisher instead of read back from the manager.
        obstacleCancellable = Publishers.CombineLatest(
            companionManager.$detectedElementScreenLocation,
            companionManager.$drawnShapes
        )
        .sink { [weak self] pointerTargetScreenLocation, drawnShapes in
            self?.pointerTargetScreenLocation = pointerTargetScreenLocation
            self?.drawnShapes = drawnShapes
            self?.moveCardToBestCorner(animated: true)
        }

        // Each published value changes just before it is stored, so the
        // measurement waits for the next main-queue turn to see the new text.
        transcriptContentCancellable = Publishers.MergeMany(
            companionManager.$transcriptEarlierExchanges.map { _ in () }.eraseToAnyPublisher(),
            companionManager.$transcriptCurrentQuestion.map { _ in () }.eraseToAnyPublisher(),
            companionManager.$transcriptRevealedAnswer.map { _ in () }.eraseToAnyPublisher(),
            companionManager.$isWaitingForAnswerToStart.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.resizeCardToFitTranscript(animated: true)
        }
    }

    /// Hides the card right away and remembers which screen the mouse is on,
    /// because that is the screen the new question is being asked on.
    func prepareForNewQuestion() {
        hideImmediately()

        let mouseLocation = NSEvent.mouseLocation
        let screenContainingMouse = NSScreen.screens.first { screen in
            screen.frame.contains(mouseLocation)
        } ?? NSScreen.main
        screenVisibleFrame = screenContainingMouse?.visibleFrame ?? .zero
    }

    var isCardOnScreen: Bool {
        return cardPanel?.isVisible ?? false
    }

    func showCard() {
        guard screenVisibleFrame != .zero else { return }

        fadeGeneration += 1
        currentCorner = .bottomRight

        let transcriptCardPanel = cardPanel ?? createPanel()
        cardPanel = transcriptCardPanel
        // Sized from the current text before the panel appears, so it never shows collapsed.
        resizeCardToFitTranscript(animated: false)
        moveCardToBestCorner(animated: false)

        transcriptCardPanel.alphaValue = 0
        transcriptCardPanel.orderFrontRegardless()
        companionManager.setEscapeKeyCaptured(true)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = fadeInDurationInSeconds
            transcriptCardPanel.animator().alphaValue = 1
        }
    }

    func fadeOut() {
        guard let cardPanel, cardPanel.isVisible else { return }

        fadeGeneration += 1
        let fadeGenerationAtStart = fadeGeneration

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = fadeOutDurationInSeconds
            cardPanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.fadeGeneration == fadeGenerationAtStart else { return }
                self.cardPanel?.orderOut(nil)
                self.companionManager.setEscapeKeyCaptured(false)
            }
        })
    }

    func hideImmediately() {
        fadeGeneration += 1
        cardPanel?.orderOut(nil)
        companionManager.setEscapeKeyCaptured(false)
    }

    // MARK: - Private

    private func createPanel() -> NSPanel {
        let initialFrame = NSRect(origin: .zero, size: cardSize)
        // KeyablePanel (the same panel class the other floating windows use) so
        // the buttons' pointer cursor works. It only becomes key when a clicked
        // view needs it, so clicking a button never takes focus from the user's app.
        let transcriptCardPanel = KeyablePanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        transcriptCardPanel.isFloatingPanel = true
        transcriptCardPanel.becomesKeyOnlyIfNeeded = true
        // One level above the cursor overlay windows so the card is never covered by them.
        transcriptCardPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        transcriptCardPanel.isOpaque = false
        transcriptCardPanel.backgroundColor = .clear
        transcriptCardPanel.hasShadow = false
        transcriptCardPanel.hidesOnDeactivate = false
        transcriptCardPanel.isExcludedFromWindowsMenu = true
        transcriptCardPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        transcriptCardPanel.isMovableByWindowBackground = false

        let transcriptCardView = CompanionTranscriptCardView(companionManager: companionManager)
        let hostingView = NSHostingView(rootView: transcriptCardView)
        // The manager sizes the panel itself; the view must not resize the window.
        hostingView.sizingOptions = []
        hostingView.frame = initialFrame
        transcriptCardPanel.contentView = hostingView

        return transcriptCardPanel
    }

    private func makeTranscriptMeasuringView() -> CompanionTranscriptMeasuringView {
        return CompanionTranscriptMeasuringView(
            earlierExchanges: companionManager.transcriptEarlierExchanges,
            currentQuestion: companionManager.transcriptCurrentQuestion,
            revealedAnswer: companionManager.transcriptRevealedAnswer,
            isWaitingForAnswerToStart: companionManager.isWaitingForAnswerToStart
        )
    }

    /// Makes the card exactly as tall as the transcript text needs, between
    /// the minimum height and the maximum height (beyond which the text scrolls).
    private func resizeCardToFitTranscript(animated: Bool) {
        transcriptMeasuringController.rootView = makeTranscriptMeasuringView()

        let measuringWidth = TranscriptCardLayout.width
        let unlimitedHeight = CGFloat.greatestFiniteMagnitude
        let transcriptSize = transcriptMeasuringController.sizeThatFits(in: CGSize(width: measuringWidth, height: unlimitedHeight))

        let idealCardHeight = TranscriptCardLayout.controlsRowHeight + transcriptSize.height
        let heightAtLeastMinimum = max(idealCardHeight, TranscriptCardLayout.minimumHeight)
        let preferredCardHeight = min(heightAtLeastMinimum, TranscriptCardLayout.maximumHeight)

        guard preferredCardHeight != cardSize.height else { return }
        cardSize.height = preferredCardHeight
        moveCardToBestCorner(animated: animated)
    }

    /// Re-chooses the corner for the current obstacles and card size, then
    /// moves the panel there. Glides instead of jumping once the card is on screen.
    private func moveCardToBestCorner(animated: Bool) {
        guard let cardPanel, screenVisibleFrame != .zero else { return }

        let obstacleRects = transcriptCardObstacleRects(
            pointerTargetScreenLocation: pointerTargetScreenLocation,
            drawnShapes: drawnShapes
        )
        currentCorner = chooseTranscriptCardCorner(
            screenRect: screenVisibleFrame,
            cardSize: cardSize,
            currentCorner: currentCorner,
            obstacleRects: obstacleRects
        )
        let targetFrame = transcriptCardFrame(
            screenRect: screenVisibleFrame,
            cardSize: cardSize,
            corner: currentCorner
        )
        guard targetFrame != cardPanel.frame else { return }

        guard animated && cardPanel.isVisible else {
            cardPanel.setFrame(targetFrame, display: true)
            return
        }

        // Fast start and a long soft landing, like the blue cursor's flight.
        let easeOutTimingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = glideDurationInSeconds
            context.timingFunction = easeOutTimingFunction
            cardPanel.animator().setFrame(targetFrame, display: true)
        }
    }
}

// MARK: - SwiftUI View

private struct CompanionTranscriptCardView: View {
    @ObservedObject var companionManager: CompanionManager

    private let bottomAnchorID = "transcriptBottomAnchor"

    var body: some View {
        VStack(spacing: 0) {
            controlsRow
            transcriptScrollView
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .fill(DS.Colors.surface1.opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .stroke(DS.Colors.borderSubtle.opacity(0.5), lineWidth: 0.8)
        )
    }

    // MARK: - Voice Controls

    /// The row is always laid out, even when no buttons show, so the card does
    /// not change height when the voice starts or ends.
    private var controlsRow: some View {
        HStack(spacing: 6) {
            Spacer()

            Button(action: {
                NotificationCenter.default.post(name: .clickyShowConversationHistory, object: nil)
            }) {
                Image(systemName: "clock.arrow.circlepath")
            }
            .dsIconButtonStyle(size: 22)
            .accessibilityLabel("Conversation history")

            if companionManager.isSpeakingReply {
                Button(action: {
                    companionManager.setReplyPaused(!companionManager.isReplyPaused)
                }) {
                    Image(systemName: companionManager.isReplyPaused ? "play.fill" : "pause.fill")
                }
                .dsIconButtonStyle(size: 22)
                .accessibilityLabel(companionManager.isReplyPaused ? "Resume voice" : "Pause voice")
            }

            if companionManager.isSpeakingReply || companionManager.isAgentRunActive {
                Button(action: {
                    companionManager.stopSpeakingReply()
                }) {
                    Image(systemName: "stop.fill")
                }
                .dsIconButtonStyle(size: 22)
                .accessibilityLabel("Stop voice")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: TranscriptCardLayout.controlsRowHeight)
    }

    // MARK: - Transcript

    private var transcriptScrollView: some View {
        ScrollViewReader { scrollProxy in
            ScrollView(.vertical, showsIndicators: false) {
                CompanionTranscriptLinesView(
                    earlierExchanges: companionManager.transcriptEarlierExchanges,
                    currentQuestion: companionManager.transcriptCurrentQuestion,
                    revealedAnswer: companionManager.transcriptRevealedAnswer,
                    isWaitingForAnswerToStart: companionManager.isWaitingForAnswerToStart,
                    bottomAnchorID: bottomAnchorID
                )
                    .padding(.horizontal, TranscriptCardLayout.transcriptHorizontalPadding)
                    .padding(.bottom, TranscriptCardLayout.transcriptBottomPadding)
            }
            .onChange(of: companionManager.transcriptCurrentQuestion) { _, _ in
                scrollToNewestLine(using: scrollProxy)
            }
            .onChange(of: companionManager.transcriptRevealedAnswer) { _, _ in
                scrollToNewestLine(using: scrollProxy)
            }
        }
    }

    private func scrollToNewestLine(using scrollProxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: DS.Animation.normal)) {
            scrollProxy.scrollTo(bottomAnchorID, anchor: .bottom)
        }
    }
}

/// The same lines and padding as the card's scroll area, without the scroll
/// view, so its height is the height the whole transcript needs.
private struct CompanionTranscriptMeasuringView: View {
    let earlierExchanges: [ConversationExchange]
    let currentQuestion: String?
    let revealedAnswer: String
    let isWaitingForAnswerToStart: Bool

    var body: some View {
        CompanionTranscriptLinesView(
            earlierExchanges: earlierExchanges,
            currentQuestion: currentQuestion,
            revealedAnswer: revealedAnswer,
            isWaitingForAnswerToStart: isWaitingForAnswerToStart,
            bottomAnchorID: "transcriptMeasuringAnchor"
        )
            .padding(.horizontal, TranscriptCardLayout.transcriptHorizontalPadding)
            .padding(.bottom, TranscriptCardLayout.transcriptBottomPadding)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CompanionTranscriptLinesView: View {
    let earlierExchanges: [ConversationExchange]
    let currentQuestion: String?
    let revealedAnswer: String
    let isWaitingForAnswerToStart: Bool
    let bottomAnchorID: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let indexedEarlierExchanges = Array(earlierExchanges.enumerated())
            ForEach(indexedEarlierExchanges, id: \.offset) { indexedExchange in
                transcriptLine(speakerName: "you", text: indexedExchange.element.userTranscript, isEarlierExchange: true)
                transcriptLine(speakerName: "clicky", text: indexedExchange.element.assistantResponse, isEarlierExchange: true)
            }

            if let currentQuestion {
                transcriptLine(speakerName: "you", text: currentQuestion, isEarlierExchange: false)
            }

            if !revealedAnswer.isEmpty {
                transcriptLine(speakerName: "clicky", text: revealedAnswer, isEarlierExchange: false)
            } else if isWaitingForAnswerToStart {
                Text("thinking…")
                    .font(.system(size: 12, weight: .regular))
                    .italic()
                    .foregroundColor(DS.Colors.textTertiary)
            }

            Color.clear
                .frame(height: 1)
                .id(bottomAnchorID)
        }
    }

    private func transcriptLine(speakerName: String, text: String, isEarlierExchange: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(speakerName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(DS.Colors.textTertiary)

            Text(text)
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(isEarlierExchange ? DS.Colors.textSecondary : DS.Colors.textPrimary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
