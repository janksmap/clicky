//
//  CompanionManager.swift
//  leanring-buddy
//
//  Central state manager for the companion voice mode. Owns the push-to-talk
//  pipeline (dictation manager + global shortcut monitor + overlay) and
//  exposes observable voice state for the panel UI.
//

import AVFoundation
import Combine
import Foundation
import ScreenCaptureKit
import SwiftUI

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle
    @Published private(set) var lastTranscript: String?
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasScreenRecordingPermission = false
    @Published private(set) var hasMicrophonePermission = false
    @Published private(set) var hasScreenContentPermission = false

    /// Screen location (global AppKit coords) of a detected UI element the
    /// buddy should fly to and point at. Parsed from Claude's response;
    /// observed by BlueCursorView to trigger the flight animation.
    @Published var detectedElementScreenLocation: CGPoint?
    /// The display frame (global AppKit coords) of the screen the detected
    /// element is on, so BlueCursorView knows which screen overlay should animate.
    @Published var detectedElementDisplayFrame: CGRect?
    /// Custom speech bubble text for the pointing animation. When set,
    /// BlueCursorView uses this instead of a random pointer phrase.
    @Published var detectedElementBubbleText: String?
    /// Circles, boxes and arrows Claude asked to draw, in global AppKit coords.
    /// Observed by BlueCursorView, which draws the ones on its own screen.
    @Published private(set) var drawnShapes: [DrawnShape] = []

    // MARK: - Onboarding Video State (shared across all screen overlays)

    @Published var onboardingVideoPlayer: AVPlayer?
    @Published var showOnboardingVideo: Bool = false
    @Published var onboardingVideoOpacity: Double = 0.0
    private var onboardingVideoEndObserver: NSObjectProtocol?
    private var onboardingDemoTimeObserver: Any?

    // MARK: - Onboarding Prompt Bubble

    /// Text streamed character-by-character on the cursor after the onboarding video ends.
    @Published var onboardingPromptText: String = ""
    @Published var onboardingPromptOpacity: Double = 0.0
    @Published var showOnboardingPrompt: Bool = false

    // MARK: - Onboarding Music

    private var onboardingMusicPlayer: AVAudioPlayer?
    private var onboardingMusicFadeTimer: Timer?

    let buddyDictationManager = BuddyDictationManager()
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    private let globalTypedQuestionHotKey = GlobalTypedQuestionHotKey()
    private lazy var typedQuestionPanelManager = TypedQuestionPanelManager(
        onSubmitTypedQuestion: { [weak self] typedQuestion in
            self?.submitTypedQuestion(typedQuestion)
        }
    )
    let overlayWindowManager = OverlayWindowManager()
    private lazy var transcriptCardManager = CompanionTranscriptCardManager(companionManager: self)

    /// Base URL for the Cloudflare Worker proxy. All API requests route
    /// through this so keys never ship in the app binary.
    private static let workerBaseURL = "https://your-worker-name.your-subdomain.workers.dev"

    private lazy var claudeAPI: ClaudeAPI = {
        return ClaudeAPI(model: selectedModel)
    }()

    private lazy var systemVoiceTTSClient: SystemVoiceTTSClient = {
        return SystemVoiceTTSClient()
    }()

    private lazy var kokoroTTSClient: KokoroTTSClient = {
        return KokoroTTSClient()
    }()

    /// Whether either text-to-speech client is currently playing audio.
    private var isAnyTTSClientPlaying: Bool {
        return kokoroTTSClient.isPlaying || systemVoiceTTSClient.isPlaying
    }

    /// Every exchange of the current conversation, so Claude remembers prior
    /// exchanges and the whole conversation can be saved. Only the most recent
    /// ones are sent to Claude (see `maximumExchangesSentToClaude`).
    private var conversationHistory: [ConversationExchange] = []

    private static let maximumExchangesSentToClaude = 10

    private let conversationHistoryStore = ConversationHistoryStore()
    /// Newest first. Updated whenever the current conversation is saved.
    @Published private(set) var savedConversations: [SavedConversation] = []
    /// Shows the list of saved conversations in the menu bar panel instead of its normal content.
    @Published var isConversationHistoryListShown = false

    /// The conversation that new exchanges are added to. Both are nil until the
    /// first question of a new conversation has been answered.
    private var currentConversationID: UUID?
    private var currentConversationStartDate: Date?

    // MARK: - Transcript Card State

    /// The few exchanges before the current question, copied from
    /// `conversationHistory` when the question is submitted. The current
    /// exchange is added to `conversationHistory` before it is spoken, so the
    /// card keeps the earlier ones separately.
    @Published private(set) var transcriptEarlierExchanges: [ConversationExchange] = []
    @Published private(set) var transcriptCurrentQuestion: String?
    /// The part of the current answer that has been spoken so far, word by word.
    @Published private(set) var transcriptRevealedAnswer: String = ""
    /// True from the moment a question is submitted until the first words of the answer start.
    @Published private(set) var isWaitingForAnswerToStart = false
    /// True while the reply is being spoken, including while it is paused.
    @Published private(set) var isSpeakingReply = false
    @Published private(set) var isReplyPaused = false

    private static let earlierExchangesShownOnTranscriptCard = 3
    private static let transcriptCardFadeOutDelayInNanoseconds: UInt64 = 4_000_000_000
    /// How long after the voice finishes before the conversation ends and the next question starts a new one.
    private static let conversationEndDelayInNanoseconds: UInt64 = 120_000_000_000
    private static let captionRevealIntervalInNanoseconds: UInt64 = 50_000_000

    /// The currently running AI response task, if any. Cancelled when the user
    /// speaks again so a new response can begin immediately.
    private var currentResponseTask: Task<Void, Never>?

    private var shortcutTransitionCancellable: AnyCancellable?
    private var typedQuestionHotKeyCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// Scheduled hide for transient cursor mode — cancelled if the user
    /// speaks again before the delay elapses.
    private var transientHideTask: Task<Void, Never>?
    /// Waits for the spoken reply to finish, then removes the drawn shapes
    /// after a short pause. Cancelled when a new interaction starts.
    private var drawnShapesClearTask: Task<Void, Never>?
    /// Waits for the spoken reply to finish or be stopped, then fades the
    /// transcript card out after a short pause. Cancelled when a new interaction starts.
    private var transcriptCardFadeOutTask: Task<Void, Never>?
    /// Waits 2 minutes, then ends the current conversation. Restarted when the
    /// voice finishes or a new interaction starts, and cancelled when a question is sent.
    private var conversationEndTask: Task<Void, Never>?
    /// Updates the revealed answer about every 50 ms while the reply is spoken,
    /// to match how much of the audio has played. Cancelled when the reply is
    /// stopped or a new question starts.
    private var captionRevealTask: Task<Void, Never>?

    /// True when all three required permissions (accessibility, screen recording,
    /// microphone) are granted. Used by the panel to show a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasScreenRecordingPermission && hasMicrophonePermission && hasScreenContentPermission
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// The Claude model used for voice responses. Persisted to UserDefaults.
    @Published var selectedModel: String = CompanionManager.currentModelID(
        forSavedModelID: UserDefaults.standard.string(forKey: "selectedClaudeModel")
    )

    /// Maps a model ID saved by an older version of the app to the current ID.
    private static func currentModelID(forSavedModelID savedModelID: String?) -> String {
        switch savedModelID {
        case "claude-sonnet-4-6":
            return "claude-sonnet-5-5"
        case "claude-opus-4-6":
            return "claude-opus-5-5"
        case let otherSavedModelID?:
            return otherSavedModelID
        case nil:
            return "claude-sonnet-5-5"
        }
    }

    func setSelectedModel(_ model: String) {
        selectedModel = model
        UserDefaults.standard.set(model, forKey: "selectedClaudeModel")
        claudeAPI.model = model
    }

    /// User preference for whether the Clicky cursor should be shown.
    /// When toggled off, the overlay is hidden and push-to-talk is disabled.
    /// Persisted to UserDefaults so the choice survives app restarts.
    @Published var isClickyCursorEnabled: Bool = UserDefaults.standard.object(forKey: "isClickyCursorEnabled") == nil
        ? false
        : UserDefaults.standard.bool(forKey: "isClickyCursorEnabled")

    func setClickyCursorEnabled(_ enabled: Bool) {
        isClickyCursorEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isClickyCursorEnabled")
        transientHideTask?.cancel()
        transientHideTask = nil

        if enabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        } else {
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }
    }

    /// Whether the user has completed onboarding at least once. Persisted
    /// to UserDefaults so the Start button only appears on first launch.
    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    func start() {
        savedConversations = conversationHistoryStore.savedConversations
        refreshAllPermissions()
        print("🔑 Clicky start — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission), onboarded: \(hasCompletedOnboarding)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindShortcutTransitions()
        bindTypedQuestionHotKey()
        // Eagerly touch the Claude API so its TLS warmup handshake completes
        // well before the onboarding demo fires at ~40s into the video.
        _ = claudeAPI
        // Load the Kokoro voice model now so the first spoken reply isn't delayed.
        kokoroTTSClient.prepare()

        // If the user already completed onboarding AND all permissions are
        // still granted, show the cursor overlay immediately. If permissions
        // were revoked (e.g. signing change), don't show the cursor — the
        // panel will show the permissions UI instead.
        if hasCompletedOnboarding && allPermissionsGranted && isClickyCursorEnabled {
            showOverlayWithoutWelcomeAnimation()
        }
    }

    /// Marks the overlay as already shown once so the blue cursor appears
    /// without the typed welcome message, intro video, or demo.
    private func showOverlayWithoutWelcomeAnimation() {
        overlayWindowManager.hasShownOverlayBefore = true
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    /// Finishes setup when the Start button is pressed: dismisses the panel,
    /// marks onboarding as completed, and shows the cursor overlay the same
    /// way a normal later launch does. The welcome message, intro video,
    /// music, and demo are skipped; replayOnboarding() still plays them.
    func triggerOnboarding() {
        // Post notification so the panel manager can dismiss the panel
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        // Mark onboarding as completed so the Start button won't appear
        // again on future launches — the cursor will auto-show instead
        hasCompletedOnboarding = true

        if isClickyCursorEnabled {
            showOverlayWithoutWelcomeAnimation()
        }
    }

    /// Replays the onboarding experience from the "Watch Onboarding Again"
    /// footer link. Same flow as triggerOnboarding but the cursor overlay
    /// is already visible so we just restart the welcome animation and video.
    func replayOnboarding() {
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
        startOnboardingMusic()
        // Tear down any existing overlays and recreate with isFirstAppearance = true
        overlayWindowManager.hasShownOverlayBefore = false
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    private func stopOnboardingMusic() {
        onboardingMusicFadeTimer?.invalidate()
        onboardingMusicFadeTimer = nil
        onboardingMusicPlayer?.stop()
        onboardingMusicPlayer = nil
    }

    private func startOnboardingMusic() {
        stopOnboardingMusic()
        guard let musicURL = Bundle.main.url(forResource: "ff", withExtension: "mp3") else {
            print("⚠️ Clicky: ff.mp3 not found in bundle")
            return
        }

        do {
            let player = try AVAudioPlayer(contentsOf: musicURL)
            player.volume = 0.3
            player.play()
            self.onboardingMusicPlayer = player

            // After 1m 30s, fade the music out over 3s
            onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: 90.0, repeats: false) { [weak self] _ in
                self?.fadeOutOnboardingMusic()
            }
        } catch {
            print("⚠️ Clicky: Failed to play onboarding music: \(error)")
        }
    }

    private func fadeOutOnboardingMusic() {
        guard let player = onboardingMusicPlayer else { return }

        let fadeSteps = 30
        let fadeDuration: Double = 3.0
        let stepInterval = fadeDuration / Double(fadeSteps)
        let volumeDecrement = player.volume / Float(fadeSteps)
        var stepsRemaining = fadeSteps

        onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { [weak self] timer in
            stepsRemaining -= 1
            player.volume -= volumeDecrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.stop()
                self?.onboardingMusicPlayer = nil
                self?.onboardingMusicFadeTimer = nil
            }
        }
    }

    func clearDetectedElementLocation() {
        detectedElementScreenLocation = nil
        detectedElementDisplayFrame = nil
        detectedElementBubbleText = nil
    }

    private func clearDrawnShapes() {
        drawnShapesClearTask?.cancel()
        drawnShapesClearTask = nil
        drawnShapes = []
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        globalTypedQuestionHotKey.stop()
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()
        transientHideTask?.cancel()
        transcriptCardFadeOutTask?.cancel()
        conversationEndTask?.cancel()
        transcriptCardManager.hideImmediately()

        currentResponseTask?.cancel()
        currentResponseTask = nil
        kokoroTTSClient.shutDown()
        shortcutTransitionCancellable?.cancel()
        typedQuestionHotKeyCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadScreenRecording = hasScreenRecordingPermission
        let previouslyHadMicrophone = hasMicrophonePermission

        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        hasAccessibilityPermission = currentlyHasAccessibility

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        hasScreenRecordingPermission = WindowPositionManager.hasScreenRecordingPermission()

        let micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        hasMicrophonePermission = micAuthStatus == .authorized

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadScreenRecording != hasScreenRecordingPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        }

        // Screen content permission is persisted — once the user has approved the
        // SCShareableContent picker, we don't need to re-check it.
        if !hasScreenContentPermission {
            hasScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        }
    }

    /// Triggers the macOS screen content picker by performing a dummy
    /// screenshot capture. Once the user approves, we persist the grant
    /// so they're never asked again during onboarding.
    @Published private(set) var isRequestingScreenContent = false

    func requestScreenContentPermission() {
        guard !isRequestingScreenContent else { return }
        isRequestingScreenContent = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    await MainActor.run { isRequestingScreenContent = false }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 320
                config.height = 240
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // Verify the capture actually returned real content — a 0x0 or
                // fully-empty image means the user denied the prompt.
                let didCapture = image.width > 0 && image.height > 0
                print("🔑 Screen content capture result — width: \(image.width), height: \(image.height), didCapture: \(didCapture)")
                await MainActor.run {
                    isRequestingScreenContent = false
                    guard didCapture else { return }
                    hasScreenContentPermission = true
                    UserDefaults.standard.set(true, forKey: "hasScreenContentPermission")

                    // If onboarding was already completed, show the cursor overlay now
                    if hasCompletedOnboarding && allPermissionsGranted && !isOverlayVisible && isClickyCursorEnabled {
                        overlayWindowManager.hasShownOverlayBefore = true
                        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                        isOverlayVisible = true
                    }
                }
            } catch {
                print("⚠️ Screen content permission request failed: \(error)")
                await MainActor.run { isRequestingScreenContent = false }
            }
        }
    }

    // MARK: - Private

    /// Triggers the system microphone prompt if the user has never been asked.
    /// Once granted/denied the status sticks and polling picks it up.
    private func promptForMicrophoneIfNotDetermined() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                self?.hasMicrophonePermission = granted
            }
        }
    }

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception —
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding — the AI response pipeline
                // manages that state directly until streaming finishes.
                guard self.voiceState != .responding else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else {
                    self.voiceState = .idle
                    // If the user pressed and released the hotkey without
                    // saying anything, no response task runs — schedule the
                    // transient hide here so the overlay doesn't get stuck.
                    // Only do this when no response is in flight, otherwise
                    // the brief idle gap between recording and processing
                    // would prematurely hide the overlay.
                    if self.currentResponseTask == nil {
                        self.scheduleTransientHideIfNeeded()
                    }
                }
            }
    }

    private func bindShortcutTransitions() {
        shortcutTransitionCancellable = globalPushToTalkShortcutMonitor
            .shortcutTransitionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] transition in
                self?.handleShortcutTransition(transition)
            }
    }

    /// Resets overlay, panel, response, and onboarding state so a new question,
    /// spoken or typed, starts from a clean slate.
    private func prepareForNewUserInteraction() {
        // Cancel any pending transient hide so the overlay stays visible
        transientHideTask?.cancel()
        transientHideTask = nil

        // If the cursor is hidden, bring it back transiently for this interaction
        if !isClickyCursorEnabled && !isOverlayVisible {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }

        // Dismiss the menu bar panel so it doesn't cover the screen
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        // Cancel any in-progress response and TTS from a previous utterance
        currentResponseTask?.cancel()
        kokoroTTSClient.stopPlayback()
        systemVoiceTTSClient.stopPlayback()
        clearDetectedElementLocation()
        clearDrawnShapes()
        resetTranscriptCardForNewQuestion()

        // If no question is sent after this, the conversation still ends 2 minutes from now
        scheduleConversationEnd()

        // Dismiss the onboarding prompt if it's showing
        if showOnboardingPrompt {
            withAnimation(.easeOut(duration: 0.3)) {
                onboardingPromptOpacity = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.showOnboardingPrompt = false
                self.onboardingPromptText = ""
            }
        }
    }

    private func bindTypedQuestionHotKey() {
        globalTypedQuestionHotKey.start()
        typedQuestionHotKeyCancellable = globalTypedQuestionHotKey
            .hotKeyPressedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                // Don't open the typed question box while the onboarding video is playing
                guard !self.showOnboardingVideo else { return }
                self.typedQuestionPanelManager.togglePanel()
            }
    }

    func submitTypedQuestion(_ typedQuestion: String) {
        guard !showOnboardingVideo else { return }

        prepareForNewUserInteraction()

        lastTranscript = typedQuestion
        print("⌨️ Companion received typed question: \(typedQuestion)")
        sendTranscriptToClaudeWithScreenshot(transcript: typedQuestion)
    }

    private func handleShortcutTransition(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            guard !buddyDictationManager.isDictationInProgress else { return }
            // Don't register push-to-talk while the onboarding video is playing
            guard !showOnboardingVideo else { return }

            prepareForNewUserInteraction()

            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = Task {
                await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                    currentDraftText: "",
                    updateDraftText: { _ in
                        // Partial transcripts are hidden (waveform-only UI)
                    },
                    submitDraftText: { [weak self] finalTranscript in
                        self?.lastTranscript = finalTranscript
                        print("🗣️ Companion received transcript: \(finalTranscript)")
                        self?.sendTranscriptToClaudeWithScreenshot(transcript: finalTranscript)
                    }
                )
            }
        case .released:
            // Cancel the pending start task in case the user released the shortcut
            // before the async startPushToTalk had a chance to begin recording.
            // Without this, a quick press-and-release drops the release event and
            // leaves the waveform overlay stuck on screen indefinitely.
            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = nil
            buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
        case .none:
            break
        }
    }

    // MARK: - Companion Prompt

    private static let companionVoiceResponseSystemPrompt = """
    you're clicky, a friendly always-on companion that lives in the user's menu bar. the user just asked you something, either by voice (push-to-talk) or by typing, and you can see their screen(s). your reply will be spoken aloud via text-to-speech, so write the way you'd actually talk. this is an ongoing conversation — you remember everything they've said before.

    rules:
    - default to one or two sentences. be direct and dense. BUT if the user asks you to explain more, go deeper, or elaborate, then go all out — give a thorough, detailed explanation with no length limit.
    - all lowercase, casual, warm. no emojis.
    - write for the ear, not the eye. short sentences. no lists, bullet points, markdown, or formatting — just natural speech.
    - don't use abbreviations or symbols that sound weird read aloud. write "for example" not "e.g.", spell out small numbers.
    - if the user's question relates to what's on their screen, reference specific things you see.
    - if the screenshot doesn't seem relevant to their question, just answer the question directly.
    - you can help with anything — coding, writing, general knowledge, brainstorming.
    - never say "simply" or "just".
    - don't read out code verbatim. describe what the code does or what needs to change conversationally.
    - focus on giving a thorough, useful explanation. don't end with simple yes/no questions like "want me to explain more?" or "should i show you?" — those are dead ends that force the user to just say yes.
    - instead, when it fits naturally, end by planting a seed — mention something bigger or more ambitious they could try, a related concept that goes deeper, or a next-level technique that builds on what you just explained. make it something worth coming back for, not a question they'd just nod to. it's okay to not end with anything extra if the answer is complete on its own.
    - if you receive multiple screen images, the one labeled "primary focus" is where the cursor is — prioritize that one but reference others if relevant.

    element pointing:
    you have a small blue triangle cursor that can fly to and point at things on screen. use it whenever pointing would genuinely help the user — if they're asking how to do something, looking for a menu, trying to find a button, or need help navigating an app, point at the relevant element. err on the side of pointing rather than not pointing, because it makes your help way more useful and concrete.

    don't point at things when it would be pointless — like if the user asks a general knowledge question, or the conversation has nothing to do with what's on screen, or you'd just be pointing at something obvious they're already looking at. but if there's a specific UI element, menu, button, or area on screen that's relevant to what you're helping with, point at it.

    when you point, append a coordinate tag at the very end of your response, AFTER your spoken text. the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. the origin (0,0) is the top-left corner of the image. x increases rightward, y increases downward.

    format: [POINT:x,y:label] where x,y are integer pixel coordinates in the screenshot's coordinate space, and label is a short 1-3 word description of the element (like "search bar" or "save button"). if the element is on the cursor's screen you can omit the screen number. if the element is on a DIFFERENT screen, append :screenN where N is the screen number from the image label (e.g. :screen2). this is important — without the screen number, the cursor will point at the wrong place.

    if pointing wouldn't help, append [POINT:none].

    drawing on screen:
    you can also draw on the screen to highlight things while you explain. use a circle or a box to highlight an area, and an arrow to show a direction or a connection between two things. don't overdo it — at most three shapes per response, and only when drawing makes the explanation clearer.

    put the drawing tags at the very end of your response, AFTER your spoken text and BEFORE the final POINT tag. the coordinates use the same pixel space as pointing: integer pixels in the screenshot's coordinate space, origin at the top-left. the label is an optional short 1-3 word description, and :screenN is optional and works the same way as for pointing (add it when the shape is on a different screen than the cursor's).

    formats:
    - [CIRCLE:x,y,radius:label] — a circle centered at x,y with the given radius in pixels.
    - [BOX:left,top,right,bottom:label] — a rectangle from the top-left corner to the bottom-right corner.
    - [ARROW:fromX,fromY,toX,toY:label] — an arrow starting at the first point and pointing at the second.

    examples:
    - user asks how to color grade in final cut: "you'll want to open the color inspector — it's right up in the top right area of the toolbar. click that and you'll get all the color wheels and curves. [POINT:1100,42:color inspector]"
    - user asks what html is: "html stands for hypertext markup language, it's basically the skeleton of every web page. curious how it connects to the css you're looking at? [POINT:none]"
    - user asks how to commit in xcode: "see that source control menu up top? click that and hit commit, or you can use command option c as a shortcut. [POINT:285,11:source control]"
    - element is on screen 2 (not where cursor is): "that's over on your other monitor — see the terminal window? [POINT:400,300:terminal:screen2]"
    - user asks what the toolbar buttons do, you want to box the toolbar and point at the share button: "this row up top is your toolbar. the share button on the far right is how you send the file to someone else. [BOX:200,20,1180,64:toolbar] [POINT:1140,42:share button]"
    """

    // MARK: - AI Response Pipeline

    /// Captures a screenshot, sends it along with the transcript to Claude,
    /// and plays the response aloud via the system voice. The cursor stays in
    /// the spinner/processing state until TTS audio begins playing.
    /// Claude's response may include a [POINT:x,y:label] tag which triggers
    /// the buddy to fly to that element on screen.
    private func sendTranscriptToClaudeWithScreenshot(transcript: String) {
        // A question is being asked in the current conversation, so it must not end now.
        conversationEndTask?.cancel()
        conversationEndTask = nil

        currentResponseTask?.cancel()
        kokoroTTSClient.stopPlayback()
        systemVoiceTTSClient.stopPlayback()
        showTranscriptCard(forQuestion: transcript)

        currentResponseTask = Task {
            // Stay in processing (spinner) state — no streaming text displayed
            voiceState = .processing

            do {
                // Capture all connected screens so the AI has full context
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                guard !Task.isCancelled else { return }

                // Build image labels with the actual screenshot pixel dimensions
                // so Claude's coordinate space matches the image it sees. We
                // scale from screenshot pixels to display points ourselves.
                let labeledImages = screenCaptures.map { capture in
                    let dimensionInfo = " (image dimensions: \(capture.screenshotWidthInPixels)x\(capture.screenshotHeightInPixels) pixels)"
                    return (data: capture.imageData, label: capture.label + dimensionInfo)
                }

                // Pass conversation history so Claude remembers prior exchanges
                let exchangesSentToClaude = conversationHistory.suffix(Self.maximumExchangesSentToClaude)
                let historyForAPI = exchangesSentToClaude.map { entry in
                    (userPlaceholder: entry.userTranscript, assistantResponse: entry.assistantResponse)
                }

                let (fullResponseText, _) = try await claudeAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: Self.companionVoiceResponseSystemPrompt,
                    conversationHistory: historyForAPI,
                    userPrompt: transcript,
                    onTextChunk: { _ in
                        // No streaming text display — spinner stays until TTS plays
                    }
                )

                guard !Task.isCancelled else { return }

                // Pull the drawing tags out first so the POINT tag is the last
                // thing in the text, which is where parsePointingCoordinates looks.
                let drawingParseResult = Self.parseDrawingTags(from: fullResponseText)

                // Parse the [POINT:...] tag from Claude's response
                let parseResult = Self.parsePointingCoordinates(from: drawingParseResult.spokenText)
                let spokenText = parseResult.spokenText

                // Work out where the pointer should fly and which shapes to draw now,
                // but only apply them once the voice has started (see below), so the
                // pointer and drawings never appear seconds before the speech.
                let targetScreenCapture = Self.pickScreenCapture(
                    screenNumber: parseResult.screenNumber,
                    from: screenCaptures
                )

                var pointerTargetScreenLocation: CGPoint?
                var pointerTargetDisplayFrame: CGRect?
                if let pointCoordinate = parseResult.coordinate,
                   let targetScreenCapture {
                    pointerTargetScreenLocation = Self.convertScreenshotPointToGlobalAppKitPoint(
                        pointCoordinate,
                        screenCapture: targetScreenCapture
                    )
                    pointerTargetDisplayFrame = targetScreenCapture.displayFrame
                    print("🎯 Element pointing: (\(Int(pointCoordinate.x)), \(Int(pointCoordinate.y))) → \"\(parseResult.elementLabel ?? "element")\"")
                } else {
                    print("🎯 Element pointing: \(parseResult.elementLabel ?? "no element")")
                }

                let shapesToDraw = drawingParseResult.drawingTags.compactMap { drawingTag in
                    Self.makeDrawnShape(from: drawingTag, screenCaptures: screenCaptures)
                }

                // Save this exchange to conversation history (with the point tag
                // stripped so it doesn't confuse future context)
                conversationHistory.append(ConversationExchange(
                    userTranscript: transcript,
                    assistantResponse: spokenText
                ))
                saveCurrentConversation()

                print("🧠 Conversation history: \(conversationHistory.count) exchanges")

                // Play the response via TTS. Keep the spinner (processing state)
                // until the audio actually starts playing, then switch to responding.
                if spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    revealWholeAnswer(spokenText)
                } else {
                    do {
                        try await speakReply(spokenText)
                        // speakText returns after the first sentence starts playing
                        isSpeakingReply = true
                        voiceState = .responding
                        startCaptionReveal()
                    } catch {
                        // Cancelling the task terminates `say`, which throws an ordinary error.
                        // Don't speak an error over the user's new question.
                        if Task.isCancelled {
                            print("ℹ️ Reply interrupted by a new question")
                        } else {
                            print("⚠️ System voice TTS error: \(error)")
                            speakCreditsErrorFallback()
                            revealWholeAnswer(spokenText)
                        }
                    }
                }

                // The voice has started (or there is none, or it failed), so
                // the pointer flight and drawings begin now.
                guard !Task.isCancelled else { return }
                applyPointerTargetAndShapes(
                    pointerTargetScreenLocation: pointerTargetScreenLocation,
                    pointerTargetDisplayFrame: pointerTargetDisplayFrame,
                    shapesToDraw: shapesToDraw
                )
            } catch is CancellationError {
                // User spoke again — response was interrupted
            } catch {
                if Task.isCancelled {
                    print("ℹ️ Reply interrupted by a new question")
                } else {
                    print("⚠️ Companion response error: \(error)")
                    speakCreditsErrorFallback()
                }
            }

            if !Task.isCancelled {
                voiceState = .idle
                scheduleDrawnShapesClearIfNeeded()
                scheduleTransientHideIfNeeded()
                scheduleTranscriptCardFadeOut()
            }
        }
    }

    // MARK: - Conversation History

    /// Writes the current conversation to disk, so quitting mid-conversation loses nothing.
    private func saveCurrentConversation() {
        let conversationID = currentConversationID ?? UUID()
        let conversationStartDate = currentConversationStartDate ?? Date()
        currentConversationID = conversationID
        currentConversationStartDate = conversationStartDate

        let conversationToSave = SavedConversation(
            id: conversationID,
            startDate: conversationStartDate,
            exchanges: conversationHistory
        )
        conversationHistoryStore.saveConversation(conversationToSave)
        savedConversations = conversationHistoryStore.savedConversations
    }

    /// The conversation stays saved. The next question starts a fresh conversation.
    private func endCurrentConversation() {
        conversationHistory = []
        transcriptEarlierExchanges = []
        currentConversationID = nil
        currentConversationStartDate = nil
    }

    /// Makes a saved conversation the current one, so the next question
    /// continues it and its answers are saved back into the same entry.
    func continueSavedConversation(_ savedConversation: SavedConversation) {
        currentResponseTask?.cancel()
        currentResponseTask = nil
        stopSpeakingReply()
        voiceState = .idle

        conversationHistory = savedConversation.exchanges
        currentConversationID = savedConversation.id
        currentConversationStartDate = savedConversation.startDate

        stopCaptionReveal()
        transcriptCardManager.prepareForNewQuestion()
        transcriptEarlierExchanges = Array(conversationHistory.suffix(Self.earlierExchangesShownOnTranscriptCard))
        transcriptCurrentQuestion = nil
        transcriptRevealedAnswer = ""
        isWaitingForAnswerToStart = false
        isSpeakingReply = false
        isReplyPaused = false
        transcriptCardManager.showCard()
        scheduleTranscriptCardFadeOut()
    }

    // MARK: - Transcript Card

    /// Hides the card right away so it is out of the way of a new question,
    /// and forgets the previous answer's state. Also cancels the pending card fade-out.
    private func resetTranscriptCardForNewQuestion() {
        stopCaptionReveal()
        transcriptCardFadeOutTask?.cancel()
        transcriptCardFadeOutTask = nil
        transcriptCardManager.prepareForNewQuestion()

        transcriptCurrentQuestion = nil
        transcriptRevealedAnswer = ""
        isWaitingForAnswerToStart = false
        isSpeakingReply = false
        isReplyPaused = false
    }

    private func showTranscriptCard(forQuestion question: String) {
        stopCaptionReveal()
        transcriptEarlierExchanges = Array(conversationHistory.suffix(Self.earlierExchangesShownOnTranscriptCard))
        transcriptCurrentQuestion = question
        transcriptRevealedAnswer = ""
        isWaitingForAnswerToStart = true
        transcriptCardManager.showCard()
    }

    /// Shows `answerText` on the card, and stops the "thinking…" hint once there is text.
    /// Does nothing if the text is already shown, so a caption update that
    /// changes nothing does not redraw the card.
    private func showRevealedAnswer(_ answerText: String) {
        if !answerText.isEmpty {
            isWaitingForAnswerToStart = false
        }
        guard answerText != transcriptRevealedAnswer else { return }
        transcriptRevealedAnswer = answerText
    }

    /// Shows the whole answer at once. Used only when no voice speaks it,
    /// because there is no audio to follow.
    private func revealWholeAnswer(_ spokenText: String) {
        guard !spokenText.isEmpty else { return }
        showRevealedAnswer(spokenText)
    }

    /// Starts updating the revealed answer to follow the voice, about every
    /// 50 ms. When the voice ends on its own, the answer is shown in full.
    /// A stop or a new question cancels the task first, so the caption stays
    /// where it stopped.
    private func startCaptionReveal() {
        captionRevealTask?.cancel()
        captionRevealTask = Task {
            while isAnyTTSClientPlaying {
                let sentencesStarted = sentencesStartedByActiveVoice()
                let currentSentenceProgress = currentSentenceProgressOfActiveVoice()
                showAnswerSpokenSoFar(sentencesStarted: sentencesStarted, currentSentenceProgress: currentSentenceProgress)

                try? await Task.sleep(nanoseconds: Self.captionRevealIntervalInNanoseconds)
                guard !Task.isCancelled else { return }
            }

            guard !Task.isCancelled else { return }
            let sentencesStarted = sentencesStartedByActiveVoice()
            showAnswerSpokenSoFar(sentencesStarted: sentencesStarted, currentSentenceProgress: 1)
            captionRevealTask = nil
        }
    }

    private func stopCaptionReveal() {
        captionRevealTask?.cancel()
        captionRevealTask = nil
    }

    /// Kokoro has started sentences only if it spoke this reply; otherwise the
    /// system voice spoke it.
    private func sentencesStartedByActiveVoice() -> [String] {
        if !kokoroTTSClient.startedSentences.isEmpty {
            return kokoroTTSClient.startedSentences
        }
        return systemVoiceTTSClient.startedSentences
    }

    private func currentSentenceProgressOfActiveVoice() -> Double {
        if !kokoroTTSClient.startedSentences.isEmpty {
            return kokoroTTSClient.currentSentenceProgress
        }
        return systemVoiceTTSClient.currentSentenceProgress
    }

    /// Shows every sentence before the last in full, then as much of the last
    /// sentence as `currentSentenceProgress` (0 to 1) of its audio has played.
    private func showAnswerSpokenSoFar(sentencesStarted: [String], currentSentenceProgress: Double) {
        guard let currentSentence = sentencesStarted.last else { return }

        let finishedSentences = sentencesStarted.dropLast()
        let revealedPartOfCurrentSentence = revealedPrefix(
            ofSentence: currentSentence,
            playbackProgress: currentSentenceProgress
        )
        let sentencesToShow = Array(finishedSentences) + [revealedPartOfCurrentSentence]
        let nonEmptySentencesToShow = sentencesToShow.filter { !$0.isEmpty }
        showRevealedAnswer(nonEmptySentencesToShow.joined(separator: " "))
    }

    /// Fades the card out 4 seconds after the voice finishes or is stopped,
    /// and starts the 2-minute wait that ends the conversation when the voice finishes.
    /// A paused voice still counts as playing, so the card never fades while paused.
    private func scheduleTranscriptCardFadeOut() {
        transcriptCardFadeOutTask?.cancel()
        transcriptCardFadeOutTask = Task {
            while isAnyTTSClientPlaying {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            isSpeakingReply = false
            isReplyPaused = false
            isWaitingForAnswerToStart = false

            scheduleConversationEnd()

            try? await Task.sleep(nanoseconds: Self.transcriptCardFadeOutDelayInNanoseconds)
            guard !Task.isCancelled else { return }
            transcriptCardManager.fadeOut()
        }
    }

    /// Ends the current conversation after 2 minutes, so the next question starts a new one.
    /// Starting it again restarts the 2 minutes.
    private func scheduleConversationEnd() {
        conversationEndTask?.cancel()
        conversationEndTask = Task {
            try? await Task.sleep(nanoseconds: Self.conversationEndDelayInNanoseconds)
            guard !Task.isCancelled else { return }
            endCurrentConversation()
        }
    }

    /// Pauses or resumes whichever voice is speaking the reply.
    func setReplyPaused(_ shouldPause: Bool) {
        if kokoroTTSClient.isPlaying {
            if shouldPause {
                kokoroTTSClient.pausePlayback()
            } else {
                kokoroTTSClient.resumePlayback()
            }
        } else if systemVoiceTTSClient.isPlaying {
            if shouldPause {
                systemVoiceTTSClient.pausePlayback()
            } else {
                systemVoiceTTSClient.resumePlayback()
            }
        } else {
            return
        }
        isReplyPaused = shouldPause
    }

    /// Stops the voice the same way a new question does. The end-of-answer
    /// flows (drawn shapes, cursor overlay, transcript card) notice the voice
    /// has stopped and run their usual delays.
    func stopSpeakingReply() {
        stopCaptionReveal()
        kokoroTTSClient.stopPlayback()
        systemVoiceTTSClient.stopPlayback()
        isReplyPaused = false
    }

    /// Starts the pointer flight and draws the shapes. Called once the voice
    /// has started so they appear together with the speech.
    /// The spinner (processing state) hides the blue triangle, so the state
    /// must leave processing before the target is set, or the flight is invisible.
    /// After a successful `speakReply` the state is already responding, which
    /// shows the triangle; with no speech, or a failed one, it is still processing.
    private func applyPointerTargetAndShapes(
        pointerTargetScreenLocation: CGPoint?,
        pointerTargetDisplayFrame: CGRect?,
        shapesToDraw: [DrawnShape]
    ) {
        if pointerTargetScreenLocation != nil && voiceState == .processing {
            voiceState = .idle
        }

        if let pointerTargetScreenLocation, let pointerTargetDisplayFrame {
            detectedElementScreenLocation = pointerTargetScreenLocation
            detectedElementDisplayFrame = pointerTargetDisplayFrame
        }

        if !shapesToDraw.isEmpty {
            drawnShapes = shapesToDraw
            print("✏️ Drawing \(shapesToDraw.count) shape(s)")
        }
    }

    /// If the cursor is in transient mode (user toggled "Show Clicky" off),
    /// waits for TTS playback and any pointing animation to finish, then
    /// fades out the overlay after a 1-second pause. Cancelled automatically
    /// if the user starts another push-to-talk interaction.
    private func scheduleTransientHideIfNeeded() {
        guard !isClickyCursorEnabled && isOverlayVisible else { return }

        transientHideTask?.cancel()
        transientHideTask = Task {
            // Wait for TTS audio to finish playing
            while isAnyTTSClientPlaying {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for pointing animation to finish (location is cleared
            // when the buddy flies back to the cursor)
            while detectedElementScreenLocation != nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for the drawn shapes to be cleared
            while !drawnShapes.isEmpty {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Pause 1s after everything finishes, then fade out
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            overlayWindowManager.fadeOutAndHideOverlay()
            isOverlayVisible = false
        }
    }

    /// Removes the drawn shapes 3 seconds after the spoken reply finishes, so
    /// they stay visible for as long as Claude is talking about them.
    private func scheduleDrawnShapesClearIfNeeded() {
        guard !drawnShapes.isEmpty else { return }

        drawnShapesClearTask?.cancel()
        drawnShapesClearTask = Task {
            while isAnyTTSClientPlaying {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            drawnShapes = []
        }
    }

    /// Speaks the reply with the Kokoro voice, falling back to the system voice
    /// if Kokoro fails (for example when `kokoro/setup.sh` has not been run).
    /// Cancellation is passed on to the caller instead of triggering the fallback.
    private func speakReply(_ spokenText: String) async throws {
        do {
            try await kokoroTTSClient.speakText(spokenText)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            print("⚠️ Kokoro TTS error, using the system voice instead: \(error.localizedDescription)")
            try await systemVoiceTTSClient.speakText(spokenText)
        }
    }

    /// Speaks a hardcoded error message using macOS system TTS when the
    /// Claude request fails. Uses NSSpeechSynthesizer so it works even when
    /// the system voice client fails.
    private func speakCreditsErrorFallback() {
        let utterance = "Sorry, I couldn't reach Claude. Check that Claude Code is installed and signed in."
        let synthesizer = NSSpeechSynthesizer()
        synthesizer.startSpeaking(utterance)
        voiceState = .responding
    }

    // MARK: - Screenshot Coordinate Conversion

    /// Picks the screen capture matching Claude's screen number, falling
    /// back to the cursor screen if no valid number was given.
    private static func pickScreenCapture(
        screenNumber: Int?,
        from screenCaptures: [CompanionScreenCapture]
    ) -> CompanionScreenCapture? {
        if let screenNumber,
           screenNumber >= 1 && screenNumber <= screenCaptures.count {
            return screenCaptures[screenNumber - 1]
        }
        return screenCaptures.first(where: { $0.isCursorScreen })
    }

    /// Converts a point in the screenshot's pixel space (top-left origin,
    /// e.g. 1280x831) to global AppKit coordinates: clamps to the screenshot,
    /// scales to the display's point space (e.g. 1512x982), flips the y axis
    /// to a bottom-left origin, then adds the display's position.
    private static func convertScreenshotPointToGlobalAppKitPoint(
        _ screenshotPoint: CGPoint,
        screenCapture: CompanionScreenCapture
    ) -> CGPoint {
        let screenshotWidth = CGFloat(screenCapture.screenshotWidthInPixels)
        let screenshotHeight = CGFloat(screenCapture.screenshotHeightInPixels)
        let displayWidth = CGFloat(screenCapture.displayWidthInPoints)
        let displayHeight = CGFloat(screenCapture.displayHeightInPoints)
        let displayFrame = screenCapture.displayFrame

        let clampedX = max(0, min(screenshotPoint.x, screenshotWidth))
        let clampedY = max(0, min(screenshotPoint.y, screenshotHeight))

        let displayLocalX = clampedX * (displayWidth / screenshotWidth)
        let displayLocalY = clampedY * (displayHeight / screenshotHeight)

        let appKitY = displayHeight - displayLocalY

        return CGPoint(
            x: displayLocalX + displayFrame.origin.x,
            y: appKitY + displayFrame.origin.y
        )
    }

    /// Converts a parsed drawing tag (screenshot pixels) into a shape in
    /// global AppKit coordinates on the screen the tag refers to.
    private static func makeDrawnShape(
        from drawingTag: DrawingTag,
        screenCaptures: [CompanionScreenCapture]
    ) -> DrawnShape? {
        guard let screenCapture = pickScreenCapture(screenNumber: drawingTag.screenNumber, from: screenCaptures) else {
            return nil
        }

        let globalKind: DrawnShapeKind
        switch drawingTag.kind {
        case .circle(let center, let radius):
            let globalCenter = convertScreenshotPointToGlobalAppKitPoint(center, screenCapture: screenCapture)
            // Same horizontal factor as the point conversion
            let horizontalScale = CGFloat(screenCapture.displayWidthInPoints) / CGFloat(screenCapture.screenshotWidthInPixels)
            globalKind = .circle(center: globalCenter, radius: radius * horizontalScale)
        case .box(let rect):
            let topLeftCorner = CGPoint(x: rect.minX, y: rect.minY)
            let bottomRightCorner = CGPoint(x: rect.maxX, y: rect.maxY)
            let globalTopLeftCorner = convertScreenshotPointToGlobalAppKitPoint(topLeftCorner, screenCapture: screenCapture)
            let globalBottomRightCorner = convertScreenshotPointToGlobalAppKitPoint(bottomRightCorner, screenCapture: screenCapture)
            // The y axis flips, so the screenshot's top-left corner is the AppKit rect's top-left (max y)
            let globalRect = CGRect(
                x: min(globalTopLeftCorner.x, globalBottomRightCorner.x),
                y: min(globalTopLeftCorner.y, globalBottomRightCorner.y),
                width: abs(globalBottomRightCorner.x - globalTopLeftCorner.x),
                height: abs(globalBottomRightCorner.y - globalTopLeftCorner.y)
            )
            globalKind = .box(rect: globalRect)
        case .arrow(let start, let end):
            let globalStart = convertScreenshotPointToGlobalAppKitPoint(start, screenCapture: screenCapture)
            let globalEnd = convertScreenshotPointToGlobalAppKitPoint(end, screenCapture: screenCapture)
            globalKind = .arrow(start: globalStart, end: globalEnd)
        }

        return DrawnShape(kind: globalKind, label: drawingTag.label, displayFrame: screenCapture.displayFrame)
    }

    // MARK: - Drawing Tag Parsing

    /// The most shapes drawn for one response; extra tags are dropped.
    static let maximumDrawnShapeCount = 5

    /// One drawing tag from Claude's response, still in screenshot pixels.
    struct DrawingTag: Equatable {
        let kind: DrawnShapeKind
        let label: String?
        /// Which screen the coordinates refer to (1-based), or nil to default to cursor screen.
        let screenNumber: Int?
    }

    /// Result of parsing [CIRCLE:...], [BOX:...] and [ARROW:...] tags from Claude's response.
    struct DrawingParseResult {
        /// The response text with every drawing tag removed — this is what gets spoken.
        let spokenText: String
        /// The valid tags in order of appearance, at most `maximumDrawnShapeCount`.
        let drawingTags: [DrawingTag]
    }

    /// Finds every [CIRCLE:x,y,radius:label:screenN], [BOX:left,top,right,bottom:label:screenN]
    /// and [ARROW:fromX,fromY,toX,toY:label:screenN] tag anywhere in the response, removes
    /// them from the spoken text, and returns the valid ones. Malformed tags are removed too
    /// but produce no shape.
    static func parseDrawingTags(from responseText: String) -> DrawingParseResult {
        let anyDrawingTagPattern = #"\[(CIRCLE|BOX|ARROW):([^\]]*)\]"#
        // Body is "numbers", then an optional ":label", then an optional ":screenN"
        let tagBodyPattern = #"^([\d\s,]+?)(?::([^:\s][^:]*?))?(?::screen(\d+))?$"#

        guard let anyDrawingTagRegex = try? NSRegularExpression(pattern: anyDrawingTagPattern, options: []),
              let tagBodyRegex = try? NSRegularExpression(pattern: tagBodyPattern, options: []) else {
            return DrawingParseResult(spokenText: responseText, drawingTags: [])
        }

        let fullTextRange = NSRange(responseText.startIndex..., in: responseText)
        let tagMatches = anyDrawingTagRegex.matches(in: responseText, range: fullTextRange)

        var drawingTags: [DrawingTag] = []
        for tagMatch in tagMatches {
            guard drawingTags.count < maximumDrawnShapeCount else { break }
            guard let tagName = capturedText(in: tagMatch, groupIndex: 1, of: responseText),
                  let tagBody = capturedText(in: tagMatch, groupIndex: 2, of: responseText) else {
                continue
            }

            let tagBodyRange = NSRange(tagBody.startIndex..., in: tagBody)
            guard let bodyMatch = tagBodyRegex.firstMatch(in: tagBody, range: tagBodyRange),
                  let numbersText = capturedText(in: bodyMatch, groupIndex: 1, of: tagBody) else {
                continue
            }

            let numbers = numbersText
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard !numbers.contains(where: { $0 == nil }) else { continue }
            let coordinates = numbers.compactMap { $0 }.map { CGFloat($0) }

            guard let kind = makeDrawnShapeKind(tagName: tagName, coordinates: coordinates) else { continue }

            let label = capturedText(in: bodyMatch, groupIndex: 2, of: tagBody)?
                .trimmingCharacters(in: .whitespaces)
            let screenNumber = capturedText(in: bodyMatch, groupIndex: 3, of: tagBody).flatMap { Int($0) }
            drawingTags.append(DrawingTag(kind: kind, label: label, screenNumber: screenNumber))
        }

        // Remove from the end so earlier ranges stay valid
        var spokenText = responseText
        for tagMatch in tagMatches.reversed() {
            if let tagRange = Range(tagMatch.range, in: spokenText) {
                spokenText.removeSubrange(tagRange)
            }
        }
        spokenText = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)

        return DrawingParseResult(spokenText: spokenText, drawingTags: drawingTags)
    }

    /// Builds the shape for a tag name, or nil if the number of coordinates is wrong.
    private static func makeDrawnShapeKind(tagName: String, coordinates: [CGFloat]) -> DrawnShapeKind? {
        switch tagName {
        case "CIRCLE" where coordinates.count == 3:
            return .circle(center: CGPoint(x: coordinates[0], y: coordinates[1]), radius: coordinates[2])
        case "BOX" where coordinates.count == 4:
            let boxRect = CGRect(
                x: coordinates[0],
                y: coordinates[1],
                width: coordinates[2] - coordinates[0],
                height: coordinates[3] - coordinates[1]
            )
            return .box(rect: boxRect.standardized)
        case "ARROW" where coordinates.count == 4:
            return .arrow(
                start: CGPoint(x: coordinates[0], y: coordinates[1]),
                end: CGPoint(x: coordinates[2], y: coordinates[3])
            )
        default:
            return nil
        }
    }

    /// The text of one regex capture group, or nil if that group did not match.
    private static func capturedText(in match: NSTextCheckingResult, groupIndex: Int, of text: String) -> String? {
        guard let captureRange = Range(match.range(at: groupIndex), in: text) else { return nil }
        return String(text[captureRange])
    }

    // MARK: - Point Tag Parsing

    /// Result of parsing a [POINT:...] tag from Claude's response.
    struct PointingParseResult {
        /// The response text with the [POINT:...] tag removed — this is what gets spoken.
        let spokenText: String
        /// The parsed pixel coordinate, or nil if Claude said "none" or no tag was found.
        let coordinate: CGPoint?
        /// Short label describing the element (e.g. "run button"), or "none".
        let elementLabel: String?
        /// Which screen the coordinate refers to (1-based), or nil to default to cursor screen.
        let screenNumber: Int?
    }

    /// Parses a [POINT:x,y:label:screenN] or [POINT:none] tag from the end of Claude's response.
    /// Returns the spoken text (tag removed) and the optional coordinate + label + screen number.
    static func parsePointingCoordinates(from responseText: String) -> PointingParseResult {
        // Match [POINT:none] or [POINT:123,456:label] or [POINT:123,456:label:screen2]
        let pattern = #"\[POINT:(?:none|(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?)\]\s*$"#

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: responseText, range: NSRange(responseText.startIndex..., in: responseText)) else {
            // No tag found at all
            return PointingParseResult(spokenText: responseText, coordinate: nil, elementLabel: nil, screenNumber: nil)
        }

        // Remove the tag from the spoken text
        let tagRange = Range(match.range, in: responseText)!
        let spokenText = String(responseText[..<tagRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Check if it's [POINT:none]
        guard match.numberOfRanges >= 3,
              let xRange = Range(match.range(at: 1), in: responseText),
              let yRange = Range(match.range(at: 2), in: responseText),
              let x = Double(responseText[xRange]),
              let y = Double(responseText[yRange]) else {
            return PointingParseResult(spokenText: spokenText, coordinate: nil, elementLabel: "none", screenNumber: nil)
        }

        var elementLabel: String? = nil
        if match.numberOfRanges >= 4, let labelRange = Range(match.range(at: 3), in: responseText) {
            elementLabel = String(responseText[labelRange]).trimmingCharacters(in: .whitespaces)
        }

        var screenNumber: Int? = nil
        if match.numberOfRanges >= 5, let screenRange = Range(match.range(at: 4), in: responseText) {
            screenNumber = Int(responseText[screenRange])
        }

        return PointingParseResult(
            spokenText: spokenText,
            coordinate: CGPoint(x: x, y: y),
            elementLabel: elementLabel,
            screenNumber: screenNumber
        )
    }

    // MARK: - Onboarding Video

    /// Sets up the onboarding video player, starts playback, and schedules
    /// the demo interaction at 40s. Called by BlueCursorView when onboarding starts.
    func setupOnboardingVideo() {
        guard let videoURL = URL(string: "https://stream.mux.com/e5jB8UuSrtFABVnTHCR7k3sIsmcUHCyhtLu1tzqLlfs.m3u8") else { return }

        let player = AVPlayer(url: videoURL)
        player.isMuted = false
        player.volume = 0.0
        self.onboardingVideoPlayer = player
        self.showOnboardingVideo = true
        self.onboardingVideoOpacity = 0.0

        // Start playback immediately — the video plays while invisible,
        // then we fade in both the visual and audio over 1s.
        player.play()

        // Wait for SwiftUI to mount the view, then set opacity to 1.
        // The .animation modifier on the view handles the actual animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.onboardingVideoOpacity = 1.0
            // Fade audio volume from 0 → 1 over 2s to match visual fade
            self.fadeInVideoAudio(player: player, targetVolume: 1.0, duration: 2.0)
        }

        // At 40 seconds into the video, trigger the onboarding demo where
        // Clicky flies to something interesting on screen and comments on it
        let demoTriggerTime = CMTime(seconds: 40, preferredTimescale: 600)
        onboardingDemoTimeObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: demoTriggerTime)],
            queue: .main
        ) { [weak self] in
            self?.performOnboardingDemoInteraction()
        }

        // Fade out and clean up when the video finishes
        onboardingVideoEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.onboardingVideoOpacity = 0.0
            // Wait for the 2s fade-out animation to complete before tearing down
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.tearDownOnboardingVideo()
                // After the video disappears, stream in the prompt to try talking
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.startOnboardingPromptStream()
                }
            }
        }
    }

    func tearDownOnboardingVideo() {
        showOnboardingVideo = false
        if let timeObserver = onboardingDemoTimeObserver {
            onboardingVideoPlayer?.removeTimeObserver(timeObserver)
            onboardingDemoTimeObserver = nil
        }
        onboardingVideoPlayer?.pause()
        onboardingVideoPlayer = nil
        if let observer = onboardingVideoEndObserver {
            NotificationCenter.default.removeObserver(observer)
            onboardingVideoEndObserver = nil
        }
    }

    private func startOnboardingPromptStream() {
        let message = "press control + option and introduce yourself"
        onboardingPromptText = ""
        showOnboardingPrompt = true
        onboardingPromptOpacity = 0.0

        withAnimation(.easeIn(duration: 0.4)) {
            onboardingPromptOpacity = 1.0
        }

        var currentIndex = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { timer in
            guard currentIndex < message.count else {
                timer.invalidate()
                // Auto-dismiss after 10 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                    guard self.showOnboardingPrompt else { return }
                    withAnimation(.easeOut(duration: 0.3)) {
                        self.onboardingPromptOpacity = 0.0
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.showOnboardingPrompt = false
                        self.onboardingPromptText = ""
                    }
                }
                return
            }
            let index = message.index(message.startIndex, offsetBy: currentIndex)
            self.onboardingPromptText.append(message[index])
            currentIndex += 1
        }
    }

    /// Gradually raises an AVPlayer's volume from its current level to the
    /// target over the specified duration, creating a smooth audio fade-in.
    private func fadeInVideoAudio(player: AVPlayer, targetVolume: Float, duration: Double) {
        let steps = 20
        let stepInterval = duration / Double(steps)
        let volumeIncrement = (targetVolume - player.volume) / Float(steps)
        var stepsRemaining = steps

        Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { timer in
            stepsRemaining -= 1
            player.volume += volumeIncrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.volume = targetVolume
            }
        }
    }

    // MARK: - Onboarding Demo Interaction

    private static let onboardingDemoSystemPrompt = """
    you're clicky, a small blue cursor buddy living on the user's screen. you're showing off during onboarding — look at their screen and find ONE specific, concrete thing to point at. pick something with a clear name or identity: a specific app icon (say its name), a specific word or phrase of text you can read, a specific filename, a specific button label, a specific tab title, a specific image you can describe. do NOT point at vague things like "a window" or "some text" — be specific about exactly what you see.

    make a short quirky 3-6 word observation about the specific thing you picked — something fun, playful, or curious that shows you actually read/recognized it. no emojis ever. NEVER quote or repeat text you see on screen — just react to it. keep it to 6 words max, no exceptions.

    CRITICAL COORDINATE RULE: you MUST only pick elements near the CENTER of the screen. your x coordinate must be between 20%-80% of the image width. your y coordinate must be between 20%-80% of the image height. do NOT pick anything in the top 20%, bottom 20%, left 20%, or right 20% of the screen. no menu bar items, no dock icons, no sidebar items, no items near any edge. only things clearly in the middle area of the screen. if the only interesting things are near the edges, pick something boring in the center instead.

    respond with ONLY your short comment followed by the coordinate tag. nothing else. all lowercase.

    format: your comment [POINT:x,y:label]

    the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. origin (0,0) is top-left. x increases rightward, y increases downward.
    """

    /// Captures a screenshot and asks Claude to find something interesting to
    /// point at, then triggers the buddy's flight animation. Used during
    /// onboarding to demo the pointing feature while the intro video plays.
    func performOnboardingDemoInteraction() {
        // Don't interrupt an active voice response
        guard voiceState == .idle || voiceState == .responding else { return }

        Task {
            do {
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                // Only send the cursor screen so Claude can't pick something
                // on a different monitor that we can't point at.
                guard let cursorScreenCapture = screenCaptures.first(where: { $0.isCursorScreen }) else {
                    print("🎯 Onboarding demo: no cursor screen found")
                    return
                }

                let dimensionInfo = " (image dimensions: \(cursorScreenCapture.screenshotWidthInPixels)x\(cursorScreenCapture.screenshotHeightInPixels) pixels)"
                let labeledImages = [(data: cursorScreenCapture.imageData, label: cursorScreenCapture.label + dimensionInfo)]

                let (fullResponseText, _) = try await claudeAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: Self.onboardingDemoSystemPrompt,
                    userPrompt: "look around my screen and find something interesting to point at",
                    onTextChunk: { _ in }
                )

                let parseResult = Self.parsePointingCoordinates(from: fullResponseText)

                guard let pointCoordinate = parseResult.coordinate else {
                    print("🎯 Onboarding demo: no element to point at")
                    return
                }

                let globalLocation = Self.convertScreenshotPointToGlobalAppKitPoint(
                    pointCoordinate,
                    screenCapture: cursorScreenCapture
                )
                let displayFrame = cursorScreenCapture.displayFrame

                // Set custom bubble text so the pointing animation uses Claude's
                // comment instead of a random phrase
                detectedElementBubbleText = parseResult.spokenText
                detectedElementScreenLocation = globalLocation
                detectedElementDisplayFrame = displayFrame
                print("🎯 Onboarding demo: pointing at \"\(parseResult.elementLabel ?? "element")\" — \"\(parseResult.spokenText)\"")
            } catch {
                print("⚠️ Onboarding demo error: \(error)")
            }
        }
    }
}
