//
//  AgentModeLookupTables.swift
//  leanring-buddy
//
//  Fixed word lists and key tables used by agent mode: virtual key codes and
//  modifier names for key combos, words that make an action need the user's
//  confirmation, and the words that count as a yes or a no.
//

import CoreGraphics

enum AgentModeLookupTables {

    // MARK: - Keys

    /// Maps a key name Claude may write (lowercase) to a macOS virtual key code
    /// for an ANSI keyboard.
    static let virtualKeyCodeByKeyName: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39, ",": 43, ".": 47, "/": 44, "`": 50
    ]

    /// Maps a modifier name Claude may write (lowercase) to the event flag it sets.
    static let modifierFlagByModifierName: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand,
        "shift": .maskShift,
        "option": .maskAlternate, "alt": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl
    ]

    // MARK: - Actions that need confirmation

    /// A click on a control labeled with one of these words, or a step described
    /// with one of them, is not performed until the user says yes.
    static let riskyWords: Set<String> = [
        "send", "buy", "pay", "purchase", "order", "checkout", "delete", "remove",
        "trash", "submit", "post", "publish", "transfer", "install"
    ]

    // MARK: - Answers to a permission question

    /// Punctuation, including apostrophes, is removed before matching, so
    /// "don't" is written "dont". Each entry is matched as whole words.
    static let declineAnswerPhrases: [String] = [
        "no", "nope", "dont", "do not", "stop", "cancel", "never mind", "not now"
    ]

    static let allowAnswerPhrases: [String] = [
        "yes", "yeah", "yep", "sure", "ok", "okay", "go ahead", "do it", "please do", "allow", "go for it"
    ]
}
