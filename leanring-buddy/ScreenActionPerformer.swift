//
//  ScreenActionPerformer.swift
//  leanring-buddy
//
//  Posts real mouse and keyboard events for agent mode. Every event carries
//  `clickyEventMarker` so the input monitor can tell Clicky's own events apart
//  from the user's.
//

import AppKit
import CoreGraphics

@MainActor
enum ScreenActionPerformer {

    /// Stored in `.eventSourceUserData` of every event Clicky posts.
    nonisolated static let clickyEventMarker: Int64 = 0x434C_4B59

    private static let mouseButtonHoldNanoseconds: UInt64 = 50_000_000
    private static let scrollLineCount: Int32 = 5
    private static let dragStepCount = 20
    private static let dragStepDelayNanoseconds: UInt64 = 15_000_000
    private static let dragSettleDelayNanoseconds: UInt64 = 100_000_000

    private static let eventSource = CGEventSource(stateID: .hidSystemState)

    // MARK: - Mouse

    static func click(atAppKitPoint appKitPoint: CGPoint) async {
        moveMouse(toAppKitPoint: appKitPoint)
        await pressAndReleaseLeftMouseButton(atAppKitPoint: appKitPoint, clickState: 1)
    }

    static func doubleClick(atAppKitPoint appKitPoint: CGPoint) async {
        moveMouse(toAppKitPoint: appKitPoint)
        await pressAndReleaseLeftMouseButton(atAppKitPoint: appKitPoint, clickState: 1)
        await pressAndReleaseLeftMouseButton(atAppKitPoint: appKitPoint, clickState: 2)
    }

