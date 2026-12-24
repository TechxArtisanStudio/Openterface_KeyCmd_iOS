//
//  KeyboardHIDSendTests.swift
//  KeyCmdTests
//
//  Verifies that on-screen keys and text input send the layout's HID usage
//  IDs directly, so QWERTZ/AZERTY/JIS positions are not remapped through a
//  US-centric name table.
//

import XCTest
@testable import KeyCmd

final class KeyboardHIDSendTests: XCTestCase {

    var keyboardManager: KeyboardManager!
    var capturedReports: [(modifier: UInt8, keyCodes: [UInt8])] = []
    private var originalLocale: KeyboardLocale!

    override func setUp() {
        super.setUp()

        let projectRoot = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        KeyboardLayoutLoader.layoutsDirectoryOverride = "\(projectRoot)/Resources/KeyboardLayouts"
        KeyboardLayoutManager.shared.clearCache()
        originalLocale = KeyboardLayoutManager.shared.currentKeyboardLocale

        keyboardManager = KeyboardManager(bleManager: BLEManager())
        keyboardManager.hidReportCapture = { [weak self] modifier, keyCodes in
            self?.capturedReports.append((modifier: modifier, keyCodes: keyCodes))
        }
        keyboardManager.activeModifiers.removeAll()
        keyboardManager.pressedKeys.removeAll()
        keyboardManager.keyboardState.reset()
    }

    override func tearDown() {
        keyboardManager.releaseAllKeys()
        keyboardManager.hidReportCapture = nil
        keyboardManager = nil
        capturedReports.removeAll()
        KeyboardLayoutManager.shared.currentKeyboardLocale = originalLocale
        KeyboardLayoutLoader.layoutsDirectoryOverride = nil
        KeyboardLayoutManager.shared.clearCache()
        super.tearDown()
    }

    private var lastReport: (modifier: UInt8, keyCodes: [UInt8])? {
        capturedReports.last
    }

    private var lastPressReport: (modifier: UInt8, keyCodes: [UInt8])? {
        capturedReports.last { $0.keyCodes.contains { $0 != 0 } }
    }

    // MARK: - On-screen physical keys

    func testGermanLayoutSendsQWERTZPositions() {
        KeyboardLayoutManager.shared.currentKeyboardLocale = .de

        keyboardManager.handleKeyDown("z")
        XCTAssertEqual(lastReport?.keyCodes[0], 0x1C, "DE 'z' must use the physical Y position (0x1C)")
        keyboardManager.handleKeyUp("z")

        keyboardManager.handleKeyDown("y")
        XCTAssertEqual(lastReport?.keyCodes[0], 0x1D, "DE 'y' must use the physical Z position (0x1D)")
        keyboardManager.handleKeyUp("y")
    }

    func testFrenchLayoutSendsAZERTYPositions() {
        KeyboardLayoutManager.shared.currentKeyboardLocale = .fr

        keyboardManager.handleKeyDown("a")
        XCTAssertEqual(lastReport?.keyCodes[0], 0x14, "FR 'a' must use the physical Q position (0x14)")
        keyboardManager.handleKeyUp("a")

        keyboardManager.handleKeyDown("q")
        XCTAssertEqual(lastReport?.keyCodes[0], 0x04, "FR 'q' must use the physical A position (0x04)")
        keyboardManager.handleKeyUp("q")
    }

    func testRightAltSendsAltGrBit() {
        keyboardManager.handleKeyDown("RightAlt")
        XCTAssertEqual(lastReport?.modifier, 0x40, "Right Alt must set the AltGr bit")
        XCTAssertTrue(keyboardManager.isAltGrActive)

        keyboardManager.handleKeyUp("RightAlt")
        XCTAssertEqual(lastReport?.modifier, 0x00)
        XCTAssertFalse(keyboardManager.isAltGrActive)
    }

    // MARK: - Translation table layers

