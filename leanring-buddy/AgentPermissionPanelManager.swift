//
//  AgentPermissionPanelManager.swift
//  leanring-buddy
//
//  Shows the yes/no question of agent mode (the offer to do a task, or a
//  confirmation in the middle of a run) as a floating panel next to the mouse
//  cursor, so it is hard to miss. The panel stays until the request is
//  answered, by a button, Return, Esc, or a spoken or typed answer.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class AgentPermissionPanelManager {
    private let companionManager: CompanionManager
    private var panel: NSPanel?
    private var pendingRequestCancellable: AnyCancellable?

    private let panelWidth: CGFloat = 340
    private let gapFromMouseCursor: CGFloat = 12

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
    }

    func start() {
        // Published values change before they are stored, so wait a turn of the
        // main queue to be sure the pending request has its new value.
        pendingRequestCancellable = companionManager.$pendingAgentPermissionRequest
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pendingRequest in
                if let pendingRequest {
                    self?.showPanelNearMouseCursor(for: pendingRequest)
                } else {
                    self?.hidePanel()
                }
            }
    }

    // MARK: - Panel Lifecycle

    private func showPanelNearMouseCursor(for pendingRequest: AgentPermissionRequest) {
        let permissionPanel = panel ?? createPanel()
        panel = permissionPanel

        let permissionView = AgentPermissionView(
            questionText: pendingRequest.questionText,
            panelWidth: panelWidth,
            onAllow: { [weak self] in
                self?.companionManager.answerPendingAgentPermissionRequestFromButton(allow: true)
            },
            onDontAllow: { [weak self] in
                self?.companionManager.answerPendingAgentPermissionRequestFromButton(allow: false)
            }
        )
        let hostingView = NSHostingView(rootView: permissionView)
        hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: 100)
        permissionPanel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()

        // A long question wraps, so the height comes from the laid-out view
        let panelSize = CGSize(width: panelWidth, height: hostingView.fittingSize.height)
        permissionPanel.setFrame(
            frameNearMouseCursor(panelSize: panelSize, gapFromMouseCursor: gapFromMouseCursor),
            display: true
        )

        // A non-activating key panel receives Return and Esc without activating
        // the app, so the user's app stays in front.
        permissionPanel.makeKeyAndOrderFront(nil)
    }

    private func createPanel() -> NSPanel {
        let permissionPanel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        permissionPanel.isFloatingPanel = true
        permissionPanel.level = .floating
        permissionPanel.isOpaque = false
        permissionPanel.backgroundColor = .clear
        permissionPanel.hasShadow = false
        permissionPanel.hidesOnDeactivate = false
        permissionPanel.isExcludedFromWindowsMenu = true
        permissionPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        permissionPanel.isMovableByWindowBackground = false
        return permissionPanel
    }

    private func hidePanel() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)

        // The panel took keyboard focus without activating Clicky, and hiding it
        // doesn't return focus to the user's app, so Clicky's typed keys would go nowhere.
        let frontmostApplication = NSWorkspace.shared.frontmostApplication
        if let frontmostApplication, frontmostApplication != NSRunningApplication.current {
            frontmostApplication.activate()
        }
    }
}

private struct AgentPermissionView: View {
    let questionText: String
    let panelWidth: CGFloat
    let onAllow: () -> Void
    let onDontAllow: () -> Void

    /// The question is lowercase everywhere else because it is also spoken.
    private var questionTextWithCapitalFirstLetter: String {
        return questionText.prefix(1).uppercased() + questionText.dropFirst()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(questionTextWithCapitalFirstLetter)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(DS.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 12) {
                Spacer()

                buttonWithKeyHint(keyHint: "esc") {
                    Button("Don't allow", action: onDontAllow)
                        .dsSecondaryButtonStyle(isFullWidth: false)
                        .keyboardShortcut(.cancelAction)
                }

                buttonWithKeyHint(keyHint: "return") {
                    Button("Allow", action: onAllow)
                        .dsPrimaryButtonStyle(isFullWidth: false)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .fill(DS.Colors.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .stroke(DS.Colors.borderSubtle, lineWidth: 1)
        )
    }

    private func buttonWithKeyHint<ButtonView: View>(
        keyHint: String,
        @ViewBuilder button: () -> ButtonView
    ) -> some View {
        VStack(spacing: 4) {
            button()

            Text(keyHint)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
        }
    }
}
