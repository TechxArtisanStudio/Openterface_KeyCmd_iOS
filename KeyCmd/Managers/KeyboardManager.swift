// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

//
//  KeyboardManager.swift
//  KeyMod
//
//  Created on 2025/6/21.
//

import Foundation
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

class KeyboardManager: ObservableObject {
    var bleManager: BLEManager
    @Published var activeModifiers: Set<String> = []
    @Published var lockedModifiers: Set<String> = []
    @Published var capsLockActive: Bool = false
    @Published var pressedKeys: Set<HIDUsageID> = [] // Track currently pressed keys by HID usage ID
    /// Original HID → HID actually sent while Fn was held. Releases must use the
    /// mapped value even if Fn was lifted first, otherwise the mapped key sticks.
    private var fnMappedHIDs: [HIDUsageID: HIDUsageID] = [:]
    @Published var isGameMode: Bool = false // Track current mode
    @Published var isFnLocked: Bool = false // Fn lock for F1-F12 mapping
    /// True while the Apple Fn key is held. Fn has no USB HID usage of its own
    /// (Apple carries it in a vendor report), so it only remaps the keys the
    /// Mac keyboard would translate locally (arrows → Home/End/PgUp/PgDn,
    /// Backspace → forward delete).
    @Published private(set) var isFnPressed: Bool = false
    @Published var isSymbolMode: Bool = false // Symbol mode keyboard layout
    @Published var isSending: Bool = false    // True while handleTextInput is in-flight

    /// AltGr is active whenever the right Alt layer is held or latched.
    var isAltGrActive: Bool {
        activeModifiers.contains("AltGr")
            || activeModifiers.contains("RightAlt")
            || keyboardState.isAltGrPressed
    }
    private var sendCancelFlag = false
    private let sendLock = NSLock()
    let compositeKeyManager: CompositeKeyManager
    private let hapticManager = HapticFeedbackManager.shared
    private let logger = LogManager.shared
    let keyboardState = KeyboardState.shared

    /// Fn lock mapping: letter key → digit/F-key (matches Android CustomKeyboardView.resolveFnMapping).
    /// Row 1 (q-p) → 1-0, Row 2 (a-l) → F1-F9, Row 3 (z,x,c) → F10-F12.
    let fnMapping: [String: String] = [
        "q": "1", "w": "2", "e": "3", "r": "4", "t": "5",
        "y": "6", "u": "7", "i": "8", "o": "9", "p": "0",
        "a": "F1", "s": "F2", "d": "F3", "f": "F4", "g": "F5",
        "h": "F6", "j": "F7", "k": "F8", "l": "F9",
        "z": "F10", "x": "F11", "c": "F12",
        "backspace": "Delete"
    ]
    /// Short display labels for Fn-mapped keyCodes where the HID name is too long for the keycap.
    let fnDisplayAbbrev: [String: String] = ["Delete": "Del"]

    /// Key alternates definition matching Android XML keyAlternates attributes.
    /// Each entry: (label, symbolLabel, alternates, cornerHint)
    struct KeyDef {
        let label: String
        let symbolLabel: String
        let alternates: [String]  // ordered list of alternate chars
        let cornerHint: String
        let keyCode: String      // base key name for HID lookup
        let requiresShift: Bool  // true if this key needs shift modifier

        init(_ label: String, _ symbolLabel: String = "", _ alternates: [String] = [], _ cornerHint: String = "", _ keyCode: String? = nil, _ requiresShift: Bool = false) {
            self.label = label
            self.symbolLabel = symbolLabel
            self.alternates = alternates
            self.cornerHint = cornerHint
            self.keyCode = keyCode ?? label
            self.requiresShift = requiresShift
        }
    }

    /// Portrait letter key definitions with alternates
    /// Matches Android keyboard_lower_portrait_no_gui.xml (4 rows)
    let portraitLetterKeys: [[KeyDef]] = [
        [ // Row 1: q-p (10 letter keys, equal width)
            KeyDef("q", "Q", ["!", "1"], "!", "q"),
            KeyDef("w", "W", ["@", "2"], "@", "w"),
            KeyDef("e", "E", ["#", "3"], "#", "e"),
            KeyDef("r", "R", ["$", "4"], "$", "r"),
            KeyDef("t", "T", ["%", "5"], "%", "t"),
            KeyDef("y", "Y", ["^", "6"], "^", "y"),
            KeyDef("u", "U", ["&", "7"], "&", "u"),
            KeyDef("i", "I", ["*", "8"], "*", "i"),
            KeyDef("o", "O", [",", "9"], ",", "o"),
            KeyDef("p", "P", [".", "0"], ".", "p")
        ],
        [ // Row 2: Tab + a-l + Forward Delete
            KeyDef("Tab", "", [], "", "Tab"),
            KeyDef("a", "A", ["¥", "", "£", "€"], "¥", "a"),
            KeyDef("s", "S", ["", "", "`", "~"], "`", "s"),
            KeyDef("d", "D", ["", "-", "_"], "-", "d"),
            KeyDef("f", "F", ["", "+", "="], "+", "f"),
            KeyDef("g", "G", ["", "/", "?"], "/", "g"),
            KeyDef("h", "H", ["", "<", ">"], "<", "h"),
            KeyDef("j", "J", ["", "[", "]"], "[", "j"),
            KeyDef("k", "K", ["", "{", "}"], "{", "k"),
            KeyDef("l", "L", ["", "(", ")"], "(", "l"),
            KeyDef("Backspace", "", [], "", "Backspace")
        ],
        [ // Row 3: Shift + z-m + / + Enter
            KeyDef("Shift", "", [], "", "Shift"),
            KeyDef("z", "Z", ["'", "", ","], "'", "z"),
            KeyDef("x", "X", ["\""], "\"", "x"),
            KeyDef("c", "C", [";"], ";", "c"),
            KeyDef("v", "V", [":"], ":", "v"),
            KeyDef("b", "B", ["/"], "/", "b"),
            KeyDef("n", "N", ["|"], "|", "n"),
            KeyDef("m", "M", ["\\"], "\\", "m"),
            KeyDef("/", "?", ["?"], "?", "/"),
            KeyDef("Enter", "", [], "", "Enter")
        ],
        [ // Row 4: Fn + Ctrl + Space + Alt + Win
            KeyDef("Fn", "", [], "", "Fn"),
            KeyDef("Ctrl", "", [], "", "Ctrl"),
            KeyDef("Space", "", [], "", "Space"),
            KeyDef("Alt", "", [], "", "Alt"),
            KeyDef("Win", "", [], "", "Win")
        ]
    ]

    /// Windows-style portrait layout (target_os == "windows")
    /// Row 1: Esc F1-F12 (short height)
    let portraitWindowsFRow: [KeyDef] = [
        KeyDef("Esc", "", [], "", "Esc"),
        KeyDef("F1", "", [], "", "F1"),
        KeyDef("F2", "", [], "", "F2"),
        KeyDef("F3", "", [], "", "F3"),
        KeyDef("F4", "", [], "", "F4"),
        KeyDef("F5", "", [], "", "F5"),
        KeyDef("F6", "", [], "", "F6"),
        KeyDef("F7", "", [], "", "F7"),
        KeyDef("F8", "", [], "", "F8"),
        KeyDef("F9", "", [], "", "F9"),
        KeyDef("F10", "", [], "", "F10"),
        KeyDef("F11", "", [], "", "F11"),
        KeyDef("F12", "", [], "", "F12")
    ]

    /// Row 2: ` 1 2 3 4 5 6 7 8 9 0 - = Backspace (short height)
    let portraitWindowsNumberRow: [KeyDef] = [
        KeyDef("`", "~", [], "`", "`"),
        KeyDef("1", "!", [], "1", "1"),
        KeyDef("2", "@", [], "2", "2"),
        KeyDef("3", "#", [], "3", "3"),
        KeyDef("4", "$", [], "4", "4"),
        KeyDef("5", "%", [], "5", "5"),
        KeyDef("6", "^", [], "6", "6"),
        KeyDef("7", "&", [], "7", "7"),
        KeyDef("8", "*", [], "8", "8"),
        KeyDef("9", "(", [], "9", "9"),
        KeyDef("0", ")", [], "0", "0"),
        KeyDef("-", "_", [], "-", "-"),
        KeyDef("=", "+", [], "=", "="),
        KeyDef("Backspace", "", [], "", "Backspace")
    ]