    func testGermanStrokesResolveShiftAndAltGr() throws {
        let layout = try KeyboardLayoutLoader.load(locale: .de, targetOS: .windows)
        let table = KeyboardTranslationTable(layout: layout)

        XCTAssertEqual(table.stroke(forCharacter: "z")?.hidUsageID.rawValue, 0x1C)
        XCTAssertEqual(table.stroke(forCharacter: "z")?.modifiers, 0)

        XCTAssertEqual(table.stroke(forCharacter: "A")?.hidUsageID.rawValue, 0x04)
        XCTAssertEqual(table.stroke(forCharacter: "A")?.modifiers, KMod.shift.rawValue)

        XCTAssertEqual(table.stroke(forCharacter: "@")?.hidUsageID.rawValue, 0x14)
        XCTAssertEqual(table.stroke(forCharacter: "@")?.modifiers, KMod.rAlt.rawValue)

        XCTAssertEqual(table.stroke(forCharacter: "€")?.hidUsageID.rawValue, 0x08)
        XCTAssertEqual(table.stroke(forCharacter: "€")?.modifiers, KMod.rAlt.rawValue)
    }

    func testFrenchStrokesResolveNumberRowLayers() throws {
        let layout = try KeyboardLayoutLoader.load(locale: .fr, targetOS: .windows)
        let table = KeyboardTranslationTable(layout: layout)

        XCTAssertEqual(table.stroke(forCharacter: "a")?.hidUsageID.rawValue, 0x14)
        XCTAssertEqual(table.stroke(forCharacter: "a")?.modifiers, 0)

        XCTAssertEqual(table.stroke(forCharacter: "&")?.hidUsageID.rawValue, 0x1E)
        XCTAssertEqual(table.stroke(forCharacter: "&")?.modifiers, 0)

        XCTAssertEqual(table.stroke(forCharacter: "1")?.hidUsageID.rawValue, 0x1E)
        XCTAssertEqual(table.stroke(forCharacter: "1")?.modifiers, KMod.shift.rawValue)

        XCTAssertEqual(table.stroke(forCharacter: "@")?.hidUsageID.rawValue, 0x27)
        XCTAssertEqual(table.stroke(forCharacter: "@")?.modifiers, KMod.rAlt.rawValue)
    }

    func testDeadKeyStrokeIsMarked() throws {
        let layout = try KeyboardLayoutLoader.load(locale: .de, targetOS: .windows)
        let table = KeyboardTranslationTable(layout: layout)

        let stroke = table.stroke(forCharacter: "^")
        XCTAssertEqual(stroke?.isDeadKey, true)
        XCTAssertEqual(stroke?.hidUsageID.rawValue, 0x35)
    }

    // MARK: - Text input path

    func testInlineTextUsesLayoutStrokes() {
        // The expected strokes are the German Windows ones. Without pinning the
        // target, this test inherits whatever OS the simulator used last and a
        // macOS target moves "@" onto Option+L.
        let originalTargetOS = AISettings.shared.targetOS
        AISettings.shared.targetOS = .windows
        defer {
            AISettings.shared.targetOS = originalTargetOS
            KeyboardLayoutManager.shared.clearCache()
        }

        KeyboardLayoutManager.shared.currentKeyboardLocale = .de

        keyboardManager.sendASCIICharInline("z")
        XCTAssertEqual(lastPressReport?.keyCodes[0], 0x1C)
        XCTAssertEqual(lastPressReport?.modifier, 0)

        capturedReports.removeAll()
        keyboardManager.sendASCIICharInline("@")
        XCTAssertEqual(lastPressReport?.keyCodes[0], 0x14)
        XCTAssertEqual(lastPressReport?.modifier, KMod.rAlt.rawValue)
    }

    // MARK: - Synchronous single-character macro path

    /// sendKeyPressSynchronous hops to the main queue, so call it from a
    /// background thread while the test pumps the main run loop.
    private func sendSynchronously(_ key: String) {
        let done = expectation(description: "sendKeyPressSynchronous(\(key))")
        DispatchQueue.global(qos: .userInitiated).async {
            self.keyboardManager.sendKeyPressSynchronous(key)
            done.fulfill()
        }
        wait(for: [done], timeout: 2.0)
    }

    func testMacroExclamationSendsShiftAndOne() {
        let originalTargetOS = AISettings.shared.targetOS
        AISettings.shared.targetOS = .windows
        defer {
            AISettings.shared.targetOS = originalTargetOS
            KeyboardLayoutManager.shared.clearCache()
        }
        KeyboardLayoutManager.shared.currentKeyboardLocale = .us

        sendSynchronously("!")

        let press = lastPressReport
        XCTAssertEqual(press?.modifier, KMod.shift.rawValue, "'!' must set the Shift modifier")
        XCTAssertEqual(press?.keyCodes[0], 0x1E, "'!' must use the physical 1 key")
        XCTAssertEqual(lastReport?.modifier, 0)
        XCTAssertEqual(lastReport?.keyCodes, [0, 0, 0, 0, 0, 0])
    }

