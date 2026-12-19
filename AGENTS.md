# Clicky - Agent Instructions

<!-- This is the single source of truth for all AI coding agents. CLAUDE.md is a symlink to this file. -->
<!-- AGENTS.md spec: https://github.com/agentsmd/agents.md — supported by Claude Code, Cursor, Copilot, Gemini CLI, and others. -->

## Overview

macOS menu bar companion app. Lives entirely in the macOS status bar (no dock icon, no main window). Clicking the menu bar icon opens a custom floating panel with companion voice controls. Uses push-to-talk (ctrl+option) to capture voice input, transcribes it on-device with Apple Speech, or opens a small text box near the mouse (ctrl+shift+space) to type a question instead, and sends the transcript or typed question + a screenshot of the user's screen to Claude. Claude responds with text (streamed from the Claude Code CLI) and voice (the Mac's system voice via `say`). A blue cursor overlay can fly to and point at UI elements Claude references on any connected monitor.

All API keys live on a Cloudflare Worker proxy — nothing sensitive ships in the app.

## Architecture

- **App Type**: Menu bar-only (`LSUIElement=true`), no dock icon or main window
- **Framework**: SwiftUI (macOS native) with AppKit bridging for menu bar panel and cursor overlay
- **Pattern**: MVVM with `@StateObject` / `@Published` state management
- **AI Chat**: Claude (Sonnet 5.5 default, Opus 5.5 optional) via the Claude Code CLI in headless mode (`claude -p`, stream-json), using the user's Claude subscription
- **Speech-to-Text**: Apple Speech (on-device, free) by default; AssemblyAI real-time streaming (`u3-rt-pro` model) via websocket and OpenAI are available by changing `VoiceTranscriptionProvider` in Info.plist
- **Text-to-Speech**: Local Kokoro voice (`af_heart`) by default. A long-running Python helper (`kokoro_speech_helper.py`, started with the venv Python from `kokoro/setup.sh`) keeps the model loaded and renders the reply one sentence at a time (split with `NLTokenizer`) to temporary `.wav` files, which `AVAudioPlayer` plays back to back while the next sentence renders. If Kokoro is not set up or fails, the reply is spoken with the macOS system voice instead: `/usr/bin/say -o` renders to a temporary `.aiff` file, which `AVAudioPlayer` plays (live `say` cuts off the end of the audio)
- **Screen Capture**: ScreenCaptureKit (macOS 14.2+), multi-monitor support
- **Voice Input**: Push-to-talk via `AVAudioEngine` + pluggable transcription-provider layer. System-wide keyboard shortcut via listen-only CGEvent tap. Typed questions use a separate Carbon hotkey (ctrl+shift+space) that opens a floating text box near the mouse.
- **Element Pointing**: Claude embeds `[POINT:x,y:label:screenN]` tags (max 5) and `[CIRCLE:x,y,radius:label:screenN]`, `[BOX:left,top,right,bottom:label:screenN]` and `[ARROW:fromX,fromY,toX,toY:label:screenN]` drawing tags (max 5) right after the sentence that mentions the thing. `TimedGestureParsing.swift` (`parseTimedGestures`) removes them all from the spoken text and records the index of the sentence each follows, using the same `splitTextIntoSentences` as the Kokoro voice. The pipeline converts them to screen positions up front (`pendingTimedGestures`), and the 50 ms caption loop applies each one (`applyTimedGesturesReached`) once the voice has started its sentence: the overlay maps the point to the correct monitor and animates the blue cursor along a bezier arc to it, and shapes are drawn in the same blue. With no voice, or the system voice (one sentence), they all start at once. Shapes are cleared 3 seconds after the spoken reply finishes or when a new interaction starts.
- **Agent Mode**: The blue cursor can carry out a task with a real mouse and keyboard. With the "Clicking" setting on "Ask first" (`ClickyActionMode`, saved as `clickyActionMode`), Claude may reply with just `[ACT:short phrase]` and `[POINT:none]` to offer to do the task; the app ignores the rest of the reply (and any pointer target or drawings) and speaks and shows only "want me to <task>?" (`makeAgentOfferQuestionText`), which creates `pendingAgentPermissionRequest`. Declining that first offer sends "how do i <task> myself?" as a normal question with `allowsAgentOffer: false`; declining a mid-run confirmation just ends the run. The question appears as a floating panel next to the mouse pointer (`AgentPermissionPanelManager`) that stays until answered; the user answers it with its Allow / Don't allow buttons (Return / Esc) or a short spoken or typed yes or no (`classifyAnswerToAgentPermissionRequest`). On yes, `CompanionManager+AgentMode.swift` runs up to 20 steps inside `currentResponseTask`: screenshots → `claudeAPI.analyzeImage` with the agent prompt → one action tag (CLICK, DOUBLECLICK, TYPE, KEY, SCROLL, DRAG, DONE, STUCK, optionally preceded by CONFIRM) → the step's line is shown on the card and spoken (without waiting for the voice, so the next line replaces it) → the pointer flies to the target, then `ScreenActionPerformer` posts the real events. The voice also says "on it." at the start and the final line at the end. A CONFIRM tag or a risky word (`AgentModeLookupTables.riskyWords`) ends the run with a new permission request that resumes the run with that action when approved. Every posted event carries `ScreenActionPerformer.clickyEventMarker`; while a run is active, the push-to-talk event tap reports any click, scroll or key press without the marker, and that stops the run (plain mouse movement does not), as do the card's stop button and a new question. Needs Accessibility permission. Esc is a Carbon hotkey (`GlobalTypedQuestionHotKey.setEscapeKeyCaptured`) registered only while the transcript card is on screen, so the user's app does not also get that Esc: while a yes/no question is pending Esc means "Don't allow"; otherwise the first press stops the voice and any run, and the next one closes the card.
- **Concurrency**: `@MainActor` isolation, async/await throughout