    /// Row 3: Tab q w e r t y u i o p [ ] \ (normal height)
    let portraitWindowsRow3: [KeyDef] = [
        KeyDef("Tab", "", [], "", "Tab"),
        KeyDef("q", "Q", [], "q", "q"),
        KeyDef("w", "W", [], "w", "w"),
        KeyDef("e", "E", [], "e", "e"),
        KeyDef("r", "R", [], "r", "r"),
        KeyDef("t", "T", [], "t", "t"),
        KeyDef("y", "Y", [], "y", "y"),
        KeyDef("u", "U", [], "u", "u"),
        KeyDef("i", "I", [], "i", "i"),
        KeyDef("o", "O", [], "o", "o"),
        KeyDef("p", "P", [], "p", "p"),
        KeyDef("[", "{", [], "[", "["),
        KeyDef("]", "}", [], "]", "]"),
        KeyDef("\\", "|", [], "\\", "\\")
    ]

    /// Row 4: Caps a s d f g h j k l ; ' Enter (normal height)
    let portraitWindowsRow4: [KeyDef] = [
        KeyDef("Caps", "", [], "", "Caps"),
        KeyDef("a", "A", [], "a", "a"),
        KeyDef("s", "S", [], "s", "s"),
        KeyDef("d", "D", [], "d", "d"),
        KeyDef("f", "F", [], "f", "f"),
        KeyDef("g", "G", [], "g", "g"),
        KeyDef("h", "H", [], "h", "h"),
        KeyDef("j", "J", [], "j", "j"),
        KeyDef("k", "K", [], "k", "k"),
        KeyDef("l", "L", [], "l", "l"),
        KeyDef(";", ":", [], ";", ";"),
        KeyDef("'", "\"", [], "'", "'"),
        KeyDef("Enter", "", [], "", "Enter")
    ]

    /// Row 5: Shift z x c v b n m , . / Shift Up (normal height, Up arrow occupies rightmost slot)
    let portraitWindowsRow5: [KeyDef] = [
        KeyDef("Shift", "", [], "", "Shift"),
        KeyDef("z", "Z", [], "z", "z"),
        KeyDef("x", "X", [], "x", "x"),
        KeyDef("c", "C", [], "c", "c"),
        KeyDef("v", "V", [], "v", "v"),
        KeyDef("b", "B", [], "b", "b"),
        KeyDef("n", "N", [], "n", "n"),
        KeyDef("m", "M", [], "m", "m"),
        KeyDef(",", "<", [], ",", ","),
        KeyDef(".", ">", [], ".", "."),
        KeyDef("/", "?", [], "/", "/"),
        KeyDef("Shift", "", [], "", "Shift"),
        KeyDef("Up", "", [], "↑", "Up")
    ]

    /// Row 6: Ctrl Win Alt Space Alt Ctrl Left Down Right (normal height)
    let portraitWindowsRow6: [KeyDef] = [
        KeyDef("Ctrl", "", [], "", "Ctrl"),
        KeyDef("Win", "", [], "", "Win"),
        KeyDef("Alt", "", [], "", "Alt"),
        KeyDef("Space", "", [], "", "Space"),
        KeyDef("Alt", "", [], "", "Alt"),
        KeyDef("Ctrl", "", [], "", "Ctrl"),
        KeyDef("Left", "", [], "←", "Left"),
        KeyDef("Down", "", [], "↓", "Down"),
        KeyDef("Right", "", [], "→", "Right")
    ]

    // MARK: - Landscape Key Definitions (matches Android keyboard_lower_landscape_no_gui_*.xml)

    /// macOS landscape layout — symmetrical bottom row: Ctrl + Opt + Cmd + Space + Cmd + Opt + Ctrl
    /// Matches Android keyboard_lower_landscape_no_gui.xml
    let landscapeMacKeys: [[KeyDef]] = [
        [ // Row 1: Tab + q-p + Backspace
            KeyDef("Tab", "", [], "", "Tab"),
            KeyDef("q", "Q", ["!", "1"], "!", "q"),
            KeyDef("w", "W", ["@", "2"], "@", "w"),
            KeyDef("e", "E", ["#", "3"], "#", "e"),
            KeyDef("r", "R", ["$", "4"], "$", "r"),
            KeyDef("t", "T", ["%", "5"], "%", "t"),
            KeyDef("y", "Y", ["^", "6"], "^", "y"),
            KeyDef("u", "U", ["&", "7"], "&", "u"),
            KeyDef("i", "I", ["*", "8"], "*", "i"),
            KeyDef("o", "O", [",", "9"], ",", "o"),
            KeyDef("p", "P", [".", "0"], ".", "p"),
            KeyDef("Backspace", "", [], "", "Backspace")
        ],
        [ // Row 2: Fn + a-l + Delete
            KeyDef("Fn", "", [], "", "Fn"),
            KeyDef("a", "A", ["¥", "", "£", "€"], "¥", "a"),
            KeyDef("s", "S", ["", "", "`", "~"], "`", "s"),
            KeyDef("d", "D", ["", "-", "_"], "-", "d"),
            KeyDef("f", "F", ["", "+", "="], "+", "f"),
            KeyDef("g", "G", ["", "/", "?"], "/", "g"),
            KeyDef("h", "H", ["", "<", ">"], "<", "h"),
            KeyDef("j", "J", ["", "[", "]"], "[", "j"),
            KeyDef("k", "K", ["", "{", "}"], "{", "k"),
            KeyDef("l", "L", ["", "(", ")"], "(", "l"),
            KeyDef("Delete", "", [], "", "Delete")
        ],
        [ // Row 3: Shift + z-m + / + Enter
            KeyDef("Shift", "", [], "", "Shift"),
            KeyDef("z", "Z", ["'", "", ","], "'", "z"),
            KeyDef("x", "X", ["\""], "\"", "x"),
            KeyDef("c", "C", [";"], ";", "c"),
            KeyDef("v", "V", [":"], ":", "v"),
            KeyDef("b", "B", ["/"], "/", "b"),
            KeyDef("n", "N", ["|"], "|", "n"),
            KeyDef("m", "M", ["\\"], "\\", "m"),
            KeyDef("/", "?", ["?"], "?", "/"),
            KeyDef("Enter", "", [], "", "Enter")
        ],
        [ // Row 4: Ctrl + Opt + Cmd + Space + Cmd + Opt + Ctrl
            KeyDef("Ctrl", "", [], "", "Ctrl"),
            KeyDef("Option", "", [], "", "Alt"),
            KeyDef("Cmd", "", [], "", "Cmd"),
            KeyDef("Space", "", [], "", "Space"),
            KeyDef("Cmd", "", [], "", "Cmd"),
            KeyDef("Option", "", [], "", "Alt"),
            KeyDef("Ctrl", "", [], "", "Ctrl")
        ]
    ]