    static func scroll(atAppKitPoint appKitPoint: CGPoint, scrollsUp: Bool) {
        moveMouse(toAppKitPoint: appKitPoint)

        let lineCountWithDirection = scrollsUp ? scrollLineCount : -scrollLineCount
        let scrollEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .line,
            wheelCount: 1,
            wheel1: lineCountWithDirection,
            wheel2: 0,
            wheel3: 0
        )
        // A new scroll event takes the cursor's old position, because the
        // mouse-moved event above has not reached the window server yet.
        scrollEvent?.location = quartzPoint(fromAppKitPoint: appKitPoint)
        post(scrollEvent)
    }

    /// Presses at the start point, drags in a straight line and lets go at the
    /// destination.
    static func drag(fromAppKitPoint startAppKitPoint: CGPoint, toAppKitPoint destinationAppKitPoint: CGPoint) async {
        moveMouse(toAppKitPoint: startAppKitPoint)
        let startQuartzPoint = quartzPoint(fromAppKitPoint: startAppKitPoint)
        let destinationQuartzPoint = quartzPoint(fromAppKitPoint: destinationAppKitPoint)

        let mouseDownEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseDown,
            mouseCursorPosition: startQuartzPoint,
            mouseButton: .left
        )
        mouseDownEvent?.setIntegerValueField(.mouseEventClickState, value: 1)
        post(mouseDownEvent)

        try? await Task.sleep(nanoseconds: dragSettleDelayNanoseconds)

        // Many apps only start a drag after they see the mouse move while the button is down
        for stepNumber in 1...dragStepCount {
            let progress = CGFloat(stepNumber) / CGFloat(dragStepCount)
            let intermediateQuartzPoint = CGPoint(
                x: startQuartzPoint.x + (destinationQuartzPoint.x - startQuartzPoint.x) * progress,
                y: startQuartzPoint.y + (destinationQuartzPoint.y - startQuartzPoint.y) * progress
            )
            let mouseDraggedEvent = CGEvent(
                mouseEventSource: eventSource,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: intermediateQuartzPoint,
                mouseButton: .left
            )
            mouseDraggedEvent?.setIntegerValueField(.mouseEventClickState, value: 1)
            post(mouseDraggedEvent)

            try? await Task.sleep(nanoseconds: dragStepDelayNanoseconds)
        }

        // Gives drop targets time to react before the button is released
        try? await Task.sleep(nanoseconds: dragSettleDelayNanoseconds)

        let mouseUpEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseUp,
            mouseCursorPosition: destinationQuartzPoint,
            mouseButton: .left
        )
        mouseUpEvent?.setIntegerValueField(.mouseEventClickState, value: 1)
        post(mouseUpEvent)
    }

    /// Converts a point in global AppKit coordinates (origin at the bottom left
    /// of the primary display) to Quartz coordinates (origin at the top left).
    nonisolated static func quartzPoint(fromAppKitPoint appKitPoint: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        return CGPoint(x: appKitPoint.x, y: primaryDisplayHeight - appKitPoint.y)
    }

    private static func quartzPoint(fromAppKitPoint appKitPoint: CGPoint) -> CGPoint {
        // The first screen is the primary display, the one whose top-left corner is the Quartz origin.
        let primaryDisplayHeight = NSScreen.screens.first?.frame.height ?? 0
        return quartzPoint(fromAppKitPoint: appKitPoint, primaryDisplayHeight: primaryDisplayHeight)
    }

    private static func moveMouse(toAppKitPoint appKitPoint: CGPoint) {
        let quartzPosition = quartzPoint(fromAppKitPoint: appKitPoint)
        let mouseMovedEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: quartzPosition,
            mouseButton: .left
        )
        post(mouseMovedEvent)
    }

    private static func pressAndReleaseLeftMouseButton(atAppKitPoint appKitPoint: CGPoint, clickState: Int64) async {
        let quartzPosition = quartzPoint(fromAppKitPoint: appKitPoint)

        let mouseDownEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseDown,
            mouseCursorPosition: quartzPosition,
            mouseButton: .left
        )
        mouseDownEvent?.setIntegerValueField(.mouseEventClickState, value: clickState)
        post(mouseDownEvent)

        try? await Task.sleep(nanoseconds: mouseButtonHoldNanoseconds)

        let mouseUpEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseUp,
            mouseCursorPosition: quartzPosition,
            mouseButton: .left
        )
        mouseUpEvent?.setIntegerValueField(.mouseEventClickState, value: clickState)
        post(mouseUpEvent)
    }

    // MARK: - Keyboard

    /// Types the text into whatever field has keyboard focus, one key down and
    /// one key up per character, because some apps (Chrome, Electron) only read
    /// the first character of an event.
    static func type(text: String) {
        for character in text {
            let utf16Units = Array(String(character).utf16)
            postUnicodeKeyEvent(utf16Units: utf16Units, isKeyDown: true)
            postUnicodeKeyEvent(utf16Units: utf16Units, isKeyDown: false)
        }
    }

    private static func postUnicodeKeyEvent(utf16Units: [UniChar], isKeyDown: Bool) {
        let keyEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: isKeyDown)
        keyEvent?.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: utf16Units)
        post(keyEvent)
    }

    /// Presses a combo such as "cmd+shift+t". Returns false, posting nothing,
    /// when the combo has an unknown key or modifier name.
    static func pressKeyCombo(_ keyCombo: String) -> Bool {
        guard let parsedKeyCombo = parseKeyCombo(keyCombo) else { return false }

        let keyDownEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: parsedKeyCombo.keyCode, keyDown: true)
        keyDownEvent?.flags = parsedKeyCombo.modifierFlags
        post(keyDownEvent)

        let keyUpEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: parsedKeyCombo.keyCode, keyDown: false)
        keyUpEvent?.flags = parsedKeyCombo.modifierFlags
        post(keyUpEvent)

        return true
    }

    /// Splits "cmd+shift+t" into modifier flags and a virtual key code.
    /// Returns nil when any part is not in the lookup tables.
    nonisolated static func parseKeyCombo(_ keyCombo: String) -> (keyCode: CGKeyCode, modifierFlags: CGEventFlags)? {
        let comboParts = keyCombo
            .lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        guard let keyName = comboParts.last,
              let keyCode = AgentModeLookupTables.virtualKeyCodeByKeyName[keyName] else {
            return nil
        }

        var modifierFlags: CGEventFlags = []
        for modifierName in comboParts.dropLast() {
            guard let modifierFlag = AgentModeLookupTables.modifierFlagByModifierName[modifierName] else {
                return nil
            }
            modifierFlags.insert(modifierFlag)
        }

        return (keyCode: keyCode, modifierFlags: modifierFlags)
    }

    // MARK: - Posting

    private static func post(_ event: CGEvent?) {
        guard let event else {
            print("⚠️ Clicky agent: couldn't create an input event")
            return
        }
        event.setIntegerValueField(.eventSourceUserData, value: clickyEventMarker)
        event.post(tap: .cghidEventTap)
    }
}
