//
//  KokoroTTSClient.swift
//  leanring-buddy
//
//  Speaks text with the local Kokoro voice. A long-running Python helper
//  (kokoro_speech_helper.py) keeps the model loaded and renders one sentence at
//  a time to a WAV file. This client plays each file as soon as it is ready and
//  renders the next sentence while the current one plays.
//

import AVFoundation
import Foundation
import NaturalLanguage

/// Where the Kokoro files created by `kokoro/setup.sh` live, and which voice to use.
private enum KokoroConfiguration {
    static let kokoroDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/Clicky/kokoro")
    static let pythonExecutableURL = kokoroDirectoryURL.appendingPathComponent("venv/bin/python")
    static let modelFileURL = kokoroDirectoryURL.appendingPathComponent("kokoro-v1.0.onnx")
    static let voicesFileURL = kokoroDirectoryURL.appendingPathComponent("voices-v1.0.bin")
    static let voiceName = "af_heart"
    static let helperScriptResourceName = "kokoro_speech_helper"
}

/// One JSON line written by the helper to its stdout.
private struct KokoroHelperReply {
    let isReadyNotice: Bool
    let isSuccess: Bool
    let errorMessage: String?

    init?(outputLine: String) {
        guard let lineData = outputLine.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return nil
        }
        isReadyNotice = payload["ready"] as? Bool ?? false
        isSuccess = payload["ok"] as? Bool ?? false
        errorMessage = payload["error"] as? String
    }
}

/// The caller currently waiting for the helper's next reply line.
private struct PendingReply {
    let requestNumber: Int
    let continuation: CheckedContinuation<KokoroHelperReply, Error>
    /// The WAV file this request asked the helper to write, if any.
    let audioFileURL: URL?
}

/// Splits a reply into trimmed, non-empty sentences so the first sentence can
/// be rendered and spoken while the rest is still being rendered.
func splitTextIntoSentences(_ text: String) -> [String] {
    let sentenceTokenizer = NLTokenizer(unit: .sentence)
    sentenceTokenizer.string = text

    var sentences: [String] = []
    sentenceTokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { sentenceRange, _ in
        let trimmedSentence = text[sentenceRange].trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSentence.isEmpty {
            sentences.append(trimmedSentence)
        }
        return true
    }
    return sentences
}

@MainActor
final class KokoroTTSClient: NSObject, AVAudioPlayerDelegate {
    /// The audio player for the sentence that is playing now. Kept alive so the
    /// audio finishes playing even if the caller doesn't hold a reference.
    private var audioPlayer: AVAudioPlayer?

    /// The audio file of the sentence that is playing now.
    private var currentAudioFileURL: URL?

    /// Every audio file the current reply has asked the helper to write and that
    /// has not been deleted yet, including a file still being rendered.
    private var replyAudioFileURLs: [URL] = []

    /// True from the moment the first sentence starts playing until the last one
    /// finishes, including the short gaps while the next sentence is still rendering.
    private var isReplyInProgress = false

    /// Every sentence of the current reply that has started playing, in order.
    /// The last one is the sentence playing now (or the one that just finished).
    /// Cleared when the next reply starts, not when playback stops, so the caller
    /// can still read what was spoken after a stop.
    private(set) var startedSentences: [String] = []

    /// True while the user has paused the reply. Playback of a sentence that
    /// starts while paused is held until `resumePlayback()`.
    private var isPlaybackPaused = false

    /// Plays the sentences after the first one. Owned by the client so
    /// `speakText` can return as soon as the first sentence is audible.
    private var replyPlaybackTask: Task<Void, Never>?

    /// Set by the player's delegate when the current sentence ends. Checked
    /// before waiting so a sentence that ended early is not waited on forever.
    private var hasCurrentSentenceFinished = false
    private var currentSentenceFinishedContinuation: CheckedContinuation<Void, Never>?

    private var helperProcess: Process?
    private var helperStandardInput: FileHandle?

    /// Completes when the helper has loaded the model and printed its ready line.
    private var helperStartupTask: Task<Void, Error>?

    private var pendingReply: PendingReply?
    private var nextRequestNumber = 0

    /// The helper answers requests in order, so a reply to a request that was
    /// cancelled while waiting must be read and thrown away before the next
    /// request's reply arrives. Each entry is the abandoned request's audio
    /// file, which is deleted when its reply arrives.
    private var abandonedReplyAudioFileURLs: [URL?] = []

    /// Starts the helper ahead of the first question so the model is already loaded.
    func prepare() {
        do {
            try startHelperIfNeeded()
        } catch {
            print("⚠️ Kokoro TTS: could not prepare the helper: \(error.localizedDescription)")
        }
    }