    /// Windows/Linux landscape layout — bottom row: Ctrl + Win + Alt + Space + Alt + App + Right Ctrl
    /// Matches Android keyboard_lower_landscape_no_gui.xml
    let landscapePcKeys: [[KeyDef]] = [
        [ // Row 1: Tab + q-p + Backspace
            KeyDef("Tab", "", [], "", "Tab"),
            KeyDef("q", "Q", ["!", "1"], "!", "q"),
            KeyDef("w", "W", ["@", "2"], "@", "w"),
            KeyDef("e", "E", ["#", "3"], "#", "e"),
            KeyDef("r", "R", ["$", "4"], "$", "r"),
            KeyDef("t", "T", ["%", "5"], "%", "t"),
            KeyDef("y", "Y", ["^", "6"], "^", "y"),
            KeyDef("u", "U", ["&", "7"], "&", "u"),
            KeyDef("i", "I", ["*", "8"], "*", "i"),
            KeyDef("o", "O", [",", "9"], ",", "o"),
            KeyDef("p", "P", [".", "0"], ".", "p"),
            KeyDef("Backspace", "", [], "", "Backspace")
        ],
        [ // Row 2: Fn + a-l + Forward Delete
            KeyDef("Fn", "", [], "", "Fn"),
            KeyDef("a", "A", ["¥", "", "£", "€"], "¥", "a"),
            KeyDef("s", "S", ["", "", "`", "~"], "`", "s"),
            KeyDef("d", "D", ["", "-", "_"], "-", "d"),
            KeyDef("f", "F", ["", "+", "="], "+", "f"),
            KeyDef("g", "G", ["", "/", "?"], "/", "g"),
            KeyDef("h", "H", ["", "<", ">"], "<", "h"),
            KeyDef("j", "J", ["", "[", "]"], "[", "j"),
            KeyDef("k", "K", ["", "{", "}"], "{", "k"),
            KeyDef("l", "L", ["", "(", ")"], "(", "l"),
            KeyDef("FwdDel", "", [], "", "Delete")
        ],
        [ // Row 3: Shift + z-m + / + Enter
            KeyDef("Shift", "", [], "", "Shift"),
            KeyDef("z", "Z", ["'", "", ","], "'", "z"),
            KeyDef("x", "X", ["\""], "\"", "x"),
            KeyDef("c", "C", [";"], ";", "c"),
            KeyDef("v", "V", [":"], ":", "v"),
            KeyDef("b", "B", ["/"], "/", "b"),
            KeyDef("n", "N", ["|"], "|", "n"),
            KeyDef("m", "M", ["\\"], "\\", "m"),
            KeyDef("/", "?", ["?"], "?", "/"),
            KeyDef("Enter", "", [], "", "Enter")
        ],
        [ // Row 4: Ctrl + Win + Alt + Space + Alt + App + Right Ctrl
            KeyDef("Ctrl", "", [], "", "Ctrl"),
            KeyDef("Win", "", [], "", "Win"),
            KeyDef("Alt", "", [], "", "Alt"),
            KeyDef("Space", "", [], "", "Space"),
            KeyDef("Alt", "", [], "", "Alt"),
            KeyDef("App", "", [], "", "App"),
            KeyDef("Ctrl", "", [], "", "Ctrl")
        ]
    ]

    /// Optional handler invoked (on the background thread) when a
    /// `<Macro>label</Macro>` token is encountered in
    /// `handleTextInputWithTokens`. Set by VoiceInputView to resolve
    /// macro-label invocations without introducing a circular dependency.
    var MacroHandler: ((String) -> Void)?

    /// Test hook: called before sending HID data. Set by tests to capture reports.
    /// Not used in production code.
    var hidReportCapture: ((UInt8, [UInt8]) -> Void)?

    init(bleManager: BLEManager) {
        self.bleManager = bleManager
        self.compositeKeyManager = CompositeKeyManager()
        self.compositeKeyManager.setKeyboardManager(self)
    }

    // ── BLE key timing helpers ───────────────────────────────────────────────
    /// Inter-key delay in microseconds (reads live from AISettings).
    private var keyDelayUs:    UInt32 { UInt32(AISettings.shared.bleKeyDelayMs) * 1_000 }
    /// Slightly longer delay used after modifier release / character commit.
    private var commitDelayUs: UInt32 { UInt32(AISettings.shared.bleKeyDelayMs + 20) * 1_000 }
    
    // HID keyboard usage code lookup via OpenterfaceCore (legacy fallback)
    private func hidCode(forKey key: String) -> UInt8? {
        let code = Keymod.hidCode(forKey: key)
        guard code >= 0 else { return nil }
        return UInt8(code)
    }

    /// Resolve a key name to the active layout's authoritative HID usage ID.
    /// The layout is the source of truth: its HID usage ID decides which physical
    /// key is sent, so QWERTZ/AZERTY/JIS need no string remapping.
    func hidUsageID(forKey key: String) -> HIDUsageID? {
        let layout = KeyboardLayoutManager.shared.currentLayout

        if let def = layout.keyDefinition(for: key) {
            return def.hidUsageID
        }
        let lowered = key.lowercased()
        if let def = layout.allKeys.first(where: { $0.keyName.lowercased() == lowered }) {
            return def.hidUsageID
        }
        if let named = Self.namedHIDUsageIDs[key] {
            return named
        }
        if let code = hidCode(forKey: key) {
            return HIDUsageID(rawValue: code)
        }
        return nil
    }

    /// Static HID names used by shortcuts/macros that may not appear in a layout.
    private static let namedHIDUsageIDs: [String: HIDUsageID] = [
        "Escape": .keyboardEscape, "Esc": .keyboardEscape,
        "Return": .keyboardEnter, "Enter": .keyboardEnter,
        "Space": .keyboardSpace, "Tab": .keyboardTab,
        "Backspace": .keyboardBackspace, "Delete": .keyboardDelete,
        "Insert": .keyboardInsert, "Home": .keyboardHome, "End": .keyboardEnd,
        "PageUp": .keyboardPageUp, "PageDown": .keyboardPageDown,
        "Up": .keyboardUpArrow, "Down": .keyboardDownArrow,
        "Left": .keyboardLeftArrow, "Right": .keyboardRightArrow,
        "Menu": .keyboardApplication,
        "LeftCtrl": .keyboardLeftCtrl, "RightCtrl": .keyboardRightCtrl,
        "LeftShift": .keyboardLeftShift, "RightShift": .keyboardRightShift,
        "LeftAlt": .keyboardLeftAlt, "RightAlt": .keyboardRightAlt, "AltGr": .keyboardRightAlt,
        "LeftWin": .keyboardLeftGUI, "RightWin": .keyboardRightGUI,
        "Cmd": .keyboardLeftGUI, "Win": .keyboardLeftGUI, "Super": .keyboardLeftGUI
    ]

    /// Canonical modifier name for a modifier HID usage ID, or nil for non-modifiers.
    func modifierName(forHID hid: HIDUsageID) -> String? {
        switch hid {
        case .keyboardLeftCtrl:  return "LeftCtrl"
        case .keyboardRightCtrl: return "RightCtrl"
        case .keyboardLeftShift: return "LeftShift"
        case .keyboardRightShift: return "RightShift"
        case .keyboardLeftAlt:   return "LeftAlt"
        case .keyboardRightAlt:  return "RightAlt"
        case .keyboardLeftGUI:   return "LeftWin"
        case .keyboardRightGUI:  return "RightWin"
        default: return nil
        }
    }

    // Modifier key bitmasks via KMod
    private func modifierMask(for key: String) -> UInt8? {
        switch key {
        case "Ctrl", "LeftCtrl", "RightCtrl":  return KMod.ctrl.rawValue
        case "Shift", "LeftShift", "RightShift": return KMod.shift.rawValue
        case "Alt", "Option", "LeftAlt": return KMod.alt.rawValue
        case "RightAlt", "AltGr": return KMod.rAlt.rawValue // AltGr = Right Alt (0x40)
        case "RightWin", "RightCmd": return KMod.rGui.rawValue
        case "Cmd", "Win", "Super", "LeftWin": return KMod.gui.rawValue
        default:      return nil
        }
    }
    
    // Handle key press events
    func handleKeyPress(_ key: String) {
        logger.log("Key pressed: \(key)", category: "Keyboard")

        // Trigger haptic feedback for key press
        hapticManager.triggerButtonPress()

        // Handle modifier keys with toggle behavior
        if modifierMask(for: key) != nil {
            handleModifierToggle(key)
            return
        }

        // Handle Caps Lock
        if key == "Caps" {
            capsLockActive.toggle()
            logger.log("Caps Lock: \(capsLockActive ? "ON" : "OFF")", category: "Keyboard")
            sendCapsLockState()
            return
        }

        // Map common aliases to standard names
        let keyAlias = mapKeyAlias(key)

        // Apply Fn lock mapping: if Fn is locked and this key maps to an F-key,
        // send the F-key instead of the letter.
        let effectiveKey = resolveFnKey(keyAlias) ?? keyAlias

        logger.log("Looking up HID code for key: '\(key)' -> alias: '\(keyAlias)' -> effective: '\(effectiveKey)'", category: "Keyboard")

        guard let hid = hidUsageID(forKey: effectiveKey) else {
            logger.log("Unknown key: \(key) (resolved: \(effectiveKey))", category: "Keyboard", level: .warning)
            return
        }

        logger.log("HID usage for '\(effectiveKey)': 0x\(String(format: "%02X", hid.rawValue))", category: "Keyboard")

        // Use KeyboardState for modifier byte
        let modifierByte = keyboardState.modifierByte
        let keyCodes: [UInt8] = [hid.rawValue, 0x00, 0x00, 0x00, 0x00, 0x00]

        // Send key press
        sendKeyboardData(modifier: modifierByte, keyCodes: keyCodes)

        // Send key release after a short delay (but keep modifiers active)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            let releaseModifierByte = self.keyboardState.modifierByte
            self.sendKeyboardData(modifier: releaseModifierByte, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        }
    }
    
