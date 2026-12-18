//
//  GlobalTypedQuestionHotKey.swift
//  leanring-buddy
//
//  Owns the system-wide Carbon hotkeys: control + shift + space, which opens
//  the typed-question box, and Esc, which is registered only while Clicky has
//  something on screen that Esc should dismiss.
//

import Carbon
import Combine
import Foundation

final class GlobalTypedQuestionHotKey {
    let hotKeyPressedPublisher = PassthroughSubject<Void, Never>()
    let escapeKeyPressedPublisher = PassthroughSubject<Void, Never>()

    private static let typedQuestionHotKeyIdentifier: UInt32 = 1
    private static let escapeHotKeyIdentifier: UInt32 = 2
    private static let hotKeySignature = OSType(0x434C4B59)

    private var registeredHotKeyReference: EventHotKeyRef?
    private var registeredEscapeHotKeyReference: EventHotKeyRef?
    private var installedEventHandlerReference: EventHandlerRef?

    deinit {
        stop()
    }

    func start() {
        guard registeredHotKeyReference == nil else { return }

        var hotKeyPressedEventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let hotKeyPressedCallback: EventHandlerUPP = { _, event, userInfo in
            guard let event, let userInfo else { return OSStatus(eventNotHandledErr) }

            var pressedHotKeyIdentifier = EventHotKeyID()
            let parameterStatus = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &pressedHotKeyIdentifier
            )
            guard parameterStatus == noErr else { return OSStatus(eventNotHandledErr) }

            let globalTypedQuestionHotKey = Unmanaged<GlobalTypedQuestionHotKey>
                .fromOpaque(userInfo)
                .takeUnretainedValue()

            switch pressedHotKeyIdentifier.id {
            case GlobalTypedQuestionHotKey.typedQuestionHotKeyIdentifier:
                globalTypedQuestionHotKey.hotKeyPressedPublisher.send()
            case GlobalTypedQuestionHotKey.escapeHotKeyIdentifier:
                globalTypedQuestionHotKey.escapeKeyPressedPublisher.send()
            default:
                return OSStatus(eventNotHandledErr)
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyPressedCallback,
            1,
            &hotKeyPressedEventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &installedEventHandlerReference
        )
        guard installStatus == noErr else {
            print("⚠️ Typed question hotkey: couldn't install event handler (status \(installStatus))")
            return
        }

        // A Carbon hotkey consumes the keystroke, so no space is typed into the
        // user's app. The listen-only CGEvent tap used for push-to-talk cannot do that.
        let hotKeyIdentifier = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.typedQuestionHotKeyIdentifier
        )
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(controlKey | shiftKey),
            hotKeyIdentifier,
            GetApplicationEventTarget(),
            0,
            &registeredHotKeyReference
        )
        if registerStatus != noErr {
            print("⚠️ Typed question hotkey: couldn't register control + shift + space (status \(registerStatus))")
        }
    }

    /// Registers or unregisters Esc. A registered Carbon hotkey consumes the
    /// keystroke, so the user's app does not receive that Esc; that is why Esc
    /// is registered only while it is needed. Does nothing if already in that state.
    func setEscapeKeyCaptured(_ isCaptured: Bool) {
        if isCaptured {
            guard registeredEscapeHotKeyReference == nil else { return }

            let escapeHotKeyIdentifier = EventHotKeyID(
                signature: Self.hotKeySignature,
                id: Self.escapeHotKeyIdentifier
            )
            let registerStatus = RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                escapeHotKeyIdentifier,
                GetApplicationEventTarget(),
                0,
                &registeredEscapeHotKeyReference
            )
            if registerStatus != noErr {
                print("⚠️ Escape hotkey: couldn't register Esc (status \(registerStatus))")
            }
        } else if let registeredEscapeHotKeyReference {
            UnregisterEventHotKey(registeredEscapeHotKeyReference)
            self.registeredEscapeHotKeyReference = nil
        }
    }

    func stop() {
        setEscapeKeyCaptured(false)

        if let registeredHotKeyReference {
            UnregisterEventHotKey(registeredHotKeyReference)
            self.registeredHotKeyReference = nil
        }

        if let installedEventHandlerReference {
            RemoveEventHandler(installedEventHandlerReference)
            self.installedEventHandlerReference = nil
        }
    }
}