    /// Speaks `text` sentence by sentence with Kokoro. Returns once the first
    /// sentence has started playing; the remaining sentences are rendered and
    /// played in the background. Throws only if Kokoro isn't set up or fails
    /// before anything has played. A later sentence that fails is logged and
    /// ends the reply there.
    /// Cancellation-safe: the helper keeps running and its late reply is discarded.
    func speakText(_ text: String) async throws {
        stopPlayback()
        startedSentences = []

        let sentences = splitTextIntoSentences(text)
        guard let firstSentence = sentences.first else { return }

        let startupTask = try startHelperIfNeeded()
        // The startup task is not tied to this caller, so a cancelled caller waits
        // out the model load (well under a second) and then stops below.
        try await startupTask.value
        try Task.checkCancellation()

        let firstAudioFileURL = try await renderSentence(firstSentence)

        do {
            try Task.checkCancellation()
            try startPlayback(of: firstAudioFileURL, sentence: firstSentence)
        } catch {
            discardReplyAudioFile(firstAudioFileURL)
            throw error
        }

        isReplyInProgress = true
        let remainingSentences = Array(sentences.dropFirst())
        replyPlaybackTask = Task {
            await playRemainingSentences(remainingSentences)
        }
    }

    /// Whether a reply is being spoken, from the first sentence starting until
    /// the last one finishes. Stays true while the reply is paused.
    var isPlaying: Bool {
        isReplyInProgress
    }

    /// How much of the last started sentence's audio has played, from 0 to 1.
    /// Read from the audio player, so it stands still while paused and carries
    /// on after resuming. A sentence that has ended (or whose end has not been
    /// reported yet) counts as fully played.
    var currentSentenceProgress: Double {
        guard let audioPlayer, audioPlayer.duration > 0 else { return 0 }

        let hasPlayerStoppedOnItsOwn = !audioPlayer.isPlaying && !isPlaybackPaused
        if hasCurrentSentenceFinished || hasPlayerStoppedOnItsOwn {
            return 1
        }

        let playedShare = audioPlayer.currentTime / audioPlayer.duration
        return min(max(playedShare, 0), 1)
    }

    /// Pauses the sentence that is playing. The remaining sentences wait because
    /// the paused sentence never finishes; rendering them ahead can continue.
    func pausePlayback() {
        guard isReplyInProgress else { return }
        isPlaybackPaused = true
        audioPlayer?.pause()
    }

    /// Continues the paused sentence where it left off. A sentence that had
    /// already finished before the pause is not replayed; the next sentence
    /// starts on its own once it is ready.
    func resumePlayback() {
        guard isPlaybackPaused else { return }
        isPlaybackPaused = false
        if let audioPlayer, !hasCurrentSentenceFinished {
            audioPlayer.play()
        }
    }

    /// Stops any in-progress playback immediately, cancels the sentences that
    /// have not played yet, and deletes every audio file the reply created.
    func stopPlayback() {
        replyPlaybackTask?.cancel()
        replyPlaybackTask = nil

        audioPlayer?.stop()
        audioPlayer = nil
        currentAudioFileURL = nil
        isReplyInProgress = false
        isPlaybackPaused = false
        markCurrentSentenceFinished()

        // A request still waiting for the helper is abandoned right away. Its
        // file is deleted again when the helper's late reply arrives.
        if let pendingReply,
           let pendingAudioFileURL = pendingReply.audioFileURL,
           replyAudioFileURLs.contains(pendingAudioFileURL) {
            abandonPendingReply(requestNumber: pendingReply.requestNumber)
        }

        for replyAudioFileURL in replyAudioFileURLs {
            try? FileManager.default.removeItem(at: replyAudioFileURL)
        }
        replyAudioFileURLs = []
    }

    // MARK: - Sentence Playback

    /// Asks the helper to render one sentence and returns its audio file once ready.
    private func renderSentence(_ sentence: String) async throws -> URL {
        let audioFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clicky-speech-\(UUID().uuidString).wav")
        replyAudioFileURLs.append(audioFileURL)

        do {
            let requestLine = try makeRequestLine(text: sentence, outputFileURL: audioFileURL)
            try writeToHelper(requestLine)
            let reply = try await awaitNextReply(audioFileURL: audioFileURL)

            guard reply.isSuccess else {
                let failureMessage = reply.errorMessage ?? "unknown error"
                throw Self.makeError("Kokoro could not generate speech: \(failureMessage)")
            }
            return audioFileURL
        } catch {
            discardReplyAudioFile(audioFileURL)
            throw error
        }
    }

    private func startPlayback(of audioFileURL: URL, sentence: String) throws {
        let player = try AVAudioPlayer(contentsOf: audioFileURL)
        player.delegate = self
        audioPlayer = player
        currentAudioFileURL = audioFileURL
        hasCurrentSentenceFinished = false
        // A sentence that becomes ready while the reply is paused waits for resumePlayback().
        if !isPlaybackPaused {
            player.play()
        }
        print("🔊 Kokoro TTS: playing \(player.duration) seconds of audio")
        startedSentences.append(sentence)
    }

