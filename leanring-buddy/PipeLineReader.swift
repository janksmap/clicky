//
//  PipeLineReader.swift
//  leanring-buddy
//
//  Reads a child process pipe as a stream of text lines.
//

import Foundation

/// Removes every complete line (ending in "\n") from `pendingData` and returns them
/// decoded as UTF-8. Bytes after the last "\n" stay in `pendingData` until more
/// data arrives. Splitting on raw bytes keeps a multi-byte character that is split
/// across two chunks intact.
func extractCompleteLines(from pendingData: inout Data) -> [String] {
    let newlineByte = UInt8(ascii: "\n")
    var completeLines: [String] = []

    while let newlineIndex = pendingData.firstIndex(of: newlineByte) {
        let lineData = pendingData[pendingData.startIndex..<newlineIndex]
        let lineText = String(decoding: lineData, as: UTF8.self)
        completeLines.append(lineText)
        pendingData.removeSubrange(pendingData.startIndex...newlineIndex)
    }

    return completeLines
}

/// Returns the text left over at end of file when the last line had no trailing "\n".
func extractFinalPartialLine(from pendingData: Data) -> String? {
    guard !pendingData.isEmpty else { return nil }
    return String(decoding: pendingData, as: UTF8.self)
}

/// Streams the lines written to a pipe's read end.
///
/// Do not use `FileHandle.bytes` for pipes: Foundation runs every `AsyncBytes`
/// read for the whole process on one serial queue, so a single idle pipe blocks
/// that queue and starves every other pipe reader in the app.
/// `readabilityHandler` is dispatch-source based, so an idle pipe blocks nothing.
func makeLineStream(from pipe: Pipe) -> AsyncStream<String> {
    let readHandle = pipe.fileHandleForReading

    return AsyncStream { continuation in
        var pendingData = Data()

        readHandle.readabilityHandler = { fileHandle in
            let newData = fileHandle.availableData

            if newData.isEmpty {
                fileHandle.readabilityHandler = nil
                if let finalPartialLine = extractFinalPartialLine(from: pendingData) {
                    continuation.yield(finalPartialLine)
                }
                continuation.finish()
                return
            }

            pendingData.append(newData)
            let completeLines = extractCompleteLines(from: &pendingData)
            for completeLine in completeLines {
                continuation.yield(completeLine)
            }
        }

        continuation.onTermination = { _ in
            readHandle.readabilityHandler = nil
        }
    }
}
