#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    "usage: $0 --app /absolute/path/to/Klarfolio.app [--require-ui|--allow-headless]" \
    "" \
    "Launches the app and verifies the real macOS accessibility tree:" \
    "  - the initial reduced reading mode" \
    "  - opening the versioned three-page PDF fixture" \
    "  - navigating nested PDF outlines, reader bookmarks, and restored reading positions" \
    "  - showing and hiding sidebar, inspector, and status bar" \
    "  - dirty-state visibility and protection for New, Close, and Quit" \
    "  - safely filling and saving a private copy of the PDF form fixture" \
    "  - read-only form protection and PDFKit persistence readback" \
    "  - Command-Z and Shift-Command-Z for pages, annotations, form fields, and typing" \
    "  - keeping personal bookmarks when deleted pages are discarded" \
    "  - clicking the Dock icon without and with a document window" \
    "  - restoring unsaved changes after the running app was killed" \
    "  - resetting to reading mode after every successful open and app restart" \
    "" \
    "--require-ui fails when no graphical session or accessibility access exists." \
    "--allow-headless reports an explicit skipped UI check in that situation."
}

app_bundle=""
allow_headless=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      if [[ $# -lt 2 ]]; then
        usage >&2
        exit 2
      fi
      app_bundle="$2"
      shift 2
      ;;
    --require-ui)
      allow_headless=0
      shift
      ;;
    --allow-headless)
      allow_headless=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      printf 'error: unsupported argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$app_bundle" ]]; then
  printf 'error: --app is required\n' >&2
  usage >&2
  exit 2
fi

if [[ ! -d "$app_bundle" || ! -f "$app_bundle/Contents/Info.plist" ]]; then
  printf 'error: expected a macOS app bundle at %s\n' "$app_bundle" >&2
  exit 2
fi

root_directory="$(cd "$(dirname "$0")/.." && pwd)"
pdf_fixture="$root_directory/TestFixtures/fixture-text-3-pages.pdf"
form_fixture="$root_directory/TestFixtures/fixture-form.pdf"
outline_fixture="$root_directory/TestFixtures/fixture-outline-4-pages.pdf"
crop_fixture="$root_directory/TestFixtures/fixture-crop-4-pages.pdf"

for required_fixture in "$pdf_fixture" "$form_fixture" "$outline_fixture" "$crop_fixture"; do
  if [[ ! -f "$required_fixture" ]]; then
    printf 'error: missing versioned UI-smoke fixture at %s\n' "$required_fixture" >&2
    exit 1
  fi
done

read -r -d '' smoke_program <<'SWIFT' || true
import AppKit
import ApplicationServices
import Carbon
import Foundation
import PDFKit

struct SmokeFailure: Error, CustomStringConvertible {
    let description: String
}

extension Optional {
    func unwrap(_ description: String) throws -> Wrapped {
        guard let value = self else { throw SmokeFailure(description: "missing \(description)") }
        return value
    }
}

let appURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let fixtureURL = URL(fileURLWithPath: CommandLine.arguments[2])
let formFixtureURL = URL(fileURLWithPath: CommandLine.arguments[3])
let outlineFixtureURL = URL(fileURLWithPath: CommandLine.arguments[4])
let cropFixtureURL = URL(fileURLWithPath: CommandLine.arguments[5])
let unavailableExitCode: Int32 = 77

func unavailable(_ message: String) -> Never {
    FileHandle.standardError.write(Data("UI smoke unavailable: \(message)\n".utf8))
    exit(unavailableExitCode)
}

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }

    return value
}

func childElements(_ element: AXUIElement, attribute name: String = kAXChildrenAttribute) -> [AXUIElement] {
    guard let values = attribute(element, name) as? [Any] else {
        return []
    }

    return values.map { unsafeDowncast($0 as AnyObject, to: AXUIElement.self) }
}

// macOS 26 shows a toolbar popover whose accessibility parent is its toolbar
// button, but that button does not list it as a child (nor is it in
// kAXWindows), so a top-down walk never reaches it. Find such popovers by
// hit-testing each of the app's on-screen windows and walking up to AXPopover.
// The hit test is scoped to the app, so other apps' windows cannot interfere.
func popovers(of applicationElement: AXUIElement, processIdentifier: pid_t) -> [AXUIElement] {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    var found: [AXUIElement] = []

    for window in windows where (window[kCGWindowOwnerPID as String] as? pid_t) == processIdentifier {
        guard let boundsDictionary = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDictionary) else {
            continue
        }

        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            applicationElement, Float(bounds.midX), Float(bounds.midY), &hit
        ) == .success else {
            continue
        }

        for _ in 0..<16 {
            guard let current = hit else { break }
            if attribute(current, kAXRoleAttribute) as? String == "AXPopover" {
                if !found.contains(where: { CFEqual($0, current) }) {
                    found.append(current)
                }
                break
            }
            hit = attribute(current, kAXParentAttribute).map { unsafeDowncast($0, to: AXUIElement.self) }
        }
    }

    return found
}

func snapshot(for application: NSRunningApplication) -> [AXUIElement] {
    let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
    var queue = childElements(applicationElement, attribute: kAXWindowsAttribute)
    queue.append(contentsOf: popovers(of: applicationElement, processIdentifier: application.processIdentifier))
    var result: [AXUIElement] = []
    var currentIndex = 0

    while currentIndex < queue.count, result.count < 4_000 {
        let element = queue[currentIndex]
        currentIndex += 1
        result.append(element)
        queue.append(contentsOf: childElements(element))
    }

    return result
}

func identifier(of element: AXUIElement) -> String? {
    attribute(element, kAXIdentifierAttribute) as? String
}

func element(named expectedIdentifier: String, in application: NSRunningApplication) -> AXUIElement? {
    snapshot(for: application).first { identifier(of: $0) == expectedIdentifier }
}

func visibleText(of element: AXUIElement) -> String {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute]
        .compactMap { attribute(element, $0) as? String }
        .joined(separator: " ")
}

func button(titled expectedTitle: String, in application: NSRunningApplication) -> AXUIElement? {
    snapshot(for: application).first { item in
        attribute(item, kAXRoleAttribute) as? String == kAXButtonRole
            && visibleText(of: item)
                .split(separator: " ")
                .joined(separator: " ")
                .hasPrefix(expectedTitle)
    }
}

func pauseBriefly() {
    RunLoop.current.run(until: Date().addingTimeInterval(0.12))
}

func pause(for duration: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(duration))
}

func awaitCondition(
    _ description: String,
    timeout: TimeInterval = 18,
    condition: () -> Bool
) throws {
    let deadline = Date().addingTimeInterval(timeout)

    repeat {
        if condition() {
            return
        }
        pauseBriefly()
    } while Date() < deadline

    throw SmokeFailure(description: "timed out waiting for \(description)")
}

func check(_ condition: Bool, _ description: String) throws {
    if !condition {
        throw SmokeFailure(description: description)
    }
}

func awaitOpen(
    _ action: (@escaping (NSRunningApplication?, Error?) -> Void) -> Void
) throws -> NSRunningApplication {
    var result: Result<NSRunningApplication, Error>?

    action { application, error in
        if let error {
            result = .failure(error)
        } else if let application {
            result = .success(application)
        } else {
            result = .failure(SmokeFailure(description: "macOS did not return a launched application"))
        }
    }

    try awaitCondition("the macOS application-launch callback") {
        result != nil
    }

    return try result!.get()
}

func launch() throws -> NSRunningApplication {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.createsNewApplicationInstance = true

    return try awaitOpen { completion in
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration, completionHandler: completion)
    }
}

func openFixture(_ documentURL: URL? = nil) throws {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false

    _ = try awaitOpen { completion in
        NSWorkspace.shared.open(
            [documentURL ?? fixtureURL],
            withApplicationAt: appURL,
            configuration: configuration,
            completionHandler: completion
        )
    }
}

func expectReadingMode(in application: NSRunningApplication) throws {
    try awaitCondition("the reading-mode toolbar") {
        guard let toggle = element(named: "workspaceModeToggle", in: application) else {
            return false
        }

        return visibleText(of: toggle).contains("Bearbeiten")
            && element(named: "toolbarOpenDocument", in: application) != nil
    }

    let identifiers = Set(snapshot(for: application).compactMap(identifier))
    try check(!identifiers.contains("documentSidebar"), "reading mode unexpectedly exposes the sidebar")
    try check(!identifiers.contains("documentInspector"), "reading mode unexpectedly exposes the inspector")
    try check(!identifiers.contains("documentStatusBar"), "reading mode unexpectedly exposes the status bar")
    try check(!identifiers.contains("formFieldsSection"), "reading mode unexpectedly exposes PDF form controls")
    try check(!identifiers.contains("formText.KlarfolioName"), "reading mode exposes an editable PDF text field")
    try check(!identifiers.contains("formCheckbox.KlarfolioConsent"), "reading mode exposes an editable PDF checkbox")
    try check(!identifiers.contains("pageCrop.open"), "reading mode exposes crop entry")
    try check(!identifiers.contains("pageCrop.apply"), "reading mode exposes crop mutation")
    try check(!identifiers.contains("pageCrop.reset"), "reading mode exposes crop reset")
    print("PASS reading mode hides editing surfaces")
}