    /// Plays the sentences after the first one back to back. The next sentence
    /// is rendered while the current one plays, so it is usually ready the
    /// moment the current one ends. Only one request is ever in flight because
    /// the next request is sent only after the previous reply has arrived.
    private func playRemainingSentences(_ remainingSentences: [String]) async {
        do {
            for sentence in remainingSentences {
                async let nextAudioFileURL = renderSentence(sentence)

                let finishedAudioFileURL = currentAudioFileURL
                await waitForCurrentSentenceToFinish()
                if let finishedAudioFileURL {
                    discardReplyAudioFile(finishedAudioFileURL)
                }
                try Task.checkCancellation()

                let readyAudioFileURL = try await nextAudioFileURL
                try Task.checkCancellation()
                try startPlayback(of: readyAudioFileURL, sentence: sentence)
            }

            let lastAudioFileURL = currentAudioFileURL
            await waitForCurrentSentenceToFinish()
            try Task.checkCancellation()

            if let lastAudioFileURL {
                discardReplyAudioFile(lastAudioFileURL)
            }
            audioPlayer = nil
            currentAudioFileURL = nil
            isReplyInProgress = false
            replyPlaybackTask = nil
        } catch is CancellationError {
            // The reply was stopped; stopPlayback has already cleaned up.
        } catch {
            print("⚠️ Kokoro TTS: stopping the reply after a sentence failed: \(error.localizedDescription)")
            stopPlayback()
        }
    }

    private func waitForCurrentSentenceToFinish() async {
        if hasCurrentSentenceFinished { return }

        await withCheckedContinuation { continuation in
            currentSentenceFinishedContinuation = continuation
        }
    }

    private func markCurrentSentenceFinished() {
        hasCurrentSentenceFinished = true
        currentSentenceFinishedContinuation?.resume()
        currentSentenceFinishedContinuation = nil
    }

    private func discardReplyAudioFile(_ audioFileURL: URL) {
        try? FileManager.default.removeItem(at: audioFileURL)
        replyAudioFileURLs.removeAll { $0 == audioFileURL }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedPlayerIdentifier = ObjectIdentifier(player)
        Task { @MainActor in
            handlePlayerFinished(playerIdentifier: finishedPlayerIdentifier)
        }
    }

    /// Ignores a late callback from a player that was already replaced or stopped.
    private func handlePlayerFinished(playerIdentifier: ObjectIdentifier) {
        guard let audioPlayer, ObjectIdentifier(audioPlayer) == playerIdentifier else { return }
        markCurrentSentenceFinished()
    }

    /// Stops playback and shuts the helper down. Closing the helper's stdin
    /// makes it exit on its own; the terminate is a backstop.
    func shutDown() {
        stopPlayback()

        try? helperStandardInput?.close()
        if let helperProcess, helperProcess.isRunning {
            helperProcess.terminate()
        }
    }

    // MARK: - Helper Process

