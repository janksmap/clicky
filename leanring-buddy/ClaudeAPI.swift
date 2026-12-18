//
//  ClaudeAPI.swift
//  Claude client that runs the Claude Code CLI in headless mode, so requests
//  use the user's Claude subscription instead of an API key.
//

import Foundation

/// One parsed line of the CLI's stream-json output.
nonisolated enum ClaudeCLIOutputLine: Equatable {
    /// The next piece of the reply text.
    case textDelta(String)
    /// The final line. `text` is the full reply, or the error message when `isError` is true.
    case result(text: String?, isError: Bool)
    /// Any other line type (system, assistant, rate_limit_event, ...).
    case ignored
}

/// Claude helper that streams a reply from the Claude Code CLI for progressive text display.
class ClaudeAPI {
    var model: String

    init(model: String = "claude-sonnet-5-5") {
        self.model = model
    }

    /// Send a vision request to Claude with streaming.
    /// Calls `onTextChunk` on the main actor each time new text arrives so the UI updates progressively.
    /// Returns the full text and total duration when the reply completes.
    func analyzeImageStreaming(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String,
        onTextChunk: @MainActor @Sendable (String) -> Void
    ) async throws -> (text: String, duration: TimeInterval) {
        return try await sendRequest(
            images: images,
            systemPrompt: systemPrompt,
            conversationHistory: conversationHistory,
            userPrompt: userPrompt,
            onTextChunk: onTextChunk
        )
    }

    /// Variant for validation requests where we don't need progressive display.
    func analyzeImage(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String
    ) async throws -> (text: String, duration: TimeInterval) {
        return try await sendRequest(
            images: images,
            systemPrompt: systemPrompt,
            conversationHistory: conversationHistory,
            userPrompt: userPrompt,
            onTextChunk: { _ in }
        )
    }