func expectEditingMode(in application: NSRunningApplication) throws {
    try awaitCondition("the complete editing-mode surface") {
        guard let toggle = element(named: "workspaceModeToggle", in: application) else {
            return false
        }

        let identifiers = Set(snapshot(for: application).compactMap(identifier))
        return visibleText(of: toggle).contains("Lesen")
            && identifiers.contains("documentSidebar")
            && identifiers.contains("documentInspector")
            && identifiers.contains("documentStatusBar")
    }

    print("PASS editing mode exposes sidebar, inspector, and status bar")

    if ProcessInfo.processInfo.environment["KLARFOLIO_UI_SMOKE_DEBUG"] == "1" {
        for item in snapshot(for: application) {
            print("AX \(identifier(of: item) ?? "-"): \(visibleText(of: item))")
        }
    }
}

func pressWorkspaceToggle(in application: NSRunningApplication) throws {
    guard let toggle = element(named: "workspaceModeToggle", in: application) else {
        throw SmokeFailure(description: "the workspace-mode toolbar button is missing")
    }

    let result = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
    try check(result == .success, "the workspace-mode button rejected the accessibility press")
}

func press(_ element: AXUIElement, description: String) throws {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    try check(result == .success, "\(description) rejected the accessibility press")
}

func pressButton(titled title: String, in application: NSRunningApplication) throws {
    guard let control = button(titled: title, in: application) else {
        throw SmokeFailure(description: "the button named \(title) is missing")
    }

    try press(control, description: "the \(title) button")
}

func pressElement(named identifier: String, in application: NSRunningApplication) throws {
    guard let control = element(named: identifier, in: application) else {
        throw SmokeFailure(description: "the accessibility element \(identifier) is missing")
    }

    try press(control, description: "the accessibility element \(identifier)")
}

func openReaderNavigationPanel(in application: NSRunningApplication) throws {
    if element(named: "readerNavigationPanel", in: application) == nil {
        try pressElement(named: "readerNavigationToggle", in: application)
    }

    try awaitCondition("the reader navigation panel") {
        element(named: "readerNavigationPanel", in: application) != nil
            && element(named: "readerCurrentPageLabel", in: application) != nil
            && element(named: "readerOutlineSection", in: application) != nil
            && element(named: "readerBookmarksSection", in: application) != nil
    }
}

func expectReaderPage(
    _ pageNumber: Int,
    of pageCount: Int,
    in application: NSRunningApplication
) throws {
    let expectedLabel = "Seite \(pageNumber) von \(pageCount)"
    do {
        try awaitCondition("the reader current-page label \(expectedLabel)") {
            guard let label = element(named: "readerCurrentPageLabel", in: application) else {
                return false
            }

            return visibleText(of: label).contains(expectedLabel)
        }
    } catch {
        if ProcessInfo.processInfo.environment["KLARFOLIO_UI_SMOKE_DEBUG"] == "1" {
            let currentLabel = element(named: "readerCurrentPageLabel", in: application)
                .map(visibleText(of:)) ?? "<missing>"
            print("DEBUG reader current-page label: \(currentLabel)")
        }
        throw error
    }
}

func pressCommandShortcut(
    keyCode: CGKeyCode,
    modifiers: CGEventFlags = .maskCommand,
    description: String,
    in application: NSRunningApplication
) throws {
    try check(
        application.activate(options: [.activateAllWindows]),
        "the \(description) target application could not be activated"
    )
    try awaitCondition("the \(description) target application to become active", timeout: 12) {
        if application.isActive {
            return true
        }

        let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
        _ = AXUIElementSetAttributeValue(
            applicationElement,
            kAXFrontmostAttribute as CFString,
            kCFBooleanTrue
        )

        if let window = childElements(applicationElement, attribute: kAXWindowsAttribute).first {
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }

        _ = application.activate(options: [.activateAllWindows])
        return application.isActive
    }

    guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
          let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
        throw SmokeFailure(description: "the \(description) keyboard shortcut could not be constructed")
    }

    keyDown.flags = modifiers
    keyUp.flags = modifiers
    keyDown.postToPid(application.processIdentifier)
    keyUp.postToPid(application.processIdentifier)
}

func expectUnsavedChangesAlert(in application: NSRunningApplication) throws {
    try awaitCondition("the Save / Discard / Cancel confirmation alert") {
        element(named: "documentSafety.save", in: application) != nil
            && element(named: "documentSafety.discard", in: application) != nil
            && element(named: "documentSafety.cancel", in: application) != nil
    }
}

func pressSafetyAction(_ identifier: String, in application: NSRunningApplication) throws {
    guard let action = element(named: identifier, in: application) else {
        throw SmokeFailure(description: "the document-safety action \(identifier) is missing")
    }

    try press(action, description: "the document-safety action \(identifier)")
}

func cancelAndExpectOriginalDocument(
    at expectedDocumentURL: URL? = nil,
    in application: NSRunningApplication
) throws {
    let expectedFilename = (expectedDocumentURL ?? fixtureURL).lastPathComponent
    try pressSafetyAction("documentSafety.cancel", in: application)
    try awaitCondition("Cancel to preserve the dirty original PDF") {
        !application.isTerminated
            && element(named: "documentSafety.discard", in: application) == nil
            && snapshot(for: application).contains {
                visibleText(of: $0).contains(expectedFilename)
            }
            && snapshot(for: application).contains {
                visibleText(of: $0) == "Ungespeichert"
            }
    }
}

func formTextField(in application: NSRunningApplication) throws -> AXUIElement {
    guard let field = element(named: "formText.KlarfolioName", in: application) else {
        throw SmokeFailure(description: "the PDF form text field is missing from the editing inspector")
    }

    return field
}

func formCheckbox(in application: NSRunningApplication) throws -> AXUIElement {
    guard let checkbox = element(named: "formCheckbox.KlarfolioConsent", in: application) else {
        throw SmokeFailure(description: "the PDF form checkbox is missing from the editing inspector")
    }

    return checkbox
}

func formTextValue(in application: NSRunningApplication) throws -> String {
    guard let value = attribute(try formTextField(in: application), kAXValueAttribute) as? String else {
        throw SmokeFailure(description: "the PDF form text field has no readable accessibility value")
    }

    return value
}

func formCheckboxValue(in application: NSRunningApplication) throws -> Bool {
    guard let value = attribute(try formCheckbox(in: application), kAXValueAttribute) as? NSNumber else {
        throw SmokeFailure(description: "the PDF form checkbox has no readable accessibility value")
    }

    return value.boolValue
}

func setFormText(_ value: String, in application: NSRunningApplication) throws {
    let field = try formTextField(in: application)
    let focusResult = AXUIElementSetAttributeValue(
        field,
        kAXFocusedAttribute as CFString,
        kCFBooleanTrue
    )
    try check(focusResult == .success, "the PDF form text field rejected accessibility focus")

    let result = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFTypeRef)
    try check(result == .success, "the PDF form text field rejected the new accessibility value")
    try awaitCondition("the PDF form text field to contain the new value") {
        (try? formTextValue(in: application)) == value
    }
}

func expectPersistedForm(
    at documentURL: URL,
    text expectedText: String,
    checkbox expectedCheckbox: Bool
) throws {
    guard let document = PDFDocument(url: documentURL),
          let page = document.page(at: 0),
          let textField = page.annotations.first(where: { $0.fieldName == "KlarfolioName" }),
          let checkbox = page.annotations.first(where: { $0.fieldName == "KlarfolioConsent" }) else {
        throw SmokeFailure(description: "the saved PDF cannot be reopened with both original form fields")
    }

    try check(
        textField.widgetStringValue == expectedText,
        "the saved PDF text field did not retain the user-entered value"
    )
    try check(
        checkbox.buttonWidgetState == (expectedCheckbox ? .onState : .offState),
        "the saved PDF checkbox did not retain the selected state"
    )
    try check(
        page.annotations.contains(where: {
            $0.type == "Text" && $0.contents == "Klarfolio fixture annotation"
        }),
        "saving the PDF form removed an existing document annotation"
    )
}

func terminate(_ application: NSRunningApplication) throws {
    try check(application.terminate(), "the app rejected the clean termination request")
    try awaitCondition("the application to terminate cleanly") {
        application.isTerminated
    }
}