    private static func makeError(_ message: String) -> NSError {
        return NSError(
            domain: "KokoroTTS",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func throwIfKokoroIsNotSetUp() throws {
        let requiredFileURLs = [
            KokoroConfiguration.pythonExecutableURL,
            KokoroConfiguration.modelFileURL,
            KokoroConfiguration.voicesFileURL
        ]
        for requiredFileURL in requiredFileURLs {
            guard FileManager.default.fileExists(atPath: requiredFileURL.path) else {
                throw Self.makeError("Kokoro is not set up: missing \(requiredFileURL.path). Run kokoro/setup.sh.")
            }
        }
    }

    /// Launches the helper unless it is already running. Returns the task that
    /// completes once the helper has printed its ready line.
    @discardableResult
    private func startHelperIfNeeded() throws -> Task<Void, Error> {
        if let helperProcess, helperProcess.isRunning, let helperStartupTask {
            return helperStartupTask
        }

        try throwIfKokoroIsNotSetUp()

        guard let helperScriptPath = Bundle.main.path(
            forResource: KokoroConfiguration.helperScriptResourceName,
            ofType: "py"
        ) else {
            throw Self.makeError("kokoro_speech_helper.py is missing from the app bundle.")
        }

        let process = Process()
        process.executableURL = KokoroConfiguration.pythonExecutableURL
        process.arguments = [
            helperScriptPath,
            "--model-path", KokoroConfiguration.modelFileURL.path,
            "--voices-path", KokoroConfiguration.voicesFileURL.path,
            "--voice", KokoroConfiguration.voiceName
        ]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory

        let standardInputPipe = Pipe()
        let standardOutputPipe = Pipe()
        let standardErrorPipe = Pipe()
        process.standardInput = standardInputPipe
        process.standardOutput = standardOutputPipe
        process.standardError = standardErrorPipe

        // Writing to a pipe whose reader already exited raises SIGPIPE, which
        // would kill the app. Ignoring it turns it into a thrown error.
        signal(SIGPIPE, SIG_IGN)
        try process.run()

        helperProcess = process
        helperStandardInput = standardInputPipe.fileHandleForWriting
        discardAbandonedReplies()

        // Created before the output reader so a waiting caller is registered
        // before the ready line can be read.
        let startupTask = Task {
            let readyReply = try await awaitNextReply(audioFileURL: nil)
            guard readyReply.isReadyNotice else {
                throw Self.makeError("Kokoro helper sent an unexpected first line.")
            }
        }
        helperStartupTask = startupTask

        readHelperOutput(from: standardOutputPipe, process: process)
        drainHelperErrorOutput(from: standardErrorPipe)
        return startupTask
    }

    private func readHelperOutput(from standardOutputPipe: Pipe, process: Process) {
        Task {
            for await outputLine in makeLineStream(from: standardOutputPipe) {
                handleHelperOutputLine(outputLine, from: process)
            }
            handleHelperExit(process)
        }
    }

    /// Read continuously so a full stderr pipe can't stall the helper.
    private func drainHelperErrorOutput(from standardErrorPipe: Pipe) {
        Task {
            for await errorLine in makeLineStream(from: standardErrorPipe) {
                print("Kokoro helper: \(errorLine)")
            }
        }
    }

    private func makeRequestLine(text: String, outputFileURL: URL) throws -> Data {
        let request: [String: String] = [
            "text": text,
            "output_path": outputFileURL.path
        ]
        var requestLine = try JSONSerialization.data(withJSONObject: request)
        requestLine.append(UInt8(ascii: "\n"))
        return requestLine
    }

    private func writeToHelper(_ requestLine: Data) throws {
        guard let helperStandardInput else {
            throw Self.makeError("The Kokoro helper is not running.")
        }
        try helperStandardInput.write(contentsOf: requestLine)
    }

    // MARK: - Replies

    /// Waits for the helper's next reply line. Must be called with no suspension
    /// between writing the request and this call, so the reply cannot arrive first.
    /// If the calling task is cancelled, stops waiting and throws `CancellationError`;
    /// the reply that is still coming is then discarded when it arrives.
    private func awaitNextReply(audioFileURL: URL?) async throws -> KokoroHelperReply {
        nextRequestNumber += 1
        let requestNumber = nextRequestNumber

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingReply = PendingReply(
                    requestNumber: requestNumber,
                    continuation: continuation,
                    audioFileURL: audioFileURL
                )
            }
        } onCancel: {
            Task { @MainActor in
                abandonPendingReply(requestNumber: requestNumber)
            }
        }
    }

    /// The request number guards against a late cancellation hitting a newer request.
    private func abandonPendingReply(requestNumber: Int) {
        guard let pendingReply, pendingReply.requestNumber == requestNumber else { return }

        self.pendingReply = nil
        abandonedReplyAudioFileURLs.append(pendingReply.audioFileURL)
        pendingReply.continuation.resume(throwing: CancellationError())
    }

    private func handleHelperOutputLine(_ outputLine: String, from process: Process) {
        guard process === helperProcess else { return }

        guard let reply = KokoroHelperReply(outputLine: outputLine) else {
            print("⚠️ Kokoro TTS: ignoring unreadable helper line: \(outputLine)")
            return
        }

        if !abandonedReplyAudioFileURLs.isEmpty {
            let abandonedAudioFileURL = abandonedReplyAudioFileURLs.removeFirst()
            if let abandonedAudioFileURL {
                try? FileManager.default.removeItem(at: abandonedAudioFileURL)
            }
            return
        }

        guard let pendingReply else {
            print("⚠️ Kokoro TTS: ignoring a reply nobody is waiting for")
            return
        }

        self.pendingReply = nil
        pendingReply.continuation.resume(returning: reply)
    }

    /// Runs when the helper's stdout closes. Fails the waiting caller, if any, and
    /// forgets the process so the next `speakText` call starts a fresh helper.
    private func handleHelperExit(_ process: Process) {
        guard process === helperProcess else { return }
        print("⚠️ Kokoro TTS: helper exited")

        helperProcess = nil
        helperStandardInput = nil
        helperStartupTask = nil
        discardAbandonedReplies()

        if let pendingReply {
            self.pendingReply = nil
            pendingReply.continuation.resume(throwing: Self.makeError("The Kokoro helper exited unexpectedly."))
        }
    }

    private func discardAbandonedReplies() {
        for abandonedAudioFileURL in abandonedReplyAudioFileURLs {
            if let abandonedAudioFileURL {
                try? FileManager.default.removeItem(at: abandonedAudioFileURL)
            }
        }
        abandonedReplyAudioFileURLs = []
    }
}