    private func sendRequest(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)],
        userPrompt: String,
        onTextChunk: @MainActor @Sendable (String) -> Void
    ) async throws -> (text: String, duration: TimeInterval) {
        let startTime = Date()

        let contentBlocks = Self.buildContentBlocks(
            images: images,
            conversationHistory: conversationHistory,
            userPrompt: userPrompt
        )
        let standardInputLine = try Self.makeStandardInputLine(contentBlocks: contentBlocks)
        let payloadMB = Double(standardInputLine.count) / 1_048_576.0
        print("🌐 Claude CLI request: \(String(format: "%.1f", payloadMB))MB, \(images.count) image(s)")

        let replyText = try await Self.runClaudeCLI(
            model: model,
            systemPrompt: systemPrompt,
            standardInputLine: standardInputLine,
            onTextChunk: onTextChunk
        )

        let duration = Date().timeIntervalSince(startTime)
        return (text: replyText, duration: duration)
    }

    // MARK: - Request Building

    /// Detects the MIME type of image data by inspecting the first bytes.
    /// Screen captures from ScreenCaptureKit are JPEG, but pasted images from the
    /// clipboard are PNG. The API rejects requests where the declared media_type
    /// doesn't match the actual image format.
    nonisolated private static func detectImageMediaType(for imageData: Data) -> String {
        // PNG files start with the 8-byte signature: 89 50 4E 47 0D 0A 1A 0A
        if imageData.count >= 4 {
            let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
            let firstFourBytes = [UInt8](imageData.prefix(4))
            if firstFourBytes == pngSignature {
                return "image/png"
            }
        }
        // Default to JPEG — screen captures use JPEG compression
        return "image/jpeg"
    }

    /// The CLI's stream-json input only accepts user messages, so earlier exchanges
    /// are written out as plain text at the start of the user message.
    /// Returns nil when there is no history.
    nonisolated static func conversationHistoryText(
        from conversationHistory: [(userPlaceholder: String, assistantResponse: String)]
    ) -> String? {
        guard !conversationHistory.isEmpty else { return nil }

        var historyLines = ["Earlier in this conversation:"]
        for (userPlaceholder, assistantResponse) in conversationHistory {
            historyLines.append("User: \(userPlaceholder)")
            historyLines.append("You: \(assistantResponse)")
        }
        return historyLines.joined(separator: "\n")
    }

    /// Builds the user message content: optional history text, then each labeled
    /// image (image block followed by its label), then the user prompt.
    nonisolated static func buildContentBlocks(
        images: [(data: Data, label: String)],
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)],
        userPrompt: String
    ) -> [[String: Any]] {
        var contentBlocks: [[String: Any]] = []

        if let historyText = conversationHistoryText(from: conversationHistory) {
            contentBlocks.append([
                "type": "text",
                "text": historyText
            ])
        }

        for image in images {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": detectImageMediaType(for: image.data),
                    "data": image.data.base64EncodedString()
                ]
            ])
            contentBlocks.append([
                "type": "text",
                "text": image.label
            ])
        }

        contentBlocks.append([
            "type": "text",
            "text": userPrompt
        ])
        return contentBlocks
    }

    /// The single JSON line (newline-terminated) that is written to the CLI's stdin.
    nonisolated static func makeStandardInputLine(contentBlocks: [[String: Any]]) throws -> Data {
        let inputMessage: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": contentBlocks
            ]
        ]
        var lineData = try JSONSerialization.data(withJSONObject: inputMessage)
        lineData.append(UInt8(ascii: "\n"))
        return lineData
    }

    // MARK: - Output Parsing

    /// Parses one stdout line. Only text deltas and the final result line matter;
    /// everything else (including unparseable lines) is ignored.
    nonisolated static func parseOutputLine(_ outputLine: String) -> ClaudeCLIOutputLine {
        guard let lineData = outputLine.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let lineType = payload["type"] as? String else {
            return .ignored
        }

        if lineType == "result" {
            let resultText = payload["result"] as? String
            let isError = payload["is_error"] as? Bool ?? false
            return .result(text: resultText, isError: isError)
        }

        // "event" holds a raw Messages API streaming event; only text deltas carry reply text.
        guard lineType == "stream_event",
              let event = payload["event"] as? [String: Any],
              let eventType = event["type"] as? String,
              eventType == "content_block_delta",
              let delta = event["delta"] as? [String: Any],
              let deltaType = delta["type"] as? String,
              deltaType == "text_delta",
              let textChunk = delta["text"] as? String else {
            return .ignored
        }
        return .textDelta(textChunk)
    }

    // MARK: - Running the CLI

    private static let claudeExecutablePathLock = NSLock()
    nonisolated(unsafe) private static var cachedClaudeExecutablePath: String?

    nonisolated private static func makeError(_ message: String) -> NSError {
        return NSError(
            domain: "ClaudeAPI",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    /// Finds the `claude` executable. Apps launched from Finder don't inherit the
    /// user's shell PATH, so the usual install locations are checked first and a
    /// login shell is asked as a last resort. The result is cached.
    nonisolated private static func resolveClaudeExecutablePath() throws -> String {
        claudeExecutablePathLock.lock()
        defer { claudeExecutablePathLock.unlock() }

        if let cachedClaudeExecutablePath {
            return cachedClaudeExecutablePath
        }

        let usualInstallPaths = [
            NSHomeDirectory() + "/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude"
        ]
        let usualInstallPathThatExists = usualInstallPaths.first { installPath in
            FileManager.default.isExecutableFile(atPath: installPath)
        }
        if let usualInstallPathThatExists {
            cachedClaudeExecutablePath = usualInstallPathThatExists
            return usualInstallPathThatExists
        }

        let shellProcess = Process()
        shellProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shellProcess.arguments = ["-lc", "command -v claude"]
        let shellOutputPipe = Pipe()
        shellProcess.standardOutput = shellOutputPipe
        shellProcess.standardError = FileHandle.nullDevice
        try shellProcess.run()
        let shellOutputData = shellOutputPipe.fileHandleForReading.readDataToEndOfFile()
        shellProcess.waitUntilExit()

        let shellOutputText = String(data: shellOutputData, encoding: .utf8) ?? ""
        let shellFoundPath = shellOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shellFoundPath.isEmpty,
              FileManager.default.isExecutableFile(atPath: shellFoundPath) else {
            throw makeError("Claude Code isn't installed or isn't on the PATH.")
        }

        cachedClaudeExecutablePath = shellFoundPath
        return shellFoundPath
    }

    /// Runs one headless Claude Code request and returns the full reply text.
    /// Terminates the child process and throws `CancellationError` if the surrounding task is cancelled.
    nonisolated private static func runClaudeCLI(
        model: String,
        systemPrompt: String,
        standardInputLine: Data,
        onTextChunk: @MainActor @Sendable (String) -> Void
    ) async throws -> String {
        let claudeExecutablePath = try resolveClaudeExecutablePath()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: claudeExecutablePath)
        process.arguments = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--include-partial-messages",
            "--verbose",
            "--system-prompt", systemPrompt,
            "--model", model,
            "--effort", "low",
            "--tools", "",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--setting-sources", "",
            "--no-session-persistence"
        ]
        // A neutral directory keeps any project's CLAUDE.md out of the request.
        process.currentDirectoryURL = FileManager.default.temporaryDirectory

        let standardInputPipe = Pipe()
        let standardOutputPipe = Pipe()
        let standardErrorPipe = Pipe()
        process.standardInput = standardInputPipe
        process.standardOutput = standardOutputPipe
        process.standardError = standardErrorPipe

        // Writing to a pipe whose reader already exited (for example after cancellation)
        // raises SIGPIPE, which would kill the app. Ignoring it turns it into a thrown error.
        signal(SIGPIPE, SIG_IGN)
        try process.run()

        // Written off the calling task because a large screenshot payload can block
        // until the CLI has read it.
        _ = Task.detached {
            let standardInputHandle = standardInputPipe.fileHandleForWriting
            defer { try? standardInputHandle.close() }
            try standardInputHandle.write(contentsOf: standardInputLine)
        }

        // Read concurrently so a full stderr pipe can't stall the CLI.
        let standardErrorTask = Task.detached { () -> String in
            var standardErrorLines: [String] = []
            for await standardErrorLine in makeLineStream(from: standardErrorPipe) {
                standardErrorLines.append(standardErrorLine)
            }
            return standardErrorLines.joined(separator: "\n")
        }

        var accumulatedResponseText = ""
        var finalResultText: String?
        var finalResultIsError = false

        await withTaskCancellationHandler {
            for await outputLine in makeLineStream(from: standardOutputPipe) {
                switch parseOutputLine(outputLine) {
                case .textDelta(let textChunk):
                    accumulatedResponseText += textChunk
                    // Send the accumulated text so far to the UI for progressive rendering
                    let currentAccumulatedText = accumulatedResponseText
                    await onTextChunk(currentAccumulatedText)
                case .result(let resultText, let isError):
                    finalResultText = resultText
                    finalResultIsError = isError
                case .ignored:
                    break
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }

        process.waitUntilExit()
        let standardErrorText = await standardErrorTask.value

        if Task.isCancelled {
            throw CancellationError()
        }

        if finalResultIsError {
            throw makeError(finalResultText ?? standardErrorText)
        }

        guard process.terminationStatus == 0 else {
            throw makeError("Claude Code exited with status \(process.terminationStatus): \(standardErrorText)")
        }

        return finalResultText ?? accumulatedResponseText
    }
}
