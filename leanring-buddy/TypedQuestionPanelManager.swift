//
//  TypedQuestionPanelManager.swift
//  leanring-buddy
//
//  Shows a small floating text box next to the mouse cursor where the user
//  can type a question instead of speaking it. Enter submits, Esc or a click
//  outside cancels. The panel is hidden before the question is submitted so
//  it never appears in the screenshot sent to Claude.
//

import AppKit
import SwiftUI

@MainActor
final class TypedQuestionPanelManager {
    private var panel: NSPanel?
    private var clickOutsideMonitor: Any?
    /// The text field inside the current panel, kept so it can be made the
    /// first responder right after the panel becomes the key window.
    private weak var typedQuestionTextField: NSTextField?

    private let onSubmitTypedQuestion: (String) -> Void
    private let panelWidth: CGFloat = 360
    private let panelHeight: CGFloat = 44
    private let gapFromMouseCursor: CGFloat = 12
    /// The app is never activated, so the user's app is already in front. The
    /// delay is still needed so the window server finishes removing the hidden
    /// panel from the screen before the screenshot is captured.
    private let delayBeforeSubmitInSeconds: Double = 0.15

    init(onSubmitTypedQuestion: @escaping (String) -> Void) {
        self.onSubmitTypedQuestion = onSubmitTypedQuestion
    }

    deinit {
        if let clickOutsideMonitor {
            NSEvent.removeMonitor(clickOutsideMonitor)
        }
    }

    func togglePanel() {
        if let panel, panel.isVisible {
            cancelAndHidePanel()
        } else {
            showPanelNearMouseCursor()
        }
    }

    // MARK: - Panel Lifecycle

    private func showPanelNearMouseCursor() {
        let typedQuestionPanel = panel ?? createPanel()
        panel = typedQuestionPanel

        // A fresh view each time so the text field starts empty.
        let typedQuestionView = TypedQuestionView(
            onTextFieldCreated: { [weak self] typedQuestionTextField in
                self?.typedQuestionTextField = typedQuestionTextField
            },
            onSubmit: { [weak self] typedQuestion in
                self?.hidePanelAndSubmit(typedQuestion: typedQuestion)
            },
            onCancel: { [weak self] in
                self?.cancelAndHidePanel()
            }
        )
        let hostingView = NSHostingView(rootView: typedQuestionView)
        hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        typedQuestionPanel.contentView = hostingView
        // Forces SwiftUI to build the text field now so it exists when focus is requested below.
        hostingView.layoutSubtreeIfNeeded()

        let panelSize = CGSize(width: panelWidth, height: panelHeight)
        typedQuestionPanel.setFrame(
            frameNearMouseCursor(panelSize: panelSize, gapFromMouseCursor: gapFromMouseCursor),
            display: true
        )

        // A non-activating key panel receives typing without activating the app,
        // so the user's app stays in front. The text field must be made first
        // responder explicitly once the panel is key, or typing goes nowhere.
        typedQuestionPanel.makeKeyAndOrderFront(nil)
        if let typedQuestionTextField {
            typedQuestionPanel.makeFirstResponder(typedQuestionTextField)
        }
        installClickOutsideMonitor()
    }

    private func createPanel() -> NSPanel {
        let typedQuestionPanel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        typedQuestionPanel.isFloatingPanel = true
        typedQuestionPanel.level = .floating
        typedQuestionPanel.isOpaque = false
        typedQuestionPanel.backgroundColor = .clear
        typedQuestionPanel.hasShadow = false
        typedQuestionPanel.hidesOnDeactivate = false
        typedQuestionPanel.isExcludedFromWindowsMenu = true
        typedQuestionPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        typedQuestionPanel.isMovableByWindowBackground = false
        return typedQuestionPanel
    }

    private func hidePanel() {
        panel?.orderOut(nil)
        removeClickOutsideMonitor()
    }

    private func cancelAndHidePanel() {
        hidePanel()
    }

    private func hidePanelAndSubmit(typedQuestion: String) {
        hidePanel()

        DispatchQueue.main.asyncAfter(deadline: .now() + delayBeforeSubmitInSeconds) { [weak self] in
            self?.onSubmitTypedQuestion(typedQuestion)
        }
    }

    // MARK: - Click Outside Dismissal

    /// A global monitor only sees clicks delivered to other apps, so any
    /// event it receives is a click outside the panel.
    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()

        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.cancelAndHidePanel()
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let clickOutsideMonitor {
            NSEvent.removeMonitor(clickOutsideMonitor)
            self.clickOutsideMonitor = nil
        }
    }
}

/// Places a panel just below and to the right of the mouse cursor,
/// shifted as needed so it stays fully on the screen the mouse is on.
@MainActor
func frameNearMouseCursor(panelSize: CGSize, gapFromMouseCursor: CGFloat) -> NSRect {
    let mouseLocation = NSEvent.mouseLocation
    let screenContainingMouse = NSScreen.screens.first { screen in
        screen.frame.contains(mouseLocation)
    } ?? NSScreen.main
    let visibleScreenFrame = screenContainingMouse?.visibleFrame ?? .zero

    var panelOriginX = mouseLocation.x + gapFromMouseCursor
    var panelOriginY = mouseLocation.y - gapFromMouseCursor - panelSize.height

    panelOriginX = min(panelOriginX, visibleScreenFrame.maxX - panelSize.width)
    panelOriginX = max(panelOriginX, visibleScreenFrame.minX)
    panelOriginY = min(panelOriginY, visibleScreenFrame.maxY - panelSize.height)
    panelOriginY = max(panelOriginY, visibleScreenFrame.minY)

    return NSRect(x: panelOriginX, y: panelOriginY, width: panelSize.width, height: panelSize.height)
}

private struct TypedQuestionView: View {
    let onTextFieldCreated: (NSTextField) -> Void
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        TypedQuestionTextField(
            onTextFieldCreated: onTextFieldCreated,
            onSubmit: onSubmit,
            onCancel: onCancel
        )
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .fill(DS.Colors.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .stroke(DS.Colors.borderSubtle, lineWidth: 1)
        )
    }
}

/// An AppKit text field is used instead of a SwiftUI TextField because the
/// panel needs to make it first responder directly after the panel becomes key.
private struct TypedQuestionTextField: NSViewRepresentable {
    let onTextFieldCreated: (NSTextField) -> Void
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSubmit: onSubmit, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSTextField {
        let typedQuestionTextField = NSTextField()
        typedQuestionTextField.isBordered = false
        typedQuestionTextField.drawsBackground = false
        typedQuestionTextField.focusRingType = .none
        typedQuestionTextField.font = NSFont.systemFont(ofSize: 14)
        typedQuestionTextField.textColor = NSColor(DS.Colors.textPrimary)
        typedQuestionTextField.placeholderString = "ask about your screen…"
        typedQuestionTextField.delegate = context.coordinator
        onTextFieldCreated(typedQuestionTextField)
        return typedQuestionTextField
    }

    func updateNSView(_ typedQuestionTextField: NSTextField, context: Context) {}

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let onSubmit: (String) -> Void
        let onCancel: () -> Void

        init(onSubmit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
            self.onSubmit = onSubmit
            self.onCancel = onCancel
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let trimmedTypedQuestion = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTypedQuestion.isEmpty {
                    onSubmit(trimmedTypedQuestion)
                }
                return true
            }

            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                onCancel()
                return true
            }

            return false
        }
    }
}