    // MARK: - Synchronous macro key sending (called from background thread)

    /// Sends a key press and synchronously waits for its release before returning.
    /// Must be called from a **background** thread. Uses no asyncAfter so the
    /// caller can safely sequence the next key immediately after this returns.
    func sendKeyPressSynchronous(_ key: String) {
        var deadKeyNeedsSpace = false
        // Press — run on main thread
        DispatchQueue.main.sync {
            logger.log("Key pressed: \(key)", category: "Keyboard")
            hapticManager.triggerButtonPress()
            if modifierMask(for: key) != nil { handleModifierToggle(key); return }
            if key == "Caps" { capsLockActive.toggle(); sendCapsLockState(); return }
            let keyAlias = mapKeyAlias(key)
            let singleChar: Character? = keyAlias.count == 1 ? keyAlias.first : nil
            let isLetter = singleChar?.isLetter ?? false

            // The active layout is authoritative: it decides which physical key a
            // name refers to, so QWERTZ/AZERTY/JIS need no string remapping.
            var hid: HIDUsageID?
            // Modifier bits contributed by the character itself (Shift for "!",
            // AltGr for "@" on German layouts), separate from latched modifiers.
            var strokeModifiers: UInt8 = 0

            if let ch = singleChar, !isLetter {
                // Single symbols must resolve through the layout's stroke table
                // first: it carries the shift/AltGr layer ("!" = Shift+1, "@" =
                // AltGr+Q on DE) and knows dead keys. Looking up hidUsageID first
                // returned the bare key with no shift flag, so macro text sent
                // "1" instead of "!".
                let table = KeyboardTranslationTable(layout: KeyboardLayoutManager.shared.currentLayout)
                if let stroke = table.symbolStroke(forCharacter: ch, asciiFallback: { Keymod.hidCode(for: $0) }) {
                    hid = stroke.hidUsageID
                    strokeModifiers = stroke.modifiers
                    deadKeyNeedsSpace = stroke.isDeadKey
                }
            } else {
                hid = hidUsageID(forKey: keyAlias)
            }
            guard let hid else { return }

            // Shift is derived per key and OR'd into this report only: uppercase
            // letters need it unless Caps Lock already provides it; symbols carry
            // their layer in strokeModifiers. Deliberately not written back to
            // keyboardState, so an explicit <SHIFT> tag stays latched across the
            // tokens it wraps.
            let wantShift: Bool
            if let ch = singleChar, ch.isLetter {
                wantShift = ch.isUppercase != capsLockActive
            } else {
                wantShift = (strokeModifiers & KMod.shift.rawValue) != 0
            }
            let extraModifiers = strokeModifiers & ~KMod.shift.rawValue
            let modByte = keyboardState.modifierByte | extraModifiers | (wantShift ? KMod.shift.rawValue : 0)

            sendKeyboardData(modifier: modByte, keyCodes: [hid.rawValue, 0, 0, 0, 0, 0])
        }
        // Hold for 50 ms on background thread — no main-queue involvement
        usleep(50_000)
        // Release — always send all-zeros. The modifier state in activeModifiers
        // remains for the next key in a sequence; releaseAllKeys() (fired by the
        // closing tag) will send the final all-zeros cleanup report.
        DispatchQueue.main.sync {
            sendKeyboardData(modifier: 0x00, keyCodes: [0, 0, 0, 0, 0, 0])
        }
        if deadKeyNeedsSpace {
            // A dead key alone produces no character; commit it with Space, the
            // same way sendASCIICharInline does.
            DispatchQueue.main.sync {
                sendKeyboardData(modifier: 0x00, keyCodes: [HIDUsageID.keyboardSpace.rawValue, 0, 0, 0, 0, 0])
            }
            usleep(50_000)
            DispatchQueue.main.sync {
                sendKeyboardData(modifier: 0x00, keyCodes: [0, 0, 0, 0, 0, 0])
            }
        }
    }

    /// Add a modifier to activeModifiers **without** sending a BLE report.
    /// Used by token-loop handlers so that modifier tags like <CMD> only
    /// affect the next key press — no standalone modifier-press TX is sent.
    /// Must be called on the main thread.
    func addModifierSilently(_ modifier: String) {
        guard modifierMask(for: modifier) != nil else { return }
        activeModifiers.insert(modifier)
        keyboardState.updateModifierState(key: modifierToHIDUsageID(modifier), pressed: true)
        logger.log("\(modifier) queued (silent)", category: "Keyboard")
    }

    /// Track a modifier locally without sending a HID modifier-down report.
    /// Used in momentary-chord mode when chord-sustain HID is disabled — the modifier
    /// is included in the next regular-key HID report but no standalone modifier-down
    /// is sent to the host until a key is chorded.
    /// Must be called on the main thread.
    func addModifierTrackedOnly(_ modifier: String) {
        guard modifierMask(for: modifier) != nil else { return }
        activeModifiers.insert(modifier)
        // No standalone report is sent, but the state must be recorded: the next
        // regular key's 6KRO report takes its modifier byte from keyboardState.
        // Without this, Cmd+Tab reaches the host as a bare Tab.
        keyboardState.updateModifierState(key: modifierToHIDUsageID(modifier), pressed: true)
        logger.log("\(modifier) tracked (no HID report)", category: "Keyboard")
    }

    /// Remove a modifier from activeModifiers without sending a BLE report.
    /// Must be called on the main thread.
    func removeModifierSilently(_ modifier: String) {
        activeModifiers.remove(modifier)
        keyboardState.updateModifierState(key: modifierToHIDUsageID(modifier), pressed: false)
    }

    /// Clear all modifier and key tracking state without sending a BLE report.
    /// Use this in closing-tag handlers (</CMD> etc.) when the physical key-up
    /// was already sent by sendKeyPressSynchronous, so no duplicate TX is needed.
    /// Must be called on the main thread.
    func clearKeyStateSilently() {
        activeModifiers.removeAll()
        pressedKeys.removeAll()
        fnMappedHIDs.removeAll()
        isFnPressed = false
        keyboardState.clearAllModifiers()
        keyboardState.clearDeadKey()
        logger.log("Key state cleared (silent)", category: "Keyboard")
    }

    /// Sends a key combo (modifier + key) synchronously from a background thread.
    /// After releasing the key, restores the BLE modifier state to whatever
    /// activeModifiers currently holds — so that an outer <CMD>…</CMD> block
    /// keeps its modifier active until the closing tag fires releaseAllKeys().
    func sendKeyComboSynchronous(modifiers: [String], key: String) {
        DispatchQueue.main.sync {
            logger.log("Key combo: \(modifiers.joined(separator: "+"))+\(key)", category: "Keyboard")
            guard let keyCode = hidUsageID(forKey: key)?.rawValue else { return }
            var modByte: UInt8 = 0x00
            for m in modifiers { modByte |= modifierMask(for: m) ?? 0 }
            sendKeyboardData(modifier: modByte, keyCodes: [keyCode, 0, 0, 0, 0, 0])
        }
        usleep(50_000)
        DispatchQueue.main.sync {
            // Always release to all-zeros. activeModifiers retains the modifier
            // state for subsequent keys; releaseAllKeys() on </TAG> cleans up.
            sendKeyboardData(modifier: 0x00, keyCodes: [0, 0, 0, 0, 0, 0])
        }
    }

