import AppKit
import SwiftTerm
import XCTest
@testable import tetmuxUI

/// Where the Edit menu's Cut, Copy, Paste and Select All go.
///
/// The menu's Paste used to know only about panes, so ⌘V typed into the host editor's ssh options
/// field went into the terminal *behind the sheet*. The decision is a function of what has the
/// keyboard, so it is asserted on that function with real AppKit objects — a sheet is a window of
/// its own, and a `TextField` being typed in is its window's field editor — rather than through a
/// key window, which a test process does not have.
@MainActor
final class EditMenuTests: XCTestCase {

    private func window() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: true
        )
    }

    private func pane() -> PaneTerminalView {
        PaneTerminalView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 200),
            font: TerminalTheme.default.resolvedFont()
        )
    }

    /// The bug as reported: a text field in a sheet over a window of panes.
    func testATextFieldInASheetTakesThePasteRatherThanThePaneBehindIt() throws {
        let main = window()
        let sheet = window()
        let fieldEditor = try XCTUnwrap(sheet.fieldEditor(true, for: nil))

        XCTAssertEqual(
            EditMenu.route(firstResponder: fieldEditor, keyWindow: sheet, paneWindow: main),
            .textEditor(fieldEditor)
        )
    }

    /// A text field in the window of panes itself — the launcher's, the find bar's — wins too.
    func testATextFieldBesideThePanesStillTakesIt() throws {
        let main = window()
        let fieldEditor = try XCTUnwrap(main.fieldEditor(true, for: nil))

        XCTAssertEqual(
            EditMenu.route(firstResponder: fieldEditor, keyWindow: main, paneWindow: main),
            .textEditor(fieldEditor)
        )
    }

    /// A sheet in front with a button or nothing focused: not the pane behind it either.
    func testASheetWithNoTextFieldFocusedReachesNoPane() {
        let main = window()
        let sheet = window()

        XCTAssertEqual(EditMenu.route(firstResponder: sheet, keyWindow: sheet, paneWindow: main), .nowhere)
        XCTAssertEqual(EditMenu.route(firstResponder: nil, keyWindow: sheet, paneWindow: main), .nowhere)
    }

    /// The ordinary case is unchanged: a pane with the keyboard in the window of panes.
    func testAPaneWithTheKeyboardIsAPaneAndNotATextField() {
        let main = window()

        XCTAssertEqual(EditMenu.route(firstResponder: pane(), keyWindow: main, paneWindow: main), .pane)
        // Focus on the sidebar rather than a pane still pastes into the focused pane, as it did.
        XCTAssertEqual(EditMenu.route(firstResponder: main, keyWindow: main, paneWindow: main), .pane)
        // With nothing to compare against, the pane — what the menu did before the routing existed.
        XCTAssertEqual(EditMenu.route(firstResponder: pane(), keyWindow: nil, paneWindow: nil), .pane)
    }

    /// SwiftTerm's `copy(_:)` empties the pasteboard when nothing is selected; ⌘C in a pane with no
    /// selection must leave whatever was copied last where it is. Reads the change count only, so
    /// running this does not touch the clipboard of whoever runs it.
    func testCopyingAPaneWithNothingSelectedLeavesThePasteboardAlone() {
        let before = NSPasteboard.general.changeCount
        EditMenu.copySelection(of: pane())
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
    }
}