func windowCount(of application: NSRunningApplication) -> Int {
    childElements(
        AXUIElementCreateApplication(application.processIdentifier),
        attribute: kAXWindowsAttribute
    ).count
}

/// The app keeps running without a window, so the discarded changes must be
/// gone from the shared document, not only from the closed window.
func discardByClosingAndExpectSavedState(
    openingWindowWith unreadablePDFURL: URL,
    in application: NSRunningApplication
) throws {
    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    try pressButton(titled: "Textfeld", in: application)
    try awaitCondition("the annotation to mark the PDF as unsaved before closing") {
        snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" }
    }

    let windowsBeforeClosing = windowCount(of: application)
    try pressCommandShortcut(keyCode: 13, description: "Command-W before Discard", in: application)
    try expectUnsavedChangesAlert(in: application)
    try pressSafetyAction("documentSafety.discard", in: application)
    try awaitCondition("Discard to close the document window") {
        windowCount(of: application) < windowsBeforeClosing
    }

    // macOS may have restored further windows on the same document. They are
    // clean now and must close without another question.
    while windowCount(of: application) > 0 {
        let remainingWindows = windowCount(of: application)
        try pressCommandShortcut(keyCode: 13, description: "Command-W after Discard", in: application)
        try awaitCondition("a clean window to close without a question") {
            windowCount(of: application) < remainingWindows
        }
    }
    try check(!application.isTerminated, "closing the last window unexpectedly quit the app")

    // An unreadable PDF opens a new window but replaces nothing, so the window
    // shows exactly what the app kept after Discard.
    try openFixture(unreadablePDFURL)
    try awaitCondition("a new document window with the saved PDF") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(fixtureURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try check(
        element(named: "documentEditedIndicator", in: application) == nil,
        "a new window still shows the discarded changes as unsaved"
    )
}

/// Finds an entry by how its title begins, in whatever language macOS names
/// the Edit menu itself.
func menuItem(startingWith title: String, in application: NSRunningApplication) -> AXUIElement? {
    let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
    guard let value = attribute(applicationElement, kAXMenuBarAttribute) else { return nil }
    let menuBar = unsafeDowncast(value, to: AXUIElement.self)
    return childElements(menuBar).flatMap { childElements($0) }.flatMap { childElements($0) }.first {
        (attribute($0, kAXTitleAttribute) as? String)?.hasPrefix(title) == true
    }
}

func expectUndoMenu(undo: String?, redo: String?, in application: NSRunningApplication) throws {
    for (title, name) in [("Rückgängig", undo), ("Wiederholen", redo)] {
        let expected = name.map { "\(title): \($0)" } ?? title
        var seen = "no entry"
        do {
            try awaitCondition("the menu entry \(expected)") {
                guard let item = menuItem(startingWith: title, in: application) else { return false }
                let isEnabled = attribute(item, kAXEnabledAttribute) as? Bool == true
                seen = "\(attribute(item, kAXTitleAttribute) as? String ?? ""), enabled: \(isEnabled)"
                return attribute(item, kAXTitleAttribute) as? String == expected && isEnabled == (name != nil)
            }
        } catch {
            throw SmokeFailure(description: "expected the menu entry \(expected), found \(seen)")
        }
    }
}

func expectSaveState(_ state: String, in application: NSRunningApplication) throws {
    try awaitCondition("the document state \(state)") {
        snapshot(for: application).contains { visibleText(of: $0) == state }
    }
}

/// Z and Y change places between German and US keyboards.
func keyCode(typing character: String) throws -> CGKeyCode {
    let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()
    let property = try TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData).unwrap("the keyboard layout")
    let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    return try data.withUnsafeBytes { buffer in
        let layout = try buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress.unwrap("the keyboard layout data")
        for code in UInt16(0)..<128 {
            var deadKeys: UInt32 = 0, length = 0
            var typed = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, typed.count, &length, &typed)
            if status == noErr, String(utf16CodeUnits: typed, count: length) == character { return code }
        }
        throw SmokeFailure(description: "the keyboard layout has no key for \(character)")
    }
}

func pressUndo(in application: NSRunningApplication) throws {
    try pressCommandShortcut(keyCode: keyCode(typing: "z"), description: "Command-Z", in: application)
}

func pressRedo(in application: NSRunningApplication) throws {
    try pressCommandShortcut(keyCode: keyCode(typing: "z"), modifiers: [.maskCommand, .maskShift], description: "Shift-Command-Z", in: application)
}

func typeText(_ text: String, in application: NSRunningApplication) throws {
    for character in text {
        let units = Array(String(character).utf16)
        for keyDown in [true, false] {
            let event = try CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: keyDown).unwrap("a key event")
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.postToPid(application.processIdentifier)
        }
        pause(for: 0.05)
    }
}