    // Handle modifier key toggling
    public func handleModifierToggle(_ modifier: String) {
        // Update KeyboardState
        let hidID = modifierToHIDUsageID(modifier)
        let isPressed = !activeModifiers.contains(modifier)
        keyboardState.updateModifierState(key: hidID, pressed: isPressed)

        if activeModifiers.contains(modifier) {
            activeModifiers.remove(modifier)
            logger.log("\(modifier) released", category: "Keyboard")
        } else {
            activeModifiers.insert(modifier)
            logger.log("\(modifier) pressed", category: "Keyboard")
        }

        // Send current modifier state using KeyboardState
        let modifierByte = keyboardState.modifierByte
        sendKeyboardData(modifier: modifierByte, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    /// Map modifier name to HID Usage ID
    private func modifierToHIDUsageID(_ modifier: String) -> HIDUsageID {
        switch modifier {
        case "Shift": return .keyboardLeftShift
        case "LeftShift": return .keyboardLeftShift
        case "RightShift": return .keyboardRightShift
        case "Ctrl": return .keyboardLeftCtrl
        case "LeftCtrl": return .keyboardLeftCtrl
        case "RightCtrl": return .keyboardRightCtrl
        case "Alt": return .keyboardLeftAlt
        case "LeftAlt": return .keyboardLeftAlt
        case "RightAlt": return .keyboardRightAlt
        case "AltGr": return .keyboardRightAlt
        case "Cmd", "Win": return .keyboardLeftGUI
        case "LeftWin": return .keyboardLeftGUI
        case "RightWin": return .keyboardRightGUI
        default: return .keyboardA // fallback
        }
    }
    
    // Send caps lock state
    private func sendCapsLockState() {
        let keyCodes: [UInt8] = [HIDUsageID.keyboardCapsLock.rawValue, 0x00, 0x00, 0x00, 0x00, 0x00]
        
        sendKeyboardData(modifier: 0x00, keyCodes: keyCodes)
        
        // Release caps lock key
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.sendKeyboardData(modifier: 0x00, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        }
    }
    
    // Handle key combinations (e.g., Ctrl+C)
    func handleKeyCombo(modifiers: [String], key: String) {
        logger.log("Key combo: \(modifiers.joined(separator: "+"))+\(key)", category: "Keyboard")

        guard let keyCode = hidUsageID(forKey: key)?.rawValue else {
            logger.log("Unknown key: \(key)", category: "Keyboard", level: .warning)
            return
        }

        // Temporarily set modifiers in KeyboardState for this combo
        var modifierByte: UInt8 = 0x00
        for modifier in modifiers {
            if let modifierMask = modifierMask(for: modifier) {
                modifierByte |= modifierMask
            }
        }

        let keyCodes: [UInt8] = [keyCode, 0x00, 0x00, 0x00, 0x00, 0x00]

        // Send key combo press
        sendKeyboardData(modifier: modifierByte, keyCodes: keyCodes)

        // Send key release after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.sendKeyboardData(modifier: 0x00, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        }
    }
    
    /// Send a raw HID keyboard report directly.
    /// Must be called from the main thread. Used by UnicodeManager for multi-step
    /// sequences (e.g., Windows Alt+NumPad hex input, Linux Ctrl+Shift+U).
    func sendRawHIDReport(modifierByte: UInt8, keyCodes: [UInt8]) {
        sendKeyboardData(modifier: modifierByte, keyCodes: keyCodes)
    }

    // Send keyboard data via BLE
    private func sendKeyboardData(modifier: UInt8, keyCodes: [UInt8]) {
        // Test hook: capture HID reports for testing
        hidReportCapture?(modifier, keyCodes)
        let packet = Keymod.buildKeyboard(modifiers: modifier, keys: keyCodes)
        bleManager.sendTouchData(data: packet)
    }

    /// Send a Consumer page media key report (CMD=0x03).
    /// bitmap: (byte1, byte2, byte3) — see firmware usbd_desc.c Report ID 0x02
    func sendMediaKey(bitmap: (UInt8, UInt8, UInt8)) {
        let press = Keymod.buildMedia(reportId: 0x02, bitmap: bitmap)
        bleManager.sendTouchData(data: press)
        // Release: all zeros
        let release = Keymod.buildMedia(reportId: 0x02, bitmap: (0, 0, 0))
        bleManager.sendTouchData(data: release)
    }

    /// Send an Apple function row report (CMD=0x03, Report ID 0x03).
    /// bitmap: 8-bit bitmap for F1-F4 Apple-specific functions
    ///   bit0: F1 Display Brightness Decrement
    ///   bit1: F2 Display Brightness Increment
    ///   bit2: F3 Mission Control
    ///   bit3: F4 Launchpad
    func sendAppleFnKey(bitmap: UInt8) {
        let press = Keymod.buildAppleFn(bitmap: bitmap)
        bleManager.sendTouchData(data: press)
        // Release: bitmap = 0
        let release = Keymod.buildAppleFn(bitmap: 0)
        bleManager.sendTouchData(data: release)
    }
    
    // Handle special keys that might need different behavior
    func handleSpecialKey(_ key: String) {
        switch key {
        case "Esc":
            handleKeyPress("Escape")
        case "Caps":
            handleKeyPress("Caps")
        default:
            handleKeyPress(key)
        }
    }

    // MARK: - Fn Layer & Fn Lock

    /// Press/release the momentary Apple Fn key. Fn itself is never sent as a
    /// HID key; only the combos below produce a report.
    func setFnPressed(_ pressed: Bool) {
        guard isFnPressed != pressed else { return }
        isFnPressed = pressed
        logger.log("Fn \(pressed ? "pressed" : "released")", category: "Keyboard")
    }

    /// HID to send for a key while Fn is held, or nil when Fn does not alter it.
    /// Mirrors Apple's local Fn layer: the Mac keyboard emits these usages
    /// itself, so a generic HID keyboard must do the translation app-side.
    private func fnLayerHID(for hid: HIDUsageID) -> HIDUsageID? {
        guard isFnPressed else { return nil }
        switch hid {
        case .keyboardLeftArrow:  return .keyboardHome
        case .keyboardRightArrow: return .keyboardEnd
        case .keyboardUpArrow:    return .keyboardPageUp
        case .keyboardDownArrow:  return .keyboardPageDown
        case .keyboardBackspace:  return .keyboardDelete
        default:                  return nil
        }
    }

    /// Resolve the effective key name when Fn lock is active.
    /// Matches Android CustomKeyboardView.resolveFnMapping(): q→F1, w→F2, ..., a→F11, s→F12.
    func resolveFnKey(_ key: String) -> String? {
        guard isFnLocked else { return nil }
        // Fn lock only applies to letter keys that map to F-keys
        return fnMapping[key.lowercased()]
    }

    /// Find the KeyDef for a given label in the portrait letter keys.
    func findKeyDef(for label: String) -> KeyDef? {
        for row in portraitLetterKeys {
            for kd in row {
                if kd.label == label { return kd }
            }
        }
        return nil
    }

    /// Select the appropriate landscape keyboard layout based on target OS.
    func landscapeKeys(for targetOS: TargetOS) -> [[KeyDef]] {
        switch targetOS {
        case .macOS: return landscapeMacKeys
        case .windows, .linux: return landscapePcKeys
        }
    }

    /// Check if a key is a modifier or special key that should not show alternates.
    func isModifierOrSpecialKey(_ label: String) -> Bool {
        let skipSet = ["Shift", "Ctrl", "Alt", "Cmd", "Win", "Fn", "Space", "Enter", "Backspace", "Caps", "Tab", "Esc", "Escape", "Delete", "Forward Delete", "FwdDel", "Del", "App", "Option"]
        return skipSet.contains(label)
    }

    /// Check if a key should have a long-press alternates popup.
    /// Matches Android CustomKeyboardView.shouldEnableAlternates().
    func shouldShowAlternates(for label: String) -> Bool {
        guard !isModifierOrSpecialKey(label) else { return false }
        guard !isFnLocked else { return false }
        guard label.count == 1 else { return false }
        // Only single-char letter/number/symbol keys
        return true
    }
    
    // Handle text input (for typing strings)
    func handleTextInput(_ text: String) {
        logger.log("Starting text input: \(text)", category: "Keyboard")
        logger.logCheckpoint("Text input started", category: "Keyboard")
        sendLock.lock()
        sendCancelFlag = false
        sendLock.unlock()
        isSending = true

        // Capture the active layout once so every character in this batch uses
        // the same mapping, even if the user switches layout mid-send.
        let table = KeyboardTranslationTable(layout: KeyboardLayoutManager.shared.currentLayout)

        DispatchQueue.global(qos: .userInitiated).async {
            for char in text {
                self.sendLock.lock()
                let cancelled = self.sendCancelFlag
                self.sendLock.unlock()
                if cancelled { break }

                // Line-control characters are layout-independent.
                if char == "\n" || char == "\r" {
                    self.sendKeyPressAndRelease(hid: .keyboardEnter)
                    usleep(self.keyDelayUs)
                    continue
                }
                if char == "\t" {
                    self.sendKeyPressAndRelease(hid: .keyboardTab)
                    usleep(self.keyDelayUs)
                    continue
                }

                // Prefer the layout's physical mapping (exact layer included).
                // This covers non-ASCII characters that exist on the selected
                // layout (é, ü, ß, …) without Unicode injection.
                if let stroke = table.stroke(forCharacter: char) {
                    if stroke.isDeadKey {
                        // Type a literal dead accent: dead key + Space.
                        self.sendKeyPressAndRelease(hid: stroke.hidUsageID, modifiers: stroke.modifiers)
                        self.sendKeyPressAndRelease(hid: .keyboardSpace)
                    } else {
                        self.sendKeyPressAndRelease(hid: stroke.hidUsageID, modifiers: stroke.modifiers)
                    }
                    usleep(self.keyDelayUs)
                    continue
                }

                let scalar = char.unicodeScalars.first?.value ?? 0
                if scalar > 0x7E {
                    UnicodeManager.shared.sendChar(char, keyboardManager: self)
                    usleep(self.keyDelayUs)
                    continue
                }

                // Characters absent from the layout fall back to US ASCII.
                let (code, needsShift) = Keymod.hidCode(for: char)
                if code >= 0, let hid = HIDUsageID(rawValue: UInt8(code)) {
                    self.sendKeyPressAndRelease(hid: hid, modifiers: needsShift ? KMod.shift.rawValue : 0)
                }
                usleep(self.keyDelayUs)
            }
            
            DispatchQueue.main.async {
                self.sendLock.lock()
                self.sendCancelFlag = false
                self.sendLock.unlock()
                self.isSending = false
                self.logger.logCheckpoint("Text input completed", category: "Keyboard")
            }
        }
    }

    /// Cancel an in-flight text send operation.
    func cancelSend() {
        sendLock.lock()
        sendCancelFlag = true
        sendLock.unlock()
    }
    
    /// Send a complete key press and release cycle synchronously.
    /// Internal so that UnicodeManager can use it from a background thread.
    /// If `hidCode` is provided, it is used directly instead of looking up `key`.
    func sendKeyPressAndRelease(modifiers: [String] = [], key: String, rawHidCode: UInt8? = nil) {
        let keyCode: UInt8
        if let code = rawHidCode {
            keyCode = code
        } else {
            guard let hid = hidUsageID(forKey: key) else {
                logger.log("Unknown key: \(key)", category: "Keyboard", level: .warning)
                return
            }
            keyCode = hid.rawValue
        }

        logger.log("Key pressed: \(key)", category: "Keyboard")

        // Calculate modifier byte from provided modifiers
        var modifierByte: UInt8 = 0x00
        for modifier in modifiers {
            if let modifierMask = modifierMask(for: modifier) {
                modifierByte |= modifierMask
            }
        }

        sendKeyboardData(modifier: modifierByte, keyCodes: [keyCode, 0x00, 0x00, 0x00, 0x00, 0x00])
        usleep(commitDelayUs)
        sendKeyboardData(modifier: 0x00, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    /// Send a press+release for an exact HID usage ID and modifier byte.
    /// Thread-safe: only builds HID packets, never touches UI.
    func sendKeyPressAndRelease(hid: HIDUsageID, modifiers: UInt8 = 0) {
        sendKeyboardData(modifier: modifiers, keyCodes: [hid.rawValue, 0x00, 0x00, 0x00, 0x00, 0x00])
        usleep(commitDelayUs)
        sendKeyboardData(modifier: 0x00, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    /// Send a single printable ASCII character using the active layout's
    /// character-to-key mapping. Thread-safe — calls sendKeyPressAndRelease
    /// which builds HID packets without touching UI.
    func sendASCIICharInline(_ char: Character) {
        let table = KeyboardTranslationTable(layout: KeyboardLayoutManager.shared.currentLayout)
        if let stroke = table.stroke(forCharacter: char) {
            if stroke.isDeadKey {
                sendKeyPressAndRelease(hid: stroke.hidUsageID, modifiers: stroke.modifiers)
                sendKeyPressAndRelease(hid: .keyboardSpace)
            } else {
                sendKeyPressAndRelease(hid: stroke.hidUsageID, modifiers: stroke.modifiers)
            }
            return
        }

        switch char {
        case "\n", "\r":
            sendKeyPressAndRelease(hid: .keyboardEnter)
        case "\t":
            sendKeyPressAndRelease(hid: .keyboardTab)
        case " ":
            sendKeyPressAndRelease(hid: .keyboardSpace)
        default:
            let (code, needsShift) = Keymod.hidCode(for: char)
            if code >= 0, let hid = HIDUsageID(rawValue: UInt8(code)) {
                sendKeyPressAndRelease(hid: hid, modifiers: needsShift ? KMod.shift.rawValue : 0)
            }
        }
    }

    // Convenience methods for common actions
    func sendCopy() {
        handleKeyCombo(modifiers: ["Cmd"], key: "C")
    }
    
    func sendPaste() {
        handleKeyCombo(modifiers: ["Cmd"], key: "V")
    }
    
    func sendCut() {
        handleKeyCombo(modifiers: ["Cmd"], key: "X")
    }
    
    func sendUndo() {
        handleKeyCombo(modifiers: ["Cmd"], key: "Z")
    }
    
    func sendSelectAll() {
        handleKeyCombo(modifiers: ["Cmd"], key: "A")
    }
    
    // Additional common shortcuts
    func sendRedo() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "Y")
    }
    
    func sendFind() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "F")
    }
    
    func sendSave() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "S")
    }
    
