//
//  ConversationHistoryStore.swift
//  leanring-buddy
//
//  Saves finished and in-progress conversations to disk so the user can
//  reopen and continue them after quitting and relaunching Clicky.
//

import Foundation

struct ConversationExchange: Codable, Equatable {
    let userTranscript: String
    let assistantResponse: String
}

struct SavedConversation: Codable, Identifiable, Equatable {
    let id: UUID
    let startDate: Date
    var exchanges: [ConversationExchange]
}

@MainActor
final class ConversationHistoryStore {
    private static let maximumSavedConversations = 50

    private let conversationsFileURL: URL

    /// Newest conversation first.
    private(set) var savedConversations: [SavedConversation] = []

    init() {
        let applicationSupportDirectoryURL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let clickyDirectoryURL = applicationSupportDirectoryURL.appendingPathComponent("Clicky")
        conversationsFileURL = clickyDirectoryURL.appendingPathComponent("conversations.json")

        loadSavedConversationsFromDisk()
    }

    /// Adds the conversation, or replaces the saved one with the same id, then writes the file.
    func saveConversation(_ conversation: SavedConversation) {
        var updatedConversations = savedConversations
        if let existingIndex = updatedConversations.firstIndex(where: { $0.id == conversation.id }) {
            updatedConversations[existingIndex] = conversation
        } else {
            updatedConversations.append(conversation)
        }

        let newestFirstConversations = updatedConversations.sorted { $0.startDate > $1.startDate }
        savedConversations = Array(newestFirstConversations.prefix(Self.maximumSavedConversations))

        writeSavedConversationsToDisk()
    }

    private func loadSavedConversationsFromDisk() {
        // A missing file is normal on first launch, so it is not an error.
        guard FileManager.default.fileExists(atPath: conversationsFileURL.path) else { return }

        do {
            let fileData = try Data(contentsOf: conversationsFileURL)
            let loadedConversations = try JSONDecoder().decode([SavedConversation].self, from: fileData)
            savedConversations = loadedConversations.sorted { $0.startDate > $1.startDate }
        } catch {
            print("⚠️ Could not load saved conversations: \(error)")
        }
    }

    private func writeSavedConversationsToDisk() {
        do {
            let clickyDirectoryURL = conversationsFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: clickyDirectoryURL, withIntermediateDirectories: true)

            let fileData = try JSONEncoder().encode(savedConversations)
            try fileData.write(to: conversationsFileURL, options: .atomic)
        } catch {
            print("⚠️ Could not save conversations: \(error)")
        }
    }
}