func verifyUndoAndRedo(pagesAt pagesURL: URL, formAt formURL: URL, in application: NSRunningApplication) throws {
    func openForEditing(_ url: URL) throws {
        try openFixture(url)
        try awaitCondition("\(url.lastPathComponent) to open") {
            snapshot(for: application).contains { visibleText(of: $0).contains(url.lastPathComponent) }
        }
        try expectReadingMode(in: application)
        try expectUndoMenu(undo: nil, redo: nil, in: application)
        try pressWorkspaceToggle(in: application)
        try expectEditingMode(in: application)
        try expectUndoMenu(undo: nil, redo: nil, in: application)
    }
    func pageCount() -> Int? { PDFDocument(url: pagesURL)?.pageCount }

    try openForEditing(pagesURL)
    try pressButton(titled: "Rechts drehen", in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: nil, in: application)
    try pressButton(titled: "Aktuelle Seite löschen", in: application)
    try expectUndoMenu(undo: "Seite löschen", redo: nil, in: application)
    try pressButton(titled: "Notiz", in: application)
    try expectUndoMenu(undo: "Notiz einfügen", redo: nil, in: application)
    try expectSaveState("Ungespeichert", in: application)

    try pressUndo(in: application)
    try expectUndoMenu(undo: "Seite löschen", redo: "Notiz einfügen", in: application)
    try pressUndo(in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: "Seite löschen", in: application)
    try expectSaveState("Ungespeichert", in: application)
    try pressUndo(in: application)
    try expectUndoMenu(undo: nil, redo: "Seite drehen", in: application)
    try expectSaveState("Gespeichert", in: application)
    try check(element(named: "documentEditedIndicator", in: application) == nil,
              "undoing everything still marks the document as edited")

    try pressRedo(in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: "Seite löschen", in: application)
    try pressRedo(in: application)
    try expectUndoMenu(undo: "Seite löschen", redo: "Notiz einfügen", in: application)
    try pressElement(named: "toolbarSaveDocument", in: application)
    try expectSaveState("Gespeichert", in: application)
    try check(pageCount() == 2, "the redone page deletion was not saved")
    try pressUndo(in: application)
    try expectSaveState("Ungespeichert", in: application)
    try pressElement(named: "toolbarSaveDocument", in: application)
    try expectSaveState("Gespeichert", in: application)
    try check(pageCount() == 3, "the page brought back by Command-Z was not saved")
    try check(PDFDocument(url: pagesURL)?.page(at: 0)?.rotation == 90, "undo went back one step too far")
    print("PASS Command-Z and Shift-Command-Z take back and repeat page and annotation changes")

    // The reading mode protects the document against undo as well.
    try pressWorkspaceToggle(in: application)
    try expectUndoMenu(undo: nil, redo: nil, in: application)
    try pressUndo(in: application)
    pause(for: 0.4)
    try check(element(named: "documentEditedIndicator", in: application) == nil, "Command-Z changed a PDF in reading mode")
    try pressWorkspaceToggle(in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: "Seite löschen", in: application)
    print("PASS reading mode disables Command-Z and keeps the steps")

    try openForEditing(formURL)
    let start = try formTextValue(in: application)
    try pressElement(named: "formCheckbox.KlarfolioConsent", in: application)
    try expectUndoMenu(undo: "Checkbox ändern", redo: nil, in: application)
    let checkbox = try formCheckboxValue(in: application)
    try pressUndo(in: application)
    try awaitCondition("Command-Z to switch the checkbox back") {
        (try? formCheckboxValue(in: application)) == !checkbox
    }
    try expectSaveState("Gespeichert", in: application)

    // Real typing: Command-Z takes back the text while the field has focus.
    let field = try formTextField(in: application)
    try check(AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
              "the form field rejected focus")
    pause(for: 0.3)
    try typeText("Tippen", in: application)
    try awaitCondition("the typed text") { (try? formTextValue(in: application))?.contains("Tippen") == true }
    let typed = try formTextValue(in: application)
    try expectUndoMenu(undo: "Texteingabe", redo: nil, in: application)
    try pressUndo(in: application)
    try awaitCondition("Command-Z to take back typing") { (try? formTextValue(in: application)) == start }
    try expectSaveState("Gespeichert", in: application)
    try pressRedo(in: application)
    try awaitCondition("Shift-Command-Z to repeat typing") { (try? formTextValue(in: application)) == typed }
    try expectSaveState("Ungespeichert", in: application)

    // After another change that change comes first, then the whole field.
    try pressButton(titled: "Rechts drehen", in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: nil, in: application)
    try pressUndo(in: application)
    try expectUndoMenu(undo: "Formularfeld ausfüllen", redo: "Seite drehen", in: application)
    try pressUndo(in: application)
    try awaitCondition("Command-Z to show the former field value") { (try? formTextValue(in: application)) == start }
    try expectSaveState("Gespeichert", in: application)
    try pressRedo(in: application)
    try awaitCondition("Shift-Command-Z to fill the field again") { (try? formTextValue(in: application)) == typed }
    try pressUndo(in: application)
    try expectSaveState("Gespeichert", in: application)
    try expectUndoMenu(undo: nil, redo: "Formularfeld ausfüllen", in: application)

    // The field still has the focus; new typing is taken back as typing.
    try typeText("X", in: application)
    try expectUndoMenu(undo: "Texteingabe", redo: nil, in: application)
    try pressUndo(in: application)
    try expectSaveState("Gespeichert", in: application)

    // Typing, then a checkbox while the text field keeps the focus: the
    // checkbox is the latest change.
    try typeText("Y", in: application)
    try expectUndoMenu(undo: "Texteingabe", redo: nil, in: application)
    let typedBefore = try formTextValue(in: application)
    let checkboxBefore = try formCheckboxValue(in: application)
    try pressElement(named: "formCheckbox.KlarfolioConsent", in: application)
    try expectUndoMenu(undo: "Checkbox ändern", redo: nil, in: application)
    try pressUndo(in: application)
    try expectUndoMenu(undo: "Formularfeld ausfüllen", redo: "Checkbox ändern", in: application)
    try check(try formCheckboxValue(in: application) == checkboxBefore, "Command-Z did not switch the checkbox back")
    try check(try formTextValue(in: application) == typedBefore, "Command-Z changed the text instead of the checkbox")
    try pressUndo(in: application)
    try expectSaveState("Gespeichert", in: application)

    // Undo goes past the typing without leaving the field: redo brings back
    // the rotation first and then the text.
    try pressButton(titled: "Rechts drehen", in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: nil, in: application)
    let beforeTyping = try formTextValue(in: application)
    try typeText("Wort", in: application)
    try expectUndoMenu(undo: "Texteingabe", redo: nil, in: application)
    let afterTyping = try formTextValue(in: application)
    try check(afterTyping != beforeTyping, "typing after the rotation did not reach the form field")
    try pressUndo(in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: "Texteingabe", in: application)
    try check(try formTextValue(in: application) == beforeTyping, "Command-Z did not take back the typing")
    try expectSaveState("Ungespeichert", in: application)
    try pressUndo(in: application)
    try expectUndoMenu(undo: nil, redo: "Seite drehen", in: application)
    try expectSaveState("Gespeichert", in: application)
    try pressRedo(in: application)
    try expectUndoMenu(undo: "Seite drehen", redo: "Formularfeld ausfüllen", in: application)
    try check(try formTextValue(in: application) == beforeTyping, "Shift-Command-Z brought the text back too early")
    try pressRedo(in: application)
    try expectUndoMenu(undo: "Formularfeld ausfüllen", redo: nil, in: application)
    try check(try formTextValue(in: application) == afterTyping, "Shift-Command-Z lost the typed text")
    try expectSaveState("Ungespeichert", in: application)
    try pressUndo(in: application)
    try pressUndo(in: application)
    try expectSaveState("Gespeichert", in: application)
    print("PASS Command-Z and Shift-Command-Z work for typing, form fields, and checkboxes")
}

func recoveryQuestionIsVisible(in application: NSRunningApplication) -> Bool {
    ["recovery.restore", "recovery.discard", "recovery.later"].allSatisfy {
        element(named: $0, in: application) != nil
    }
}

/// A backup of an earlier aborted run, or a real one, is never discarded
/// here: it is postponed, at every start again.
func postponeRecovery(in application: NSRunningApplication) throws {
    pause(for: 1) // The question follows shortly after the window.
    guard recoveryQuestionIsVisible(in: application) else { return }
    try pressElement(named: "recovery.later", in: application)
    try awaitCondition("an unrelated backup to be postponed") {
        !recoveryQuestionIsVisible(in: application)
    }
}

func recoveryQuestionMentions(_ text: String, in application: NSRunningApplication) -> Bool {
    recoveryQuestionIsVisible(in: application)
        && snapshot(for: application).contains { visibleText(of: $0).contains("„\(text)“") }
}

/// Ends the real app like a crash, without any chance to clean up.
func restoreAfterKill(
    documentAt documentURL: URL,
    from runningApplication: NSRunningApplication,
    tracking: (NSRunningApplication?) -> Void
) throws -> NSRunningApplication {
    let original = try Data(contentsOf: documentURL)
    try openFixture(documentURL)
    try awaitCondition("the PDF for the crash test") {
        snapshot(for: runningApplication).contains { visibleText(of: $0).contains(documentURL.lastPathComponent) }
    }
    try pressWorkspaceToggle(in: runningApplication)
    try expectEditingMode(in: runningApplication)
    try pressButton(titled: "Textfeld", in: runningApplication)
    try awaitCondition("the edit before the crash") {
        snapshot(for: runningApplication).contains { visibleText(of: $0) == "Ungespeichert" }
    }
    pause(for: 5) // The backup follows two seconds after the last change.
    try check(kill(runningApplication.processIdentifier, SIGKILL) == 0, "the app could not be killed")
    try awaitCondition("the killed app to disappear") { runningApplication.isTerminated }
    tracking(nil)
    try check(try Data(contentsOf: documentURL) == original, "the crash changed the original PDF")

    var application = try launch()
    tracking(application)
    try awaitCondition("the question about unsaved changes after a crash") {
        recoveryQuestionMentions(documentURL.lastPathComponent, in: application)
    }
    try check(
        snapshot(for: application).contains {
            visibleText(of: $0).contains(documentURL.lastPathComponent)
                && visibleText(of: $0).contains("Das Original ist unverändert.")
        },
        "the recovery question does not name the document or the state of the original"
    )
    try pressElement(named: "recovery.later", in: application)
    try awaitCondition("Later to close the question") { !recoveryQuestionIsVisible(in: application) }
    try terminate(application)
    tracking(nil)

    application = try launch()
    tracking(application)
    try awaitCondition("the postponed question at the next start") {
        recoveryQuestionMentions(documentURL.lastPathComponent, in: application)
    }
    try pressElement(named: "recovery.restore", in: application)
    try awaitCondition("the restored unsaved document") {
        element(named: "documentEditedIndicator", in: application) != nil
            && snapshot(for: application).contains { visibleText(of: $0).contains(documentURL.lastPathComponent) }
    }
    try expectReadingMode(in: application)
    try check(try Data(contentsOf: documentURL) == original, "restoring changed the original PDF")

    try pressCommandShortcut(keyCode: 12, description: "Command-Q on restored changes", in: application)
    try expectUnsavedChangesAlert(in: application)
    try pressSafetyAction("documentSafety.discard", in: application)
    try awaitCondition("the app to quit after Discard") { application.isTerminated }
    tracking(nil)

    application = try launch()
    tracking(application)
    try expectReadingMode(in: application)
    pause(for: 2)
    try check(
        !recoveryQuestionMentions(documentURL.lastPathComponent, in: application),
        "discarded changes were offered again"
    )
    try postponeRecovery(in: application)
    try check(try Data(contentsOf: documentURL) == original, "discarding changed the original PDF")
    return application
}

/// Clicks the Dock icon of exactly this app bundle, like the user does.
func clickDockIcon(of application: NSRunningApplication) throws {
    let dock = try NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first.unwrap("the Dock")
    let path = try application.bundleURL.unwrap("the app's location").resolvingSymlinksInPath().path
    let icon = childElements(AXUIElementCreateApplication(dock.processIdentifier))
        .flatMap { childElements($0) }
        .first { (attribute($0, kAXURLAttribute) as? URL)?.resolvingSymlinksInPath().path == path }
    try press(try icon.unwrap("the app's Dock icon"), description: "the Dock icon")
}