### API Proxy (Cloudflare Worker)

The app never calls external APIs directly, except Claude, which runs through the locally installed Claude Code CLI. All other requests go through a Cloudflare Worker (`worker/src/index.ts`) that holds the real API keys as secrets.

| Route | Upstream | Purpose |
|-------|----------|---------|
| `POST /transcribe-token` | `streaming.assemblyai.com/v3/token` | Fetches a short-lived (480s) AssemblyAI websocket token |

Worker secrets used by the app: `ASSEMBLYAI_API_KEY`

### Key Architecture Decisions

**Menu Bar Panel Pattern**: The companion panel uses `NSStatusItem` for the menu bar icon and a custom borderless `NSPanel` for the floating control panel. This gives full control over appearance (dark, rounded corners, custom shadow) and avoids the standard macOS menu/popover chrome. The panel is non-activating so it doesn't steal focus. A global event monitor auto-dismisses it on outside clicks.

**Cursor Overlay**: A full-screen transparent `NSPanel` hosts the blue cursor companion. It's non-activating, joins all Spaces, and never steals focus. The cursor position, response text, waveform, and pointing animations all render in this overlay via SwiftUI through `NSHostingView`.

**Transcript Card**: A separate non-activating `NSPanel` (one level above the cursor overlay) shows the recent conversation, with pause and stop buttons for the voice. It cannot live in the click-through cursor overlay because its buttons need clicks. It appears when a question is submitted, reveals the answer word by word in step with the voice, and fades out 4 seconds after the voice finishes or is stopped (never while paused). It docks in a corner of the screen the question was asked on and glides to another corner when the pointer target or a drawn shape would be covered. The corner choice is the pure function `chooseTranscriptCardCorner`. The card's height is measured from a hidden, non-scrolling copy of the transcript lines (an `NSHostingController` that is never in a window and gets a fresh root view before each measurement), clamped between a minimum (controls row plus one line) and a maximum, and set before the panel is shown. Measuring from inside the `ScrollView` with a `GeometryReader` preference does not work: it reported 0 once and never again, which left the card as only the controls row. **Word-by-word captions**: while a reply is spoken, `CompanionManager` updates the revealed answer about every 50 ms from the active voice client's `startedSentences` (all earlier sentences in full) and `currentSentenceProgress` (the player's `currentTime / duration`, so pausing freezes the captions); the pure function `revealedPrefix(ofSentence:playbackProgress:)` returns the part of the current sentence to show, weighted by character count and ending on a word boundary. The full answer is shown at once only when no voice speaks it. A stop or a new question cancels the updates and leaves the caption where it was. **Conversation history**: `CompanionManager` keeps the whole current conversation (only the last 10 exchanges are sent to Claude) and saves it to `~/Library/Application Support/Clicky/conversations.json` after every answer through `ConversationHistoryStore` (newest 50 kept). The conversation ends 2 minutes after the voice finishes (the same task that fades the card), so the next question starts a new one. The history button on the card and the "Conversation history" row in the menu bar panel open a list of saved conversations; picking one continues it and shows its last 3 exchanges on the card.

**Global Push-To-Talk Shortcut**: Background push-to-talk uses a listen-only `CGEvent` tap instead of an AppKit global monitor so modifier-based shortcuts like `ctrl + option` are detected more reliably while the app is running in the background.

**Shared URLSession for AssemblyAI**: A single long-lived `URLSession` is shared across all AssemblyAI streaming sessions (owned by the provider, not the session). Creating and invalidating a URLSession per session corrupts the OS connection pool and causes "Socket is not connected" errors after a few rapid reconnections.

**Transient Cursor Mode**: This is the default (the "Show Clicky" setting is off unless the user turned it on). Pressing the hotkey fades in the cursor overlay for the duration of the interaction (recording → response → TTS → optional pointing), then fades it out automatically after 1 second of inactivity.

**No `FileHandle.bytes` for pipes**: Foundation runs every `AsyncBytes` read in the process on one serial queue, so one idle pipe (like the Kokoro helper's stderr) blocks it and starves every other reader. Use `makeLineStream(from:)` instead.

## Key Files

| File | Lines | Purpose |
|------|-------|---------|
| `leanring_buddyApp.swift` | ~89 | Menu bar app entry point. Uses `@NSApplicationDelegateAdaptor` with `CompanionAppDelegate` which creates `MenuBarPanelManager` and starts `CompanionManager`. No main window — the app lives entirely in the status bar. |
| `CompanionManager.swift` | ~1560 | Central state machine. Owns dictation, shortcut monitoring, screen capture, Claude API, Kokoro and system voice TTS, and overlay management. Tracks voice state (idle/listening/processing/responding), the current conversation and the saved conversation list (saved after each answer, ended 2 minutes after the voice finishes, reopened with `continueSavedConversation`), the transcript card state (earlier exchanges, current question, revealed answer, speaking and paused flags) and the 50 ms caption-reveal task that follows the voice, model selection, and cursor visibility. `setReplyPaused` and `stopSpeakingReply` act on whichever voice is speaking. Coordinates the full push-to-talk → screenshot → Claude → TTS → pointing pipeline: the pointer flight and drawn shapes start only after the voice has started playing. |
| `MenuBarPanelManager.swift` | ~243 | NSStatusItem + custom NSPanel lifecycle. Creates the menu bar icon, manages the floating companion panel (show/hide/position), installs click-outside-to-dismiss monitor, and re-fits the panel height when the conversation history list is shown or hidden (also opened by the transcript card history button via `clickyShowConversationHistory`). |
| `CompanionPanelView.swift` | ~853 | SwiftUI panel content for the menu bar dropdown. Shows companion status, push-to-talk instructions, model picker (Sonnet/Opus), permissions UI, conversation history row and list of saved conversations, DM feedback button, and quit button. Dark aesthetic using `DS` design system. |
| `OverlayWindow.swift` | ~1000 | Full-screen transparent overlay hosting the blue cursor, response text, waveform, and spinner. Handles cursor animation, element pointing with bezier arcs, drawn circles/boxes/arrows, multi-monitor coordinate mapping, and fade-out transitions. |
| `CompanionTranscriptCard.swift` | ~540 | The floating transcript card: `CompanionTranscriptCardManager` (panel, fade in/out, glide between corners, height measured from a hidden non-scrolling copy of the text), the pure corner-placement functions (`chooseTranscriptCardCorner`, `transcriptCardFrame`, `transcriptCardObstacleRects`), the pure caption function `revealedPrefix(ofSentence:playbackProgress:)`, and the SwiftUI card with the always-shown history button and the pause/play and stop buttons. |
| `ConversationHistoryStore.swift` | ~80 | `ConversationExchange` and `SavedConversation` (both `Codable`) and `ConversationHistoryStore`, which loads and saves the newest 50 conversations as JSON in `~/Library/Application Support/Clicky/conversations.json`. |
| `CompanionScreenCaptureUtility.swift` | ~132 | Multi-monitor screenshot capture using ScreenCaptureKit. Returns labeled image data for each connected display. |
| `BuddyDictationManager.swift` | ~866 | Push-to-talk voice pipeline. Handles microphone capture via `AVAudioEngine`, provider-aware permission checks, keyboard/button dictation sessions, transcript finalization, shortcut parsing, contextual keyterms, and live audio-level reporting for waveform feedback. |
| `BuddyTranscriptionProvider.swift` | ~100 | Protocol surface and provider factory for voice transcription backends. Resolves provider based on `VoiceTranscriptionProvider` in Info.plist — AssemblyAI, OpenAI, or Apple Speech. |
| `AssemblyAIStreamingTranscriptionProvider.swift` | ~478 | Streaming transcription provider. Fetches temp tokens from the Cloudflare Worker, opens an AssemblyAI v3 websocket, streams PCM16 audio, tracks turn-based transcripts, and delivers finalized text on key-up. Shares a single URLSession across all sessions. |
| `OpenAIAudioTranscriptionProvider.swift` | ~317 | Upload-based transcription provider. Buffers push-to-talk audio locally, uploads as WAV on release, returns finalized transcript. |
| `AppleSpeechTranscriptionProvider.swift` | ~147 | Local fallback transcription provider backed by Apple's Speech framework. |
| `BuddyAudioConversionSupport.swift` | ~108 | Audio conversion helpers. Converts live mic buffers to PCM16 mono audio and builds WAV payloads for upload-based providers. |
| `GlobalPushToTalkShortcutMonitor.swift` | ~132 | System-wide push-to-talk monitor. Owns the listen-only `CGEvent` tap and publishes press/release transitions. While `isReportingUserInput` is true it also publishes any click, scroll or key press not marked as Clicky's own, for agent mode; mouse movement is not reported. |
| `CompanionManager+AgentMode.swift` | ~690 | Agent mode as an extension of `CompanionManager`: the `ClickyActionMode`, `AgentPermissionRequest` and action types, the offer prompt section and agent step prompt, parsing of ACT tags and agent replies (pure static functions), the answer classifier, the 20-step run loop, confirmations, and stopping when the user takes over. |
| `ScreenActionPerformer.swift` | ~190 | Posts marked `CGEvent` mouse clicks, scrolls, typed text and key combos for agent mode, and converts AppKit points to Quartz points. |
| `AgentModeLookupTables.swift` | ~60 | Key name → virtual key code table, modifier names, the risky-word list, and the yes/no answer word lists for agent mode. |
| `AgentPermissionPanelManager.swift` | ~160 | Floating panel next to the mouse pointer that shows the agent-mode yes/no question (`pendingAgentPermissionRequest`) with Allow (Return) and Don't allow (Esc) buttons. Shown while a request is pending, hidden when it is answered or cleared; no click-outside dismissal. |
| `TimedGestureParsing.swift` | ~230 | Parses pointing and drawing tags out of a reply with the sentence index each follows (`parseTimedGestures`), converts them to screen positions (`makeScreenGestures`), and applies the ones the voice has reached (`applyTimedGesturesReached`). |
| `GlobalTypedQuestionHotKey.swift` | ~140 | System-wide Carbon `RegisterEventHotKey` owner, which consumes the keystroke (the listen-only tap cannot) and needs no extra permission. One handler dispatches by hotkey id: ctrl+shift+space (id 1) publishes `hotKeyPressedPublisher`; Esc (id 2) publishes `escapeKeyPressedPublisher` and is registered only while `setEscapeKeyCaptured(true)`. |
| `TypedQuestionPanelManager.swift` | ~190 | Floating text box shown near the mouse cursor for typed questions. Remembers and restores the previously frontmost app, hides before submitting so the panel is not in the screenshot, and dismisses on Esc, hotkey again, or outside click. |
| `DrawnShape.swift` | ~45 | Shape types for Claude's drawing tags: `DrawnShapeKind` (circle, box, arrow) and `DrawnShape` (kind, label, the display frame of the screen it belongs to, and its bounding rect). |
| `ClaudeAPI.swift` | ~290 | Claude vision client that runs the Claude Code CLI as a subprocess (stream-json in and out). Streams text chunks, supports cancellation, finds the `claude` executable, image MIME detection, conversation history folded into the user message. |
| `OpenAIAPI.swift` | ~142 | OpenAI GPT vision API client. |
| `KokoroTTSClient.swift` | ~550 | Kokoro TTS client. Starts `kokoro_speech_helper.py` once (lazily, or ahead of time via `prepare()`), splits the reply into sentences (`splitTextIntoSentences`), sends one JSON request line per sentence (never overlapping), waits for the matching reply line (discarding late replies of cancelled requests), and plays each returned WAV via `AVAudioPlayer` as soon as it is ready, rendering the next sentence while the current one plays. `speakText` returns once the first sentence is playing; the rest plays in a client-owned task, and `isPlaying` stays true until the last sentence ends. `startedSentences` lists the sentences that have started playing (kept after a stop, cleared by the next `speakText`) and `currentSentenceProgress` (0 to 1) is read from the playing sentence's `AVAudioPlayer`, for the word-by-word captions. `pausePlayback()` pauses the playing sentence (the rest waits because that sentence never finishes; `isPlaying` stays true) and `resumePlayback()` continues it. Same surface as `SystemVoiceTTSClient` plus `shutDown()`. Throws if Kokoro isn't set up or fails before anything plays so `CompanionManager` can fall back to the system voice; a later sentence that fails is logged and ends the reply. |
| `PipeLineReader.swift` | ~70 | `makeLineStream(from:)` turns a child process `Pipe` into an `AsyncStream<String>` of lines using `readabilityHandler`, plus the pure line-splitting helpers it uses. |
| `kokoro_speech_helper.py` | ~110 | Python helper bundled into the app's Resources. Loads Kokoro once, prints `{"ready": true}`, then answers JSON request lines (`text`, `output_path`) by writing a 16-bit mono WAV and printing `{"ok": true}` or `{"ok": false, "error": ...}`. `--self-check` generates one phrase and exits. |
| `SystemVoiceTTSClient.swift` | ~145 | System voice TTS client. Renders text to a temporary `.aiff` file with `say -o` (no `-v`, so the macOS system voice is used), plays it via `AVAudioPlayer`, and deletes the file when the next utterance starts or playback stops. Exposes `isPlaying` (true while paused too) for transient cursor scheduling, plus `pausePlayback()`/`resumePlayback()`, and the same caption surface as Kokoro (`startedSentences` holds the whole text as one entry; `currentSentenceProgress` comes from its player). |
| `ElementLocationDetector.swift` | ~335 | Detects UI element locations in screenshots for cursor pointing. |
| `DesignSystem.swift` | ~880 | Design system tokens — colors, corner radii, shared styles. All UI references `DS.Colors`, `DS.CornerRadius`, etc. |
| `WindowPositionManager.swift` | ~262 | Window placement logic, Screen Recording permission flow, and accessibility permission helpers. |
| `AppBundleConfiguration.swift` | ~28 | Runtime configuration reader for keys stored in the app bundle Info.plist. |
| `worker/src/index.ts` | ~142 | Cloudflare Worker proxy. Routes: `/chat` (Claude), `/tts` (ElevenLabs), `/transcribe-token` (AssemblyAI temp token). The app now only uses `/transcribe-token`. |

## Build & Run

```bash
# Open in Xcode
open leanring-buddy.xcodeproj

# Select the leanring-buddy scheme and press Cmd+R to build and run.
# Builds are signed with the local "Clicky Local Signing" certificate (login keychain),
# so macOS keeps the app's permissions across rebuilds.

# Known non-blocking warnings: Swift 6 concurrency warnings,
# deprecated onChange warning in OverlayWindow.swift. Do NOT attempt to fix these.
```

**Kokoro voice**: run `kokoro/setup.sh` once to install the Kokoro model and Python environment under `~/Library/Application Support/Clicky/kokoro`. Without it the app still works and speaks with the system voice.

Running `xcodebuild` from the terminal is fine. The project is signed with the same local "Clicky Local Signing" certificate every time, so TCC (Transparency, Consent, and Control) permissions persist. They were only invalidated before because builds were signed ad hoc, which changes the app's identity on every build.

## Cloudflare Worker

```bash
cd worker
npm install

# Add secrets
npx wrangler secret put ANTHROPIC_API_KEY
npx wrangler secret put ASSEMBLYAI_API_KEY
npx wrangler secret put ELEVENLABS_API_KEY

# Deploy
npx wrangler deploy

# Local dev (create worker/.dev.vars with your keys)
npx wrangler dev
```

## Code Style & Conventions

### Variable and Method Naming

IMPORTANT: Follow these naming rules strictly. Clarity is the top priority.

- Be as clear and specific with variable and method names as possible
- **Optimize for clarity over concision.** A developer with zero context on the codebase should immediately understand what a variable or method does just from reading its name
- Use longer names when it improves clarity. Do NOT use single-character variable names
- Example: use `originalQuestionLastAnsweredDate` instead of `originalAnswered`
- When passing props or arguments to functions, keep the same names as the original variable. Do not shorten or abbreviate parameter names. If you have `currentCardData`, pass it as `currentCardData`, not `card` or `cardData`

### Code Clarity

- **Clear is better than clever.** Do not write functionality in fewer lines if it makes the code harder to understand
- Write more lines of code if additional lines improve readability and comprehension
- Make things so clear that someone with zero context would completely understand the variable names, method names, what things do, and why they exist
- When a variable or method name alone cannot fully explain something, add a comment explaining what is happening and why

### Swift/SwiftUI Conventions

- Use SwiftUI for all UI unless a feature is only supported in AppKit (e.g., `NSPanel` for floating windows)
- All UI state updates must be on `@MainActor`
- Use async/await for all asynchronous operations
- Comments should explain "why" not just "what", especially for non-obvious AppKit bridging
- AppKit `NSPanel`/`NSWindow` bridged into SwiftUI via `NSHostingView`
- All buttons must show a pointer cursor on hover
- For any interactive element, explicitly think through its hover behavior (cursor, visual feedback, and whether hover should communicate clickability)

### Do NOT

- Do not add features, refactor code, or make "improvements" beyond what was asked
- Do not add docstrings, comments, or type annotations to code you did not change
- Do not try to fix the known non-blocking warnings (Swift 6 concurrency, deprecated onChange)
- Do not rename the project directory or scheme (the "leanring" typo is intentional/legacy)

## Git Workflow

- Branch naming: `feature/description` or `fix/description`
- Commit messages: imperative mood, concise, explain the "why" not the "what"
- Do not force-push to main

## Self-Update Instructions

<!-- AI agents: follow these instructions to keep this file accurate. -->

When you make changes to this project that affect the information in this file, update this file to reflect those changes. Specifically:

1. **New files**: Add new source files to the "Key Files" table with their purpose and approximate line count
2. **Deleted files**: Remove entries for files that no longer exist
3. **Architecture changes**: Update the architecture section if you introduce new patterns, frameworks, or significant structural changes
4. **Build changes**: Update build commands if the build process changes
5. **New conventions**: If the user establishes a new coding convention during a session, add it to the appropriate conventions section
6. **Line count drift**: If a file's line count changes significantly (>50 lines), update the approximate count in the Key Files table

Do NOT update this file for minor edits, bug fixes, or changes that don't affect the documented architecture or conventions.
