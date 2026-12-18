//
//  SystemVoiceTTSClient.swift
//  leanring-buddy
//
//  Speaks text with the Mac's system voice by rendering it to an audio
//  file with the `say` command and playing that file back.
//

import AVFoundation
import Foundation

@MainActor
final class SystemVoiceTTSClient {
    /// The audio player for the current TTS playback. Kept alive so the
    /// audio finishes playing even if the caller doesn't hold a reference.
    private var audioPlayer: AVAudioPlayer?

    /// The rendered audio file for the current playback. Deleted when the
    /// next utterance starts or playback is stopped.
    private var currentAudioFileURL: URL?

    /// The text being spoken, once playback has started; empty before that and
    /// while a reply is still rendering. Kept after a stop, and cleared when the
    /// next reply starts, so the caller can still read what was spoken.
    /// An array to match `KokoroTTSClient.startedSentences`: the whole text is one entry.
    private(set) var startedSentences: [String] = []

    /// Renders `text` with the system voice and plays the resulting audio.
    /// Returns once playback has started. Throws if `say` fails.
    /// Cancellation-safe.
    func speakText(_ text: String) async throws {
        stopPlayback()
        startedSentences = []

        let audioFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clicky-speech-\(UUID().uuidString).aiff")
        currentAudioFileURL = audioFileURL

        // Speaking live through `say` cuts off the end of the audio, so the
        // speech is rendered to a complete file first and played from there.
        try await renderSpeechToFile(text: text, outputFileURL: audioFileURL)

        try Task.checkCancellation()

        let player = try AVAudioPlayer(contentsOf: audioFileURL)
        self.audioPlayer = player
        player.play()
        startedSentences = [text]
        print("🔊 System voice TTS: playing \(player.duration) seconds of audio")
    }

    /// True while the user has paused playback. A paused player reports
    /// `isPlaying == false`, so this keeps `isPlaying` true until playback is
    /// resumed or stopped.
    private var isPlaybackPaused = false

    /// Whether TTS audio is currently playing back, including while paused.
    var isPlaying: Bool {
        let isAudioPlayerPlaying = audioPlayer?.isPlaying ?? false
        return isAudioPlayerPlaying || isPlaybackPaused
    }

    /// How much of the text's audio has played, from 0 to 1. Read from the audio
    /// player, so it stands still while paused and carries on after resuming.
    /// A player that has stopped on its own has finished, which counts as fully played.
    var currentSentenceProgress: Double {
        guard let audioPlayer, audioPlayer.duration > 0 else { return 0 }

        let hasPlayerFinished = !audioPlayer.isPlaying && !isPlaybackPaused
        if hasPlayerFinished {
            return 1
        }

        let playedShare = audioPlayer.currentTime / audioPlayer.duration
        return min(max(playedShare, 0), 1)
    }

    func pausePlayback() {
        guard let audioPlayer, audioPlayer.isPlaying else { return }
        audioPlayer.pause()
        isPlaybackPaused = true
    }

    func resumePlayback() {
        guard isPlaybackPaused else { return }
        isPlaybackPaused = false
        audioPlayer?.play()
    }

    /// Stops any in-progress playback immediately and deletes its audio file.
    func stopPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        isPlaybackPaused = false

        if let currentAudioFileURL {
            try? FileManager.default.removeItem(at: currentAudioFileURL)
        }
        currentAudioFileURL = nil
    }

    /// Runs `/usr/bin/say` without blocking the main actor and waits for it
    /// to finish. No `-v` argument is passed, so `say` uses the voice chosen
    /// in macOS system settings. The `say` process is terminated if the
    /// calling task is cancelled while it renders.
    private func renderSpeechToFile(text: String, outputFileURL: URL) async throws {
        let sayProcess = Process()
        sayProcess.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sayProcess.arguments = ["-o", outputFileURL.path, text]

        let standardErrorPipe = Pipe()
        sayProcess.standardError = standardErrorPipe

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sayProcess.terminationHandler = { finishedProcess in
                    let standardErrorData = standardErrorPipe.fileHandleForReading.readDataToEndOfFile()
                    let standardErrorText = String(data: standardErrorData, encoding: .utf8) ?? ""

                    if finishedProcess.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let sayFailure = NSError(
                            domain: "SystemVoiceTTS",
                            code: Int(finishedProcess.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: "say exited with status \(finishedProcess.terminationStatus): \(standardErrorText)"]
                        )
                        continuation.resume(throwing: sayFailure)
                    }
                }

                do {
                    try sayProcess.run()
                } catch {
                    sayProcess.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if sayProcess.isRunning {
                sayProcess.terminate()
            }
        }
    }
}