func reopenFromDock(documentAt documentURL: URL, in application: NSRunningApplication) throws {
    func closeEveryWindow() throws {
        while windowCount(of: application) > 0 {
            let remaining = windowCount(of: application)
            try pressCommandShortcut(keyCode: 13, description: "Command-W before the Dock click", in: application)
            try awaitCondition("a clean window to close") { windowCount(of: application) < remaining }
        }
        pause(for: 0.5)
    }
    func expectOneWindow(after action: String) throws {
        try awaitCondition("a document window after \(action)") {
            windowCount(of: application) > 0 && element(named: "workspaceModeToggle", in: application) != nil
        }
        pause(for: 1) // A second window would follow shortly.
        try check(windowCount(of: application) == 1, "\(action) opened \(windowCount(of: application)) windows")
    }

    try openFixture(documentURL)
    try awaitCondition("the PDF before the Dock click") {
        snapshot(for: application).contains { visibleText(of: $0).contains(documentURL.lastPathComponent) }
    }
    try closeEveryWindow()
    try clickDockIcon(of: application)
    try clickDockIcon(of: application)
    try expectOneWindow(after: "two quick Dock clicks")
    try check(snapshot(for: application).contains { visibleText(of: $0).contains(documentURL.lastPathComponent) },
              "the new window does not show the open PDF")
    try expectReadingMode(in: application)
    print("PASS a Dock click without a window opens exactly one")

    let window = try childElements(
        AXUIElementCreateApplication(application.processIdentifier), attribute: kAXWindowsAttribute
    ).first.unwrap("the document window")
    func isMinimized() -> Bool { attribute(window, kAXMinimizedAttribute) as? Bool == true }
    try check(AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success,
              "the window cannot be minimized")
    try awaitCondition("the window in the Dock") { isMinimized() }
    pause(for: 1)
    try clickDockIcon(of: application)
    try awaitCondition("the minimized window to return") { !isMinimized() }
    try expectOneWindow(after: "a Dock click with a minimized window")

    let finder = try NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first.unwrap("the Finder")
    try awaitCondition("another app in front") {
        _ = finder.activate(options: [])
        return !application.isActive
    }
    try clickDockIcon(of: application)
    try awaitCondition("the Dock click to bring the app to the front") { application.isActive }
    try expectOneWindow(after: "a Dock click with a window")
    print("PASS a Dock click with a window brings back that window and opens no other")

    // Issue #26: a PDF from the Finder must still open only one window.
    try closeEveryWindow()
    pause(for: 0.6) // external-open deduplication interval
    try openFixture(documentURL)
    try clickDockIcon(of: application)
    try expectOneWindow(after: "opening a PDF without a window, then a Dock click")
    print("PASS a PDF opened without a window still gets exactly one, even with a Dock click")
}

/// Deletes the bookmarked last page and discards that on every way out. The
/// file never changes, so the personal bookmark has to come back each time.
func discardDeletedBookmarkedPage(
    documentAt documentURL: URL,
    from runningApplication: NSRunningApplication,
    tracking: (NSRunningApplication?) -> Void
) throws -> NSRunningApplication {
    var application = runningApplication
    let original = try Data(contentsOf: documentURL)

    func awaitDocument() throws {
        try awaitCondition("the PDF with the bookmark") {
            snapshot(for: application).contains { visibleText(of: $0).contains(documentURL.lastPathComponent) }
        }
        try expectReadingMode(in: application)
    }
    func expectBookmark(after way: String) throws {
        try openReaderNavigationPanel(in: application)
        do {
            try awaitCondition("the bookmark", timeout: 5) {
                element(named: "readerBookmark.page.3", in: application) != nil
            }
        } catch {
            throw SmokeFailure(description: "the bookmark is lost after Discard by \(way)")
        }
        try check(try Data(contentsOf: documentURL) == original, "Discard by \(way) changed the PDF")
        print("PASS Discard by \(way) keeps the bookmark of the deleted page")
    }
    func deleteBookmarkedPage() throws {
        try openReaderNavigationPanel(in: application)
        try pressElement(named: "readerOutline.page.3", in: application)
        try expectReaderPage(4, of: 4, in: application)
        try pressWorkspaceToggle(in: application)
        try expectEditingMode(in: application)
        try pressButton(titled: "Aktuelle Seite löschen", in: application)
        try expectSaveState("Ungespeichert", in: application)
    }
    func discard() throws {
        try expectUnsavedChangesAlert(in: application)
        try pressSafetyAction("documentSafety.discard", in: application)
    }

    try openFixture(documentURL)
    try awaitDocument()
    try openReaderNavigationPanel(in: application)
    try pressElement(named: "readerOutline.page.3", in: application)
    try expectReaderPage(4, of: 4, in: application)
    try pressElement(named: "readerAddBookmark", in: application)
    try awaitCondition("the new bookmark") { element(named: "readerBookmark.page.3", in: application) != nil }

    try deleteBookmarkedPage()
    pause(for: 0.6) // external-open deduplication interval
    try openFixture(fixtureURL)
    try discard()
    try awaitCondition("the other PDF") {
        snapshot(for: application).contains { visibleText(of: $0).contains(fixtureURL.lastPathComponent) }
    }
    try openFixture(documentURL)
    try awaitDocument()
    try expectBookmark(after: "opening another PDF")

    try deleteBookmarkedPage()
    try pressCommandShortcut(keyCode: 13, description: "Command-W after deleting a page", in: application)
    try discard()
    try awaitCondition("the window to close") { windowCount(of: application) == 0 }
    pause(for: 0.6)
    try openFixture(documentURL)
    try awaitDocument()
    try expectBookmark(after: "closing the window")

    try deleteBookmarkedPage()
    try pressCommandShortcut(keyCode: 12, description: "Command-Q after deleting a page", in: application)
    try discard()
    try awaitCondition("the app to quit after Discard") { application.isTerminated }
    tracking(nil)
    application = try launch()
    tracking(application)
    try postponeRecovery(in: application)
    try openFixture(documentURL)
    try awaitDocument()
    try expectBookmark(after: "quitting")
    return application
}

guard CGSessionCopyCurrentDictionary() != nil else {
    unavailable("no graphical macOS login session")
}

guard AXIsProcessTrusted() else {
    unavailable("the executing process has no macOS Accessibility permission")
}

