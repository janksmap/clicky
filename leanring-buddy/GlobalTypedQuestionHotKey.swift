//
//  GlobalTypedQuestionHotKey.swift
//  leanring-buddy
//
//  Registers the system-wide control + shift + space hotkey that opens the
//  typed-question box.
//

import Carbon
import Combine
import Foundation

final class GlobalTypedQuestionHotKey {
    let hotKeyPressedPublisher = PassthroughSubject<Void, Never>()

    private var registeredHotKeyReference: EventHotKeyRef?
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

        let hotKeyPressedCallback: EventHandlerUPP = { _, _, userInfo in
            guard let userInfo else { return OSStatus(eventNotHandledErr) }

            let globalTypedQuestionHotKey = Unmanaged<GlobalTypedQuestionHotKey>
                .fromOpaque(userInfo)
                .takeUnretainedValue()
            globalTypedQuestionHotKey.hotKeyPressedPublisher.send()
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
        let hotKeyIdentifier = EventHotKeyID(signature: OSType(0x434C4B59), id: 1)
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

    func stop() {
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