    func sendNew() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "N")
    }
    
    func sendOpen() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "O")
    }
    
    func sendNewTab() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "T")
    }
    
    func sendCloseTab() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "W")
    }
    
    func sendNextTab() {
        handleKeyCombo(modifiers: ["Ctrl"], key: "Tab")
    }
    
    // System shortcuts
    func sendAltF4() {
        handleKeyCombo(modifiers: ["Alt"], key: "F4")
    }
    
    func sendCtrlAltDel() {
        handleKeyCombo(modifiers: ["Ctrl", "Alt"], key: "Delete")
    }
    
    func sendWinL() {
        handleKeyCombo(modifiers: ["Cmd"], key: "L")
    }
    
    func sendWinD() {
        handleKeyCombo(modifiers: ["Cmd"], key: "D")
    }
    
    func clearAllModifiers() {
        activeModifiers.removeAll()
        lockedModifiers.removeAll()
        // Clear KeyboardState modifier state
        keyboardState.clearAllModifiers()
        sendKeyboardData(modifier: 0x00, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        print("All modifiers cleared")
    }
    
    // MARK: - Gamepad Key Control Methods
    
    // Handle key press down (without auto-release) - supports single key
    func handleKeyDown(_ key: String) {
        handleKeysDown([key])
    }

    /// HID-keyed key-down. Use this for on-screen keys: the layout's HID usage
    /// ID is authoritative and is sent verbatim.
    func handleKeyDown(hid: HIDUsageID) {
        handleKeysDown(hids: [hid])
    }
    
    // Handle multiple keys press down simultaneously (for composite directions)
    func handleKeysDown(_ keys: [String]) {
        logger.log("Keys down: \(keys.joined(separator: ", "))", category: "Keyboard")

        var hids: [HIDUsageID] = []
        for key in keys {
            // Modifiers are tracked by name so the UI's sticky/locked sets work.
            if modifierMask(for: key) != nil {
                if !activeModifiers.contains(key) {
                    activeModifiers.insert(key)
                    logger.log("\(key) pressed", category: "Keyboard")
                }
                keyboardState.updateModifierState(key: modifierToHIDUsageID(key), pressed: true)
                continue
            }

            if key == "Caps" {
                capsLockActive.toggle()
                logger.log("Caps Lock: \(capsLockActive ? "ON" : "OFF")", category: "Keyboard")
                sendCapsLockState()
                continue
            }

            let keyAlias = mapKeyAlias(key)
            guard let hid = hidUsageID(forKey: keyAlias) else {
                logger.log("Unknown key: \(key)", category: "Keyboard", level: .warning)
                continue
            }
            hids.append(hid)
        }

        handleKeysDown(hids: hids)
    }

    func handleKeysDown(hids: [HIDUsageID]) {
        for hid in hids {
            if let modifier = modifierName(forHID: hid) {
                if !activeModifiers.contains(modifier) {
                    activeModifiers.insert(modifier)
                    logger.log("\(modifier) pressed", category: "Keyboard")
                }
                keyboardState.updateModifierState(key: hid, pressed: true)
                continue
            }
            if hid == .keyboardCapsLock {
                capsLockActive.toggle()
                logger.log("Caps Lock: \(capsLockActive ? "ON" : "OFF")", category: "Keyboard")
                sendCapsLockState()
                continue
            }
            let sentHID = fnLayerHID(for: hid) ?? hid
            if sentHID != hid {
                fnMappedHIDs[hid] = sentHID
            }
            pressedKeys.insert(sentHID)
        }
        sendPressedKeysReport()
    }
    
    // Handle key release - supports single key
    func handleKeyUp(_ key: String) {
        handleKeysUp([key])
    }

    /// HID-keyed key-up, paired with `handleKeyDown(hid:)`.
    func handleKeyUp(hid: HIDUsageID) {
        handleKeysUp(hids: [hid])
    }
    
    // Handle multiple keys release simultaneously
    func handleKeysUp(_ keys: [String]) {
        logger.log("Keys up: \(keys.joined(separator: ", "))", category: "Keyboard")

        for key in keys {
            if modifierMask(for: key) != nil {
                if lockedModifiers.contains(key) { continue }
                if activeModifiers.contains(key) {
                    activeModifiers.remove(key)
                    logger.log("\(key) released", category: "Keyboard")
                }
                keyboardState.updateModifierState(key: modifierToHIDUsageID(key), pressed: false)
                continue
            }

            let keyAlias = mapKeyAlias(key)
            if let hid = hidUsageID(forKey: keyAlias) {
                pressedKeys.remove(fnMappedHIDs.removeValue(forKey: hid) ?? hid)
            }
        }

        sendPressedKeysReport()
    }

    func handleKeysUp(hids: [HIDUsageID]) {
        for hid in hids {
            if let modifier = modifierName(forHID: hid) {
                if lockedModifiers.contains(modifier) { continue }
                activeModifiers.remove(modifier)
                keyboardState.updateModifierState(key: hid, pressed: false)
                continue
            }
            pressedKeys.remove(fnMappedHIDs.removeValue(forKey: hid) ?? hid)
        }
        sendPressedKeysReport()
    }

    /// Send one 6KRO report containing every currently held HID key.
    /// No name lookup happens here, so any layout's HID codes pass through.
    private func sendPressedKeysReport() {
        var keyCodes: [UInt8] = []
        for hid in pressedKeys where keyCodes.count < 6 {
            keyCodes.append(hid.rawValue)
        }
        while keyCodes.count < 6 {
            keyCodes.append(0x00)
        }
        sendKeyboardData(modifier: keyboardState.modifierByte, keyCodes: keyCodes)
    }
    
    // Helper method to map key aliases
    private func mapKeyAlias(_ key: String) -> String {
        switch key {
        case "↑": return "Up"
        case "↓": return "Down"
        case "←": return "Left"
        case "→": return "Right"
        case "PgUp": return "PageUp"
        case "PgDn": return "PageDown"
        case "Home", "home": return "Home"
        case "End", "end": return "End"
        default: return key
        }
    }
    
    // Release all currently pressed keys
    func releaseAllKeys() {
        pressedKeys.removeAll()
        activeModifiers.removeAll()
        lockedModifiers.removeAll()
        fnMappedHIDs.removeAll()
        isFnPressed = false
        keyboardState.reset()
        sendKeyboardData(modifier: 0x00, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        logger.log("All keys released", category: "Keyboard")
    }

    /// Lock a modifier (sticky key). Modifier stays in activeModifiers until unlocked.
    func lockModifier(_ key: String) {
        lockedModifiers.insert(key)
        if !activeModifiers.contains(key) {
            activeModifiers.insert(key)
            // Update KeyboardState
            let hidID = modifierToHIDUsageID(key)
            keyboardState.updateModifierState(key: hidID, pressed: true)
            let modifierByte = keyboardState.modifierByte
            sendKeyboardData(modifier: modifierByte, keyCodes: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        }
    }

    /// Unlock a locked modifier and release it.
    func unlockModifier(_ key: String) {
        lockedModifiers.remove(key)
        activeModifiers.remove(key)
        // Update KeyboardState
        let hidID = modifierToHIDUsageID(key)
        keyboardState.updateModifierState(key: hidID, pressed: false)
        sendPressedKeysReport()
    }

    // MARK: - Long-press key repeat (KM Basic)

    /// Initial delay before auto-repeat starts (matches typical physical keyboard).
    private let repeatInitialDelay: TimeInterval = 0.4
    /// Interval between repeated key reports.
    private let repeatInterval: TimeInterval = 0.08

    private var repeatTimer: Timer?
    private enum RepeatTarget {
        case name(String)
        case hid(HIDUsageID)
    }
    private var repeatTarget: RepeatTarget?

    /// Start sending a key-down HID report and schedule auto-repeat.
    /// Call on the main thread. Sends the first key-down immediately, then
    /// after `repeatInitialDelay` fires repeated press-release cycles.
    func startKeyRepeat(_ key: String) {
        startRepeat(.name(key))
    }

    /// HID-keyed repeat used by on-screen keys so the layout's key passes through.
    func startKeyRepeat(hid: HIDUsageID) {
        startRepeat(.hid(hid))
    }

    private func startRepeat(_ target: RepeatTarget) {
        stopKeyRepeat()
        repeatTarget = target
        pressRepeatTarget(target)
        repeatTimer = Timer.scheduledTimer(withTimeInterval: repeatInitialDelay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.repeatTimer = Timer.scheduledTimer(withTimeInterval: self.repeatInterval, repeats: true) { [weak self] _ in
                guard let self = self, let target = self.repeatTarget else { return }
                // Bounce the key: up then down — generates a new key event on the host
                // without asyncAfter so there is no overlap between repeat ticks.
                self.releaseRepeatTarget(target)
                self.pressRepeatTarget(target)
            }
        }
    }

    private func pressRepeatTarget(_ target: RepeatTarget) {
        switch target {
        case .name(let key): handleKeyDown(key)
        case .hid(let hid):  handleKeyDown(hid: hid)
        }
    }

    private func releaseRepeatTarget(_ target: RepeatTarget) {
        switch target {
        case .name(let key): handleKeyUp(key)
        case .hid(let hid):  handleKeyUp(hid: hid)
        }
    }

    /// Stop auto-repeat and send key-up for the currently repeating key.
    /// Call on the main thread.
    func stopKeyRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        if let target = repeatTarget {
            releaseRepeatTarget(target)
            repeatTarget = nil
        }
    }

    // Check if a key is currently pressed
    func isKeyPressed(_ key: String) -> Bool {
        let keyAlias = mapKeyAlias(key)
        if activeModifiers.contains(keyAlias) || lockedModifiers.contains(keyAlias) {
            return true
        }
        if let hid = hidUsageID(forKey: keyAlias) {
            return pressedKeys.contains(hid)
        }
        return false
    }

    func isKeyPressed(hid: HIDUsageID) -> Bool {
        if pressedKeys.contains(hid) { return true }
        if let mapped = fnMappedHIDs[hid] {
            return pressedKeys.contains(mapped)
        }
        return false
    }
    
    // MARK: - Text Input with Special Token Support
    
    /// Synchronous variant — blocks the calling thread until all tokens are sent.
    /// Must NOT be called from the main thread (the internal work sleeps with usleep()).
    func handleTextInputWithTokensSync(_ text: String) {
        let sem = DispatchSemaphore(value: 0)
        handleTextInputWithTokens(text) { sem.signal() }
        sem.wait()
    }

    /// Parse and handle text input with special tokens (e.g., <CTRL>, <SHIFT>, <ALT>, <CMD>, <F1>-<F12>)
    /// Supports composite keys: <CTRL>A</CTRL> means press Ctrl, press A, release all
    func handleTextInputWithTokens(_ text: String, completion: (() -> Void)? = nil) {
        // ── Pre-process <Macro>label</Macro> blocks ────────────────
        // Replace each block with a deterministic uppercase placeholder so the
        // main tokenizer (which only accepts uppercase tags) can handle them.
        var MacroMap: [String: String] = [:] // placeholder → label
        var processedText = text
        let mlPattern = try? NSRegularExpression(pattern: "<Macro>([\\s\\S]*?)</Macro>", options: .caseInsensitive)
        var mlIndex = 0
        if let mlPattern = mlPattern {
            let nsRaw = text as NSString
            let mlMatches = mlPattern.matches(in: text, range: NSRange(location: 0, length: nsRaw.length))
            for match in mlMatches.reversed() {
                let label = nsRaw.substring(with: match.range(at: 1))
                let placeholder = "<MLABEL\(mlIndex)>"
                MacroMap[placeholder] = label
                mlIndex += 1
                let before = (processedText as NSString).substring(to: match.range.location)
                let after  = (processedText as NSString).substring(from: match.range.location + match.range.length)
                processedText = before + placeholder + after
            }
        }

        let tokens = Keymod.tokenizeScript(processedText)

        // Run on a background thread so that non-ASCII characters (sent via
        // UnicodeManager, which blocks with usleep()) and ASCII characters are
        // processed in strict sequence — preventing reordering like "你K好EV" → "KEV你好".
        DispatchQueue.global(qos: .userInitiated).async {
            var activeModifiers: [String] = []

            for token in tokens {
                // Handle <Macro>...</Macro> placeholders — blocks until sub-macro finishes
                if let label = MacroMap[token] {
                    self.MacroHandler?(label)
                }
                // Handle closing tags - clear tracked state only.
                // Physical key-up (0x00) was already sent by sendKeyPressSynchronous.
                else if token.hasPrefix("</") && token.hasSuffix(">") {
                    DispatchQueue.main.sync { self.clearKeyStateSilently() }
                    activeModifiers.removeAll()
                }
                // Handle opening modifier tags
                else if token == "<CTRL>" || token == "<SHIFT>" || token == "<ALT>" || token == "<CMD>" || token == "<WIN>" {
                    let modifier: String
                    switch token {
                    case "<CTRL>":  modifier = "Ctrl"
                    case "<SHIFT>": modifier = "Shift"
                    case "<ALT>":   modifier = "Alt"
                    case "<CMD>":   modifier = "Cmd"
                    case "<WIN>":   modifier = "Win"
                    default:        modifier = ""
                    }
                    if !modifier.isEmpty {
                        // Silently track — no standalone BLE modifier press.
                        DispatchQueue.main.sync { self.addModifierSilently(modifier) }
                        activeModifiers.append(modifier)
                    }
                }
                // Handle delay tokens
                else if token == "<DELAY1S>" || token == "<DELAY2S>" || token == "<DELAY3S>" || token == "<DELAY4S>" || token == "<DELAY5S>" || token == "<DELAY10S>" {
                    switch token {
                    case "<DELAY1S>":  usleep(1_000_000)
                    case "<DELAY2S>":  usleep(2_000_000)
                    case "<DELAY3S>":  usleep(3_000_000)
                    case "<DELAY4S>":  usleep(4_000_000)
                    case "<DELAY5S>":  usleep(5_000_000)
                    default:           usleep(10_000_000)
                    }
                }
                // Handle special tokens (arrow keys, Enter, Esc, etc.)
                // Use synchronous send so the release is guaranteed before the next token.
                else if let hidCode = self.specialTokenHidCode(token) {
                    if activeModifiers.isEmpty {
                        self.sendKeyPressAndRelease(key: Keymod.label(for: Int32(hidCode)))
                    } else {
                        let keyName = Keymod.label(for: Int32(hidCode))
                        self.sendKeyComboSynchronous(modifiers: activeModifiers, key: keyName)
                    }
                }
                // Regular text
                else if token.count == 1 {
                    if let char = token.first, char.unicodeScalars.first.map({ $0.value }) ?? 0 > 0x7E {
                        UnicodeManager.shared.sendChar(char, keyboardManager: self)
                    } else if activeModifiers.isEmpty {
                        // ponytail: thread-safe, runs on background thread directly.
                        // Using DispatchQueue.main.sync here would block the main thread
                        // for ~100ms per character (due to usleep in sendKeyPressAndRelease).
                        if let char = token.first {
                            self.sendASCIICharInline(char)
                        }
                    } else {
                        // sendKeyPressSynchronous already reads activeModifiers for both
                        // press and restore-release, so no need to pass them explicitly.
                        // Pass the token as-is (do NOT uppercase) so that sendKeyPressSynchronous
                        // can detect the original case and add Shift for uppercase letters.
                        self.sendKeyPressSynchronous(token)
                    }
                } else {
                    // Multiple characters - send each
                    for char in token {
                        let charStr = String(char)
                        if char.unicodeScalars.first.map({ $0.value }) ?? 0 > 0x7E {
                            UnicodeManager.shared.sendChar(char, keyboardManager: self)
                        } else if activeModifiers.isEmpty {
                            // ponytail: thread-safe, runs on background thread directly.
                            self.sendASCIICharInline(char)
                        } else {
                            // Pass charStr as-is so sendKeyPressSynchronous can detect case.
                            self.sendKeyPressSynchronous(charStr)
                        }
                        usleep(self.keyDelayUs)
                    }
                }
                // Inter-token gap. Skip for delay tokens (already slept) and
                // multi-char tokens (per-char gap applied above).
                let isDelayToken = token == "<DELAY1S>" || token == "<DELAY2S>" || token == "<DELAY3S>" || token == "<DELAY4S>" || token == "<DELAY5S>" || token == "<DELAY10S>"
                let isSpecial = token.hasPrefix("<") && token.hasSuffix(">") && !token.hasPrefix("</")
                if !isDelayToken && (token.count <= 1 || isSpecial) {
                    usleep(self.keyDelayUs)
                }
            }

            // Safety-net release: only send if something is still held.
            // Normal sequences clear state via closing tags (</CMD> etc.);
            // this only fires for malformed input with unclosed modifier tags.
            DispatchQueue.main.sync {
                if !self.activeModifiers.isEmpty || !self.pressedKeys.isEmpty {
                    self.releaseAllKeys()
                }
            }
            completion?()
        }
    }
    
    /// Check if a token is a special token (e.g., <CTRL>, <SHIFT>, etc.)
    /// and get its HID code via Core. Returns nil if not a special token or unmappable.
    private func specialTokenHidCode(_ token: String) -> UInt8? {
        // Only handle angle-bracket tokens like <ENTER>, <F1>, <UP> etc.
        // Plain single characters like "H" or "a" must NOT match here — they
        // need to go through sendASCIICharInline so that case is preserved.
        guard token.hasPrefix("<") && token.hasSuffix(">") else { return nil }
        let result = Keymod.parseToken(token)
        guard result.hidCode >= 0 else { return nil }
        return UInt8(result.hidCode)
    }
    
    // MARK: - Mode Management
    
    // Switch to game mode (for gamepad view)
    func switchToGameMode() {
        isGameMode = true
        logger.log("Switched to Game Mode", category: "Keyboard")
    }
    
    // Switch to normal keyboard mode
    func switchToNormalMode() {
        isGameMode = false
        logger.log("Switched to Normal Mode", category: "Keyboard")
    }
    
    // Get the appropriate data packet header based on current mode
    private func getDataPacketHeader() -> [UInt8] {
        if isGameMode {
            return [0x57, 0xAB, 0x00, 0x12, 0x08] // Game mode header
        } else {
            return [0x57, 0xAB, 0x00, 0x02, 0x08] // Normal mode header
        }
    }
    
    // Get current mode description
    func getCurrentModeDescription() -> String {
        return isGameMode ? "Game Mode" : "Normal Mode"
    }
    
    // Get current data packet header for debugging
    func getCurrentDataPacketHeader() -> [UInt8] {
        return getDataPacketHeader()
    }
}