do {
    guard let bundle = Bundle(url: appURL), let bundleIdentifier = bundle.bundleIdentifier else {
        throw SmokeFailure(description: "the app bundle has no readable bundle identifier")
    }

    guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty else {
        throw SmokeFailure(
            description: "the app is already running; close it or use a dedicated UI-smoke bundle identifier"
        )
    }

    let originalFixtureData = try Data(contentsOf: fixtureURL)
    let originalFormFixtureData = try Data(contentsOf: formFixtureURL)
    let originalOutlineFixtureData = try Data(contentsOf: outlineFixtureURL)
    let originalCropFixtureData = try Data(contentsOf: cropFixtureURL)
    let temporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("KlarfolioFormUISmoke-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: temporaryDirectory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

    let writableFormURL = temporaryDirectory.appendingPathComponent("Klarfolio-Formular-UI-Smoke.pdf")
    let writableOutlineURL = temporaryDirectory.appendingPathComponent("Klarfolio-Outline-UI-Smoke.pdf")
    let unreadablePDFURL = temporaryDirectory.appendingPathComponent("Nicht-lesbare-UI-Smoke.pdf")
    try FileManager.default.copyItem(at: formFixtureURL, to: writableFormURL)
    try FileManager.default.copyItem(at: outlineFixtureURL, to: writableOutlineURL)
    let originalWritableOutlineData = try Data(contentsOf: writableOutlineURL)
    try Data("This is intentionally not a PDF.".utf8).write(to: unreadablePDFURL)
    var activeApplication: NSRunningApplication?
    defer {
        if let activeApplication, !activeApplication.isTerminated {
            _ = activeApplication.terminate()

            let cleanupDeadline = Date().addingTimeInterval(5)
            while !activeApplication.isTerminated, Date() < cleanupDeadline {
                if let discard = element(named: "documentSafety.discard", in: activeApplication) {
                    _ = AXUIElementPerformAction(discard, kAXPressAction as CFString)
                }
                pauseBriefly()
            }

            if !activeApplication.isTerminated {
                _ = activeApplication.forceTerminate()
            }
        }
    }

    var application = try launch()
    activeApplication = application
    try awaitCondition("the workspace-mode toolbar button") {
        element(named: "workspaceModeToggle", in: application) != nil
    }
    try postponeRecovery(in: application)
    try expectReadingMode(in: application)
    print("PASS a fresh app launch starts in reading mode")

    try openFixture()
    try awaitCondition("the three-page PDF fixture to appear in the window title") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(fixtureURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    print("PASS versioned three-page PDF opens in reading mode")

    let undoPagesURL = temporaryDirectory.appendingPathComponent("Rueckgaengig-Seiten.pdf")
    let undoFormURL = temporaryDirectory.appendingPathComponent("Rueckgaengig-Formular.pdf")
    try FileManager.default.copyItem(at: fixtureURL, to: undoPagesURL)
    try FileManager.default.copyItem(at: formFixtureURL, to: undoFormURL)
    try verifyUndoAndRedo(pagesAt: undoPagesURL, formAt: undoFormURL, in: application)

    for pageIndex in 0..<4 {
        let cropURL = temporaryDirectory.appendingPathComponent("Zuschnitt-\(pageIndex * 90).pdf")
        try FileManager.default.copyItem(at: cropFixtureURL, to: cropURL)
        let originalCropDocument = try Data(contentsOf: cropURL)
        try openFixture(cropURL)
        try awaitCondition("the crop fixture to open") {
            snapshot(for: application).contains { visibleText(of: $0).contains(cropURL.lastPathComponent) }
        }
        try expectReadingMode(in: application)
        try pressWorkspaceToggle(in: application)
        try expectEditingMode(in: application)
        for _ in 0..<pageIndex {
            try pressButton(titled: "Nächste Seite", in: application)
            pause(for: 0.25)
        }
        try pressElement(named: "pageCrop.open", in: application)
        try awaitCondition("the current page crop sheet") {
            element(named: "pageCrop.warning", in: application) != nil
                && snapshot(for: application).contains { visibleText(of: $0).contains("Seite \(pageIndex + 1) zuschneiden") }
        }
        try check(visibleText(of: element(named: "pageCrop.warning", in: application)!).contains("keine sichere Schwärzung"),
                  "crop sheet is missing the content-retention warning")
        try pressElement(named: "pageCrop.margin.0.increase", in: application)
        try pressElement(named: "pageCrop.cancel", in: application)
        try awaitCondition("Cancel to close the crop draft without a dirty flag") {
            element(named: "pageCrop.apply", in: application) == nil
                && snapshot(for: application).contains { visibleText(of: $0) == "Gespeichert" }
        }
        try check(try Data(contentsOf: cropURL) == originalCropDocument, "Cancel wrote the crop file")
        print("PASS crop \(pageIndex * 90)° opens on the current page and Cancel preserves the clean document")

        try pressElement(named: "pageCrop.open", in: application)
        try awaitCondition("the crop controls") { element(named: "pageCrop.apply", in: application) != nil }
        try pressElement(named: "pageCrop.margin.0.increase", in: application)
        try pressElement(named: "pageCrop.margin.0.increase", in: application)
        try pressElement(named: "pageCrop.margin.1.increase", in: application)
        let displayWidth = (pageIndex % 2 == 0 ? 400.0 : 600.0) * 25.4 / 72 - 4
        let displayHeight = (pageIndex % 2 == 0 ? 600.0 : 400.0) * 25.4 / 72 - 2
        let expectedSize = "Sichtbarer Bereich: \(displayWidth.formatted(.number.precision(.fractionLength(1)))) × \(displayHeight.formatted(.number.precision(.fractionLength(1)))) mm"
        try awaitCondition("the visible crop dimensions in millimeters") {
            element(named: "pageCrop.size", in: application).map { visibleText(of: $0).contains(expectedSize) } ?? false
        }
        try pressElement(named: "pageCrop.apply", in: application)
        try awaitCondition("Apply to close the sheet and mark the PDF dirty") {
            element(named: "pageCrop.apply", in: application) == nil
                && snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" }
        }
        try check(try Data(contentsOf: cropURL) == originalCropDocument, "Apply prematurely wrote the crop file")
        try pressCommandShortcut(keyCode: 13, description: "Command-W after crop", in: application)
        try expectUnsavedChangesAlert(in: application)
        try cancelAndExpectOriginalDocument(at: cropURL, in: application)
        print("PASS crop \(pageIndex * 90)° Apply sets dirty state and closing still protects unsaved changes")
        try pressElement(named: "toolbarSaveDocument", in: application)
        try awaitCondition("the crop to save") {
            snapshot(for: application).contains { visibleText(of: $0) == "Gespeichert" }
        }
        let saved = try PDFDocument(url: cropURL).unwrap("the saved crop PDF")
        let page = try saved.page(at: pageIndex).unwrap("the cropped page")
        let media = page.bounds(for: .mediaBox)
        let twoMM: CGFloat = 2 * 72 / 25.4
        let fourMM = 2 * twoMM
        let expected: [CGRect] = [
            CGRect(x: fourMM, y: 0, width: 400 - fourMM, height: 600 - twoMM),
            CGRect(x: twoMM, y: fourMM, width: 400 - twoMM, height: 600 - fourMM),
            CGRect(x: 0, y: twoMM, width: 400 - fourMM, height: 600 - twoMM),
            CGRect(x: 0, y: 0, width: 400 - twoMM, height: 600 - fourMM)
        ]
        try check(media.size == CGSize(width: 400, height: 600), "crop changed MediaBox size")
        let expectedCrop = expected[pageIndex].offsetBy(dx: media.minX, dy: media.minY)
        let actualCrop = page.bounds(for: .cropBox)
        try check(abs(actualCrop.minX - expectedCrop.minX) < 0.001
                    && abs(actualCrop.minY - expectedCrop.minY) < 0.001
                    && abs(actualCrop.width - expectedCrop.width) < 0.001
                    && abs(actualCrop.height - expectedCrop.height) < 0.001,
                  "crop preview margins mapped to the wrong PDF coordinates")
        try check(page.rotation == pageIndex * 90, "crop changed rotation")
        for other in 0..<4 where other != pageIndex {
            let unchanged = try saved.page(at: other).unwrap("an untouched page")
            try check(unchanged.bounds(for: .cropBox) == unchanged.bounds(for: .mediaBox), "crop changed another page")
        }
        try openFixture(cropURL)
        try expectReadingMode(in: application)
        try pressWorkspaceToggle(in: application)
        try expectEditingMode(in: application)
        try pressElement(named: "pageCrop.open", in: application)
        try awaitCondition("the reopened crop sheet") { element(named: "pageCrop.reset", in: application) != nil }
        print("PASS crop \(pageIndex * 90)° Save/Reopen preserves rotation and the exact relative visible rectangle")
        try pressElement(named: "pageCrop.reset", in: application)
        try awaitCondition("Reset to mark the document dirty") {
            element(named: "pageCrop.apply", in: application) == nil
                && snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" }
        }
        try pressElement(named: "toolbarSaveDocument", in: application)
        try awaitCondition("the reset to save") {
            snapshot(for: application).contains { visibleText(of: $0) == "Gespeichert" }
        }
        let reset = try PDFDocument(url: cropURL).unwrap("the reset PDF")
        let resetPage = try reset.page(at: pageIndex).unwrap("the reset page")
        try check(resetPage.bounds(for: .cropBox) == resetPage.bounds(for: .mediaBox), "reset did not restore the MediaBox")
        let source = try (PDFDocument(url: cropFixtureURL)?.page(at: pageIndex)).unwrap("the source page")
        let sourceTokens = try source.string.unwrap("the original fixture text").split(whereSeparator: { $0.isWhitespace })
        let resetTokens = try resetPage.string.unwrap("the restored fixture text").split(whereSeparator: { $0.isWhitespace })
        // macOS 15 PDFKit adds leading/trailing whitespace to the original
        // extraction. Compare every token in order, never just containment.
        try check(!sourceTokens.isEmpty && resetTokens == sourceTokens,
                  "reset did not retain all original text; expected=\(String(reflecting: source.string)), actual=\(String(reflecting: resetPage.string))")
        try check(try Data(contentsOf: cropFixtureURL) == originalCropFixtureData, "the versioned crop fixture changed")
        print("PASS crop \(pageIndex * 90)° Reset restores the full page and text; source bytes remain unchanged")
    }

    try openFixture(writableOutlineURL)
    try awaitCondition("the four-page outline fixture to appear in the window title") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(writableOutlineURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try openReaderNavigationPanel(in: application)
    try expectReaderPage(1, of: 4, in: application)
    try pressElement(named: "readerOutline.page.2", in: application)
    try expectReaderPage(3, of: 4, in: application)
    print("PASS the nested outline chapter jumps to its real third-page destination")

    try pressElement(named: "readerAddBookmark", in: application)
    try awaitCondition("a reader bookmark for the third page") {
        element(named: "readerBookmark.page.2", in: application) != nil
            && element(named: "readerRemoveBookmark.page.2", in: application) != nil
    }
    try pressElement(named: "readerOutline.page.0", in: application)
    try expectReaderPage(1, of: 4, in: application)
    try pressElement(named: "readerBookmark.page.2", in: application)
    try expectReaderPage(3, of: 4, in: application)
    print("PASS a reader bookmark navigates back to the saved third page")

    try pressElement(named: "readerRemoveBookmark.page.2", in: application)
    try awaitCondition("the third-page reader bookmark to be removed") {
        element(named: "readerBookmark.page.2", in: application) == nil
            && element(named: "readerRemoveBookmark.page.2", in: application) == nil
    }
    try check(
        try Data(contentsOf: outlineFixtureURL) == originalOutlineFixtureData,
        "the UI smoke unexpectedly modified the versioned outline fixture"
    )
    try check(
        try Data(contentsOf: writableOutlineURL) == originalWritableOutlineData,
        "reader navigation or bookmarks unexpectedly modified the private outline PDF"
    )
    print("PASS a reader bookmark can be removed without editing the PDF")

    try openFixture()
    try awaitCondition("the three-page PDF fixture to return after outline navigation") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(fixtureURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    print("PASS switching away from the outline fixture preserves the reduced reader")

    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)

    try pressButton(titled: "Textfeld", in: application)
    try awaitCondition("the annotation to mark the PDF as unsaved") {
        snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" }
    }
    print("PASS annotation changes mark the open PDF as unsaved")

    try pressWorkspaceToggle(in: application)
    try expectReadingMode(in: application)
    try awaitCondition("the visible reading-mode dirty indicator") {
        element(named: "documentEditedIndicator", in: application) != nil
    }
    print("PASS reading mode keeps unsaved changes visibly marked")

    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)

    try pressCommandShortcut(keyCode: 13, description: "Command-W", in: application)
    try expectUnsavedChangesAlert(in: application)
    try cancelAndExpectOriginalDocument(in: application)
    try expectEditingMode(in: application)
    print("PASS Command-W warns before closing and Cancel preserves the dirty PDF")

    try pressCommandShortcut(keyCode: 12, description: "Command-Q", in: application)
    try expectUnsavedChangesAlert(in: application)
    try cancelAndExpectOriginalDocument(in: application)
    try expectEditingMode(in: application)
    print("PASS Command-Q warns before quitting and Cancel keeps the application open")

    try pressCommandShortcut(keyCode: 45, description: "Command-N", in: application)
    try expectUnsavedChangesAlert(in: application)
    try cancelAndExpectOriginalDocument(in: application)
    try expectEditingMode(in: application)
    print("PASS Command-N warns before document loss and Cancel preserves the dirty PDF")

    try openFixture()
    try expectUnsavedChangesAlert(in: application)
    try pressSafetyAction("documentSafety.discard", in: application)
    try awaitCondition("Discard to reopen the unchanged source PDF") {
        element(named: "documentSafety.discard", in: application) == nil
            && (element(named: "workspaceModeToggle", in: application).map {
                visibleText(of: $0).contains("Bearbeiten")
            } ?? false)
    }
    try check(
        try Data(contentsOf: fixtureURL) == originalFixtureData,
        "the UI smoke unexpectedly modified the versioned source fixture"
    )
    try expectReadingMode(in: application)
    print("PASS explicitly discarding changes reopens the original PDF in reading mode without modifying it")

    try discardByClosingAndExpectSavedState(openingWindowWith: unreadablePDFURL, in: application)
    try check(
        try Data(contentsOf: fixtureURL) == originalFixtureData,
        "closing with Discard unexpectedly modified the versioned source fixture"
    )
    print("PASS closing with Discard drops the changes: a new window shows the saved PDF without asking again")

    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    pause(for: 0.6) // external-open deduplication interval: same URL as above
    try openFixture(unreadablePDFURL)
    pause(for: 0.8)
    try check(
        snapshot(for: application).contains { visibleText(of: $0).contains(fixtureURL.lastPathComponent) },
        "opening an unreadable PDF replaced the valid current document"
    )
    try expectEditingMode(in: application)
    print("PASS an unreadable PDF keeps the current document and explicit editing mode")

    try openFixture(writableFormURL)
    try awaitCondition("the private PDF form copy to appear in reading mode") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(writableFormURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try expectPersistedForm(at: writableFormURL, text: "Andreas Test", checkbox: true)
    print("PASS the PDF form opens read-only without exposing editable controls")

    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    try awaitCondition("both existing PDF form fields in the editing inspector") {
        element(named: "formFieldsSection", in: application) != nil
            && element(named: "formText.KlarfolioName", in: application) != nil
            && element(named: "formCheckbox.KlarfolioConsent", in: application) != nil
    }
    try check(
        try formTextValue(in: application) == "Andreas Test",
        "the editing inspector did not load the PDF form's existing text value"
    )
    try check(
        try formCheckboxValue(in: application),
        "the editing inspector did not load the PDF form's existing checked state"
    )
    print("PASS the editing inspector exposes existing PDF text and checkbox values")

    let savedFormText = "Geprüfter Klarfolio-Formularwert"
    try setFormText(savedFormText, in: application)
    try press(try formCheckbox(in: application), description: "the PDF form checkbox")
    try awaitCondition("PDF form edits to mark the private document as unsaved") {
        (try? formTextValue(in: application)) == savedFormText
            && (try? formCheckboxValue(in: application)) == false
            && snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" }
    }
    try expectPersistedForm(at: writableFormURL, text: "Andreas Test", checkbox: true)
    print("PASS real text and checkbox edits mark the PDF dirty without prematurely writing the file")

    try pressWorkspaceToggle(in: application)
    try expectReadingMode(in: application)
    try awaitCondition("the dirty PDF form indicator in reading mode") {
        element(named: "documentEditedIndicator", in: application) != nil
    }
    try expectPersistedForm(at: writableFormURL, text: "Andreas Test", checkbox: true)
    print("PASS reading mode hides form controls while retaining the unsaved-change warning")

    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    try pressCommandShortcut(keyCode: 13, description: "Command-W on an edited PDF form", in: application)
    try expectUnsavedChangesAlert(in: application)
    try cancelAndExpectOriginalDocument(at: writableFormURL, in: application)
    try check(
        try formTextValue(in: application) == savedFormText && !formCheckboxValue(in: application),
        "Cancel discarded the pending PDF form values"
    )
    print("PASS closing an edited PDF form warns before data loss and Cancel preserves its values")

    guard let saveButton = element(named: "toolbarSaveDocument", in: application) else {
        throw SmokeFailure(description: "the PDF form save button is missing")
    }
    try press(saveButton, description: "the PDF form toolbar save button")
    try awaitCondition("saving the PDF form to clear the dirty state") {
        snapshot(for: application).contains { visibleText(of: $0) == "Gespeichert" }
    }
    try expectPersistedForm(at: writableFormURL, text: savedFormText, checkbox: false)
    print("PASS the real Save command persists both form values and preserves existing annotations")

    try openFixture()
    try awaitCondition("the clean text PDF to replace the saved form") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(fixtureURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try openFixture(writableFormURL)
    try awaitCondition("the saved PDF form to reopen in reading mode") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(writableFormURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    try awaitCondition("the saved PDF form to reopen with both persisted field values") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(writableFormURL.lastPathComponent)
        }
            && (try? formTextValue(in: application)) == savedFormText
            && (try? formCheckboxValue(in: application)) == false
            && snapshot(for: application).contains { visibleText(of: $0) == "Gespeichert" }
    }
    print("PASS reopening the saved PDF in the real app restores text and checkbox values")

    let savedOnReplacementText = "Über Dokumentwechsel gespeichert"
    try setFormText(savedOnReplacementText, in: application)
    try press(try formCheckbox(in: application), description: "the PDF form checkbox")
    try awaitCondition("the second PDF form edit to mark the document unsaved") {
        (try? formTextValue(in: application)) == savedOnReplacementText
            && (try? formCheckboxValue(in: application)) == true
            && snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" }
    }

    try openFixture()
    try expectUnsavedChangesAlert(in: application)
    try pressSafetyAction("documentSafety.save", in: application)
    try awaitCondition("Save to persist the form and open the replacement PDF") {
        element(named: "documentSafety.discard", in: application) == nil
            && snapshot(for: application).contains {
                visibleText(of: $0).contains(fixtureURL.lastPathComponent)
            }
            && (element(named: "workspaceModeToggle", in: application).map {
                visibleText(of: $0).contains("Bearbeiten")
            } ?? false)
    }
    try expectReadingMode(in: application)
    try expectPersistedForm(at: writableFormURL, text: savedOnReplacementText, checkbox: true)
    try check(
        try Data(contentsOf: formFixtureURL) == originalFormFixtureData,
        "the UI smoke unexpectedly modified the versioned PDF form fixture"
    )
    try check(
        try Data(contentsOf: fixtureURL) == originalFixtureData,
        "the UI smoke unexpectedly modified the versioned text fixture"
    )
    print("PASS saving through the replacement warning preserves the form without touching either source fixture")

    try openFixture(writableOutlineURL)
    try awaitCondition("the outline fixture to return after a document switch") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(writableOutlineURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try openReaderNavigationPanel(in: application)
    try expectReaderPage(3, of: 4, in: application)
    print("PASS the outline fixture restores its last page after a document switch")

    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    print("PASS editing mode remains an explicit opt-in before restart")

    try terminate(application)
    activeApplication = nil

    application = try launch()
    activeApplication = application
    try postponeRecovery(in: application)
    try expectReadingMode(in: application)
    print("PASS a clean restart resets an earlier editing session to reading mode")

    try openFixture(writableOutlineURL)
    try awaitCondition("the outline fixture to reopen after an app restart") {
        snapshot(for: application).contains {
            visibleText(of: $0).contains(writableOutlineURL.lastPathComponent)
        }
    }
    try expectReadingMode(in: application)
    try openReaderNavigationPanel(in: application)
    try expectReaderPage(3, of: 4, in: application)
    try check(
        try Data(contentsOf: outlineFixtureURL) == originalOutlineFixtureData,
        "restoring the outline fixture unexpectedly modified its versioned source"
    )
    try check(
        try Data(contentsOf: writableOutlineURL) == originalWritableOutlineData,
        "restoring the outline fixture unexpectedly modified the private PDF"
    )
    print("PASS the outline fixture restores its last page after an app restart")

    // Protected-document flows use private fixture copies only.
    let protectionRoot = fixtureURL.deletingLastPathComponent()
    var protectedCopies: [String: URL] = [:]
    var protectedBytes: [String: Data] = [:]
    for name in ["password", "restricted", "signed", "empty-signature", "signature-placeholder"] {
        let source = protectionRoot.appendingPathComponent("fixture-\(name).pdf")
        let copy = temporaryDirectory.appendingPathComponent("Schutz-\(name).pdf")
        try FileManager.default.copyItem(at: source, to: copy)
        protectedCopies[name] = copy
        protectedBytes[name] = try Data(contentsOf: source)
    }
    func inputPassword(_ value: String) throws {
        try awaitCondition("the secure PDF password input") {
            element(named: "documentPassword.input", in: application) != nil
        }
        let field = try element(named: "documentPassword.input", in: application).unwrap("password input")
        try check(attribute(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole,
                  "PDF password input is not a secure text field")
        try check(AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success,
                  "could not fill the synthetic password input")
        try pressElement(named: "documentPassword.open", in: application)
    }
    try pressWorkspaceToggle(in: application)
    try expectEditingMode(in: application)
    try pressButton(titled: "Notiz", in: application)
    try openFixture(protectedCopies["password"]!)
    try inputPassword("wrong")
    try awaitCondition("the incorrect-password retry") {
        snapshot(for: application).contains { visibleText(of: $0).contains("Das Passwort ist nicht korrekt.") }
    }
    try check(element(named: "documentSafety.discard", in: application) == nil,
              "dirty confirmation appeared before the PDF was unlocked")
    try pressElement(named: "documentPassword.cancel", in: application)
    try expectEditingMode(in: application)
    try check(snapshot(for: application).contains { visibleText(of: $0) == "Ungespeichert" },
              "password cancellation lost dirty state")
    try check(snapshot(for: application).contains { visibleText(of: $0).contains(writableOutlineURL.lastPathComponent) },
              "password cancellation replaced the document")
    print("PASS secure wrong-password retry and Cancel preserve the dirty PDF and editing mode")

    pause(for: 0.6) // external-open deduplication interval
    try openFixture(protectedCopies["password"]!)
    try inputPassword("klarfolio-test-open")
    try expectUnsavedChangesAlert(in: application)
    try pressSafetyAction("documentSafety.cancel", in: application)
    try expectEditingMode(in: application)
    print("PASS a correct password still respects Cancel in the dirty-document guard")

    pause(for: 0.6)
    try openFixture(protectedCopies["password"]!)
    try inputPassword("klarfolio-test-open")
    try expectUnsavedChangesAlert(in: application)
    try pressSafetyAction("documentSafety.discard", in: application)
    try expectReadingMode(in: application)
    try awaitCondition("the encrypted-document protection reason") {
        element(named: "documentProtection.reason", in: application).map {
            visibleText(of: $0).contains("Verschlüsseltes PDF")
        } ?? false
    }
    print("PASS the unlocked PDF opens Reader-First with a visible encryption limitation")

    for name in ["password", "restricted", "signed"] {
        if name != "password" { try openFixture(protectedCopies[name]!) }
        try expectReadingMode(in: application)
        try awaitCondition("the protected document notice") {
            element(named: "documentProtection.reason", in: application) != nil
        }
        if name == "signed" {
            try check(element(named: "documentProtection.reason", in: application).map {
                visibleText(of: $0).contains("Gültigkeit der Signatur wurde nicht geprüft")
            } ?? false, "signed notice implies certificate validation")
        }
        try pressWorkspaceToggle(in: application)
        try expectEditingMode(in: application)
        for identifier in ["toolbarSaveDocument", "pageCrop.open", "formText.KlarfolioName", "formCheckbox.KlarfolioConsent"] {
            let control = try element(named: identifier, in: application).unwrap("protected control \(identifier)")
            try check(attribute(control, kAXEnabledAttribute) as? Bool == false,
                      "protected control remains enabled: \(identifier)")
        }
        for title in ["Notiz", "Leere Seite", "PDF zusammenführen", "Extrahieren …"] {
            let control = try button(titled: title, in: application).unwrap("protected action \(title)")
            try check(attribute(control, kAXEnabledAttribute) as? Bool == false,
                      "protected action remains enabled: \(title)")
        }
        try pressCommandShortcut(keyCode: 1, description: "Command-S on protected PDF", in: application)
        try check(try Data(contentsOf: protectedCopies[name]!) == protectedBytes[name], "protected original was rewritten")
        print("PASS \(name) disables Save, Crop, forms, annotations, pages and exports; Command-S preserves bytes")
    }
    for name in ["empty-signature", "signature-placeholder"] {
        try openFixture(protectedCopies[name]!)
        try expectReadingMode(in: application)
        try check(element(named: "documentProtection.reason", in: application) == nil,
                  "an unsigned control is incorrectly treated as signed")
        try pressWorkspaceToggle(in: application)
        try expectEditingMode(in: application)
        let save = try element(named: "toolbarSaveDocument", in: application).unwrap("unsigned Save")
        try check(attribute(save, kAXEnabledAttribute) as? Bool == true, "unsigned control cannot be edited")
        print("PASS \(name) remains an ordinary editable PDF")
    }
    for (name, bytes) in protectedBytes {
        try check(try Data(contentsOf: protectedCopies[name]!) == bytes, "private protection fixture changed")
        try check(try Data(contentsOf: protectionRoot.appendingPathComponent("fixture-\(name).pdf")) == bytes,
                  "versioned protection fixture changed")
    }
    print("PASS all protected and unsigned-control source fixtures remain byte-identical")

    let bookmarkURL = temporaryDirectory.appendingPathComponent("Lesezeichen-UI-Smoke.pdf")
    try FileManager.default.copyItem(at: outlineFixtureURL, to: bookmarkURL)
    application = try discardDeletedBookmarkedPage(documentAt: bookmarkURL, from: application) { activeApplication = $0 }

    try reopenFromDock(documentAt: bookmarkURL, in: application)

    let crashURL = temporaryDirectory.appendingPathComponent("Absturz-UI-Smoke.pdf")
    try FileManager.default.copyItem(at: fixtureURL, to: crashURL)
    application = try restoreAfterKill(documentAt: crashURL, from: application) { activeApplication = $0 }
    print("PASS a killed app offers the unsaved changes, restores them and keeps the original byte-identical")

    try terminate(application)
    activeApplication = nil
    print("UI smoke passed.")
} catch {
    FileHandle.standardError.write(Data("UI smoke failed: \(error)\n".utf8))
    exit(1)
}
SWIFT

if swift -e "$smoke_program" "$app_bundle" "$pdf_fixture" "$form_fixture" "$outline_fixture" "$crop_fixture"; then
  exit 0
else
  smoke_status=$?
fi

if [[ "$smoke_status" -eq 77 && "$allow_headless" -eq 1 ]]; then
  printf '%s\n' \
    "::warning::UI smoke skipped: no graphical macOS session or Accessibility permission." \
    "Fixture regression tests still run, but no accessibility interaction was claimed."
  exit 0
fi

exit "$smoke_status"