    func testMacroShiftedSymbolsKeepTheirShiftLayer() {
        let originalTargetOS = AISettings.shared.targetOS
        AISettings.shared.targetOS = .windows
        defer {
            AISettings.shared.targetOS = originalTargetOS
            KeyboardLayoutManager.shared.clearCache()
        }
        KeyboardLayoutManager.shared.currentKeyboardLocale = .us

        // Expected unshifted key on the US ANSI layout. Derived from the
        // layout table itself rather than Keymod.hidCode: the core ASCII map
        // disagrees with the US layout for '&' (0x23, should be Shift+7 =
        // 0x24) and '|' (0x64, should be Shift+\ = 0x31).
        let expectedKeys: [(Character, UInt8)] = [
            ("!", 0x1E), ("@", 0x1F), ("#", 0x20), ("$", 0x21),
            ("%", 0x22), ("^", 0x23), ("&", 0x24), ("*", 0x25),
            ("(", 0x26), (")", 0x27), ("_", 0x2D), ("+", 0x2E),
            ("{", 0x2F), ("}", 0x30), ("|", 0x31), (":", 0x33),
            ("\"", 0x34), ("<", 0x36), (">", 0x37), ("?", 0x38),
            ("~", 0x35),
        ]
        for (symbol, expectedKey) in expectedKeys {
            capturedReports.removeAll()
            sendSynchronously(String(symbol))

            let press = lastPressReport
            XCTAssertEqual(
                press?.modifier,
                KMod.shift.rawValue,
                "'\(symbol)' must set only the Shift modifier"
            )
            XCTAssertEqual(
                press?.keyCodes[0],
                expectedKey,
                "'\(symbol)' must use its unshifted physical key"
            )
        }
    }

    func testMacroLayoutSpecificSymbolUsesAltGrLayer() {
        // German Windows: "@" lives on AltGr+Q, not Shift+2.
        let originalTargetOS = AISettings.shared.targetOS
        AISettings.shared.targetOS = .windows
        defer {
            AISettings.shared.targetOS = originalTargetOS
            KeyboardLayoutManager.shared.clearCache()
        }
        KeyboardLayoutManager.shared.currentKeyboardLocale = .de

        sendSynchronously("@")

        XCTAssertEqual(lastPressReport?.modifier, KMod.rAlt.rawValue)
        XCTAssertEqual(lastPressReport?.keyCodes[0], 0x14)
    }

    func testMacroCaretIsSentAsPlainKeyWithoutSpaceCommit() {
        // German Windows labels "^" as a dead key in the layout table, but a
        // macro symbol must be sent as the plain key only: appending Space
        // would send an extra Space / not what the macro text asked for.
        let originalTargetOS = AISettings.shared.targetOS
        AISettings.shared.targetOS = .windows
        defer {
            AISettings.shared.targetOS = originalTargetOS
            KeyboardLayoutManager.shared.clearCache()
        }
        KeyboardLayoutManager.shared.currentKeyboardLocale = .de

        sendSynchronously("^")

        let presses = capturedReports.filter { $0.keyCodes.contains { $0 != 0 } }
        XCTAssertEqual(presses.count, 1, "macro '^' must send one key press, no Space commit")
        XCTAssertEqual(presses.first?.keyCodes[0], 0x35)
        XCTAssertEqual(presses.first?.modifier, 0)
        XCTAssertFalse(
            capturedReports.contains { $0.keyCodes[0] == 0x2C },
            "no Space must follow the caret"
        )
    }

    func testMacroUppercaseLetterStillSendsShift() {
        let originalTargetOS = AISettings.shared.targetOS
        AISettings.shared.targetOS = .windows
        defer {
            AISettings.shared.targetOS = originalTargetOS
            KeyboardLayoutManager.shared.clearCache()
        }
        KeyboardLayoutManager.shared.currentKeyboardLocale = .us

        sendSynchronously("A")

        XCTAssertEqual(lastPressReport?.modifier, KMod.shift.rawValue)
        XCTAssertEqual(lastPressReport?.keyCodes[0], 0x04)
    }

    // MARK: - Layout data

    func testLayoutsLoadFromAppBundleWithoutTestOverride() throws {
        // The JSON files must ship inside the app; otherwise every locale
        // silently falls back to the built-in US layout on device.
        let savedOverride = KeyboardLayoutLoader.layoutsDirectoryOverride
        KeyboardLayoutLoader.layoutsDirectoryOverride = nil
        defer { KeyboardLayoutLoader.layoutsDirectoryOverride = savedOverride }

        let layout = try KeyboardLayoutLoader.load(locale: .de, targetOS: .windows)
        XCTAssertEqual(layout.keyDefinition(for: "z")?.hidUsageID, .keyboardY)
    }

    func testAllLayoutFilesLoadWithoutDuplicatePositions() {
        for locale in KeyboardLocale.allCases {
            for os in [TargetOS.windows, .macOS, .linux] {
                XCTAssertNoThrow(
                    try KeyboardLayoutLoader.load(locale: locale, targetOS: os),
                    "\(locale.rawValue) \(os.rawValue) failed to load"
                )
            }
        }
    }

    func testMacOSRelabellingPreservesModifierHIDs() {
        let layout = KeyboardLayoutManager.createLayout(for: .macOS, locale: .us)

        XCTAssertEqual(layout.keyDefinition(for: "LeftCtrl")?.hidUsageID, .keyboardLeftCtrl)
        XCTAssertEqual(layout.keyDefinition(for: "LeftWin")?.hidUsageID, .keyboardLeftGUI)
        XCTAssertEqual(layout.keyDefinition(for: "LeftAlt")?.hidUsageID, .keyboardLeftAlt)
        XCTAssertEqual(layout.keyDefinition(for: "RightAlt")?.hidUsageID, .keyboardRightAlt)
    }

    func testMacOSBottomRowUsesAppleModifierOrder() {
        let layout = KeyboardLayoutManager.createLayout(for: .macOS, locale: .us)
        let bottomRow = try! XCTUnwrap(layout.rows.last)

        XCTAssertEqual(
            Array(bottomRow.prefix(7).map(\.keyName)),
            ["Fn", "LeftCtrl", "LeftAlt", "LeftWin", "Space", "RightWin", "RightAlt"]
        )
        XCTAssertEqual(layout.keyDefinition(for: "Fn")?.label, "fn")
        XCTAssertEqual(layout.keyDefinition(for: "LeftCtrl")?.label, "⌃")
        XCTAssertEqual(layout.keyDefinition(for: "LeftAlt")?.label, "⌥")
        XCTAssertEqual(layout.keyDefinition(for: "LeftWin")?.label, "⌘")

        // Relabelling must not disturb the usage ID the key actually sends.
        XCTAssertEqual(layout.keyDefinition(for: "Fn")?.hidUsageID, .keyboardFn)
        XCTAssertEqual(layout.keyDefinition(for: "LeftWin")?.hidUsageID, .keyboardLeftGUI)
        // The bundled ANSI row keeps a right Control — full-size Apple keyboards have one.
        XCTAssertEqual(layout.keyDefinition(for: "RightCtrl")?.hidUsageID, .keyboardRightCtrl)
    }

    func testWindowsBottomRowIncludesLocalFnLayerKey() throws {
        let layout = KeyboardLayoutManager.createLayout(for: .windows, locale: .us)
        let bottomRow = try XCTUnwrap(layout.rows.last)

        let leftCtrlIndex = try XCTUnwrap(bottomRow.firstIndex { $0.keyName == "LeftCtrl" })
        let fnIndex = try XCTUnwrap(bottomRow.firstIndex { $0.keyName == "Fn" })
        XCTAssertEqual(fnIndex, leftCtrlIndex + 1,
                       "Fn sits between the left Control and Windows keys")

        let fnKey = bottomRow[fnIndex]
        XCTAssertEqual(fnKey.label, "fn")
        XCTAssertEqual(fnKey.hidUsageID, .keyboardFn)
        XCTAssertEqual(fnKey.keyType, .regular,
                       "Fn is a local layer toggle and must never be sent as a key")
    }
}
