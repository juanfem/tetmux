import AppKit
import SwiftTerm
import SwiftUI
import tetmuxCore

public struct TetmuxApp: App {
    @State private var model = AppModel()
    @NSApplicationDelegateAdaptor(TetmuxAppDelegate.self) private var appDelegate

    public init() {}

    public var body: some Scene {
        // A `WindowGroup` has always been able to open more than one window; what stopped it being
        // useful was that every one of them shared `AppModel`'s single selection and single set of
        // sheets. `RootView` owns a `WindowState` per window now, so ⌘N is a real second window
        // rather than a second view of the same one.
        WindowGroup(id: RootScene.mainWindowId) {
            RootView(model: model)
                .frame(minWidth: 900, minHeight: 560)
                .task {
                    // The Dock menu is AppKit's, built outside any scene, so it reaches the model
                    // through the delegate rather than through an environment it does not have.
                    appDelegate.model = model
                    await model.bootstrap()
                }
        }
        .windowToolbarStyle(.unified)
        .commands { menuCommands }

        // F4.30 — every known session, attachable without bringing the main window forward.
        MenuBarExtra("tetmux", systemImage: "terminal.fill") {
            MenuBarContent(model: model)
        }

        // Without a `Settings` scene macOS shows no "Settings…" item at all, so `TerminalTheme` —
        // whose own comment called itself the thing "the eventual settings pane" would write to —
        // had no way of ever being written to. ⌘, is AppKit's, not ours to bind.
        Settings {
            SettingsView(model: model)
        }
    }

    /// Menu items are built from `KeymapPolicy` so the documented keymap and what the application
    /// actually intercepts cannot drift apart (F4.22).
    @CommandsBuilder
    private var menuCommands: some Commands {
        let keymap = model.keymap

        CommandGroup(replacing: .newItem) {
            // A second window of the application, which is what ⌘N means everywhere else. The
            // `newWindow` item below it is the tmux one, which this app shows as a tab (item 11).
            NewAppWindowButton(title: ApplicationShortcut.newAppWindow.title, model: model)
                .keyboardShortcut(.newAppWindow, in: keymap)
            Divider()
            // F4.27 — a passthrough host has no tmux window and no pane tree for these to act on,
            // and tmux's own bindings do the job in that mode. They were already inert there; being
            // greyed out is the part that says so.
            Group {
                // Ordered by what they contain: a session holds tabs, a tab holds panes. The macOS
                // window above the divider is the app's own container and is a different kind of
                // thing, which is why it sits apart rather than at the top of this list.
                Button(ApplicationShortcut.newSession.title) { model.createSessionFromMenu() }
                    .keyboardShortcut(.newSession, in: keymap)
                Button(ApplicationShortcut.newWindow.title) { model.newWindow() }
                    .keyboardShortcut(.newWindow, in: keymap)
                Button(ApplicationShortcut.splitRight.title) { model.split(leftRight: true) }
                    .keyboardShortcut(.splitRight, in: keymap)
                Button(ApplicationShortcut.splitDown.title) { model.split(leftRight: false) }
                    .keyboardShortcut(.splitDown, in: keymap)
            }
            .disabled(model.activeHostIsPassthrough)
        }
        // AppKit's File ▸ Close owns ⌘W, which the tab needs. Replacing `.saveItem` — the group
        // it belongs to — is the only way to take it out; mutating the `NSMenuItem` does not hold,
        // because SwiftUI rebuilds the File menu and restores it. Our replacement does the same job
        // on ⇧⌘W, through the same `performClose:` the original used, so window closing is
        // unchanged apart from the chord.
        CommandGroup(replacing: .saveItem) {
            Button("Close Window") {
                NSApp.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
        }
        // Replacing `.pasteboard` rather than `.textEditing`: AppKit's own Paste lives in the
        // pasteboard group and comes first in menu order, so leaving it there put two ⌘V items in the
        // Edit menu and let the standard one win. SwiftTerm validates `paste(_:)` as always enabled,
        // so that route fed the clipboard through per-keystroke `send-keys` and bypassed the buffer
        // chunking whose own comment says a megabyte of `send-keys` will wedge the channel.
        //
        // Replacing the group takes Cut, Copy and Select All with it, so they are put back here —
        // without them ⌘C, ⌘X and ⌘A did nothing in any text field, and ⌘C in a pane reached
        // SwiftTerm's `keyDown`, which drops the selection it was meant to copy. See `EditMenu` for
        // where each of the four sends what it is given.
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { EditMenu.cut(model) }
                .keyboardShortcut("x")
            Button("Copy") { EditMenu.copy(model) }
                .keyboardShortcut("c")
            Button(ApplicationShortcut.paste.title) { EditMenu.paste(model) }
                .keyboardShortcut(.paste, in: keymap)
            Button("Select All") { EditMenu.selectAll(model) }
                .keyboardShortcut("a")
            Divider()
            // F4.21. The chord itself is taken by `KeyEventMonitor` before this item ever sees it —
            // it has to be, since the whole point is to run ahead of menu key equivalents — so this
            // is here to *say* the escape exists and what it is bound to. Clicking it arms the mode
            // as well, which is the only way to reach it with the keymap rebound to something the
            // menu cannot show.
            Button(ApplicationShortcut.sendNextLiteral.title) { model.armLiteralEscape() }
                .keyboardShortcut(.sendNextLiteral, in: keymap)
        }
        // Find lives in `.textEditing`, which used to be replaced wholesale by the Paste button
        // above — which is what unplugged SwiftTerm's find bar. It is reachable only through the
        // standard `performTextFinderAction` responder chain, so this hands it back.
        CommandGroup(replacing: .textEditing) {
            Button(ApplicationShortcut.find.title) { model.showFindBar() }
                .keyboardShortcut(.find, in: keymap)
        }
        CommandGroup(after: .toolbar) {
            Button(ApplicationShortcut.increaseFontSize.title) { model.adjustFontSize(by: 1) }
                .keyboardShortcut(.increaseFontSize, in: keymap)
            Button(ApplicationShortcut.decreaseFontSize.title) { model.adjustFontSize(by: -1) }
                .keyboardShortcut(.decreaseFontSize, in: keymap)
            Button(ApplicationShortcut.resetFontSize.title) { model.resetFontSize() }
                .keyboardShortcut(.resetFontSize, in: keymap)
            Divider()
        }
        CommandMenu("Session") {
            Button(ApplicationShortcut.launcher.title) { model.toggleLauncherFromMenu() }
                .keyboardShortcut(.launcher, in: keymap)
            Divider()
            // Naming and re-showing a session are as meaningless on a passthrough host as splitting
            // one: the tmux window and session these act on are exactly what §4.6 does not have. The
            // launcher above stays enabled, because discovery across the *other* hosts is the one
            // thing F4.27 says must keep working.
            Group {
                Button(ApplicationShortcut.renameWindow.title) { model.requestRenameWindowFromMenu() }
                    .keyboardShortcut(.renameWindow, in: keymap)
                Button(ApplicationShortcut.renameSession.title) { model.requestRenameSessionFromMenu() }
                    .keyboardShortcut(.renameSession, in: keymap)
                Divider()
                // F4.12 — acts on the frontmost window's subject, like every other command here.
                Button("Open in New Window") { model.detachActiveWindow() }
            }
            .disabled(model.activeHostIsPassthrough)
            Divider()
            // F4.37. Pinning needs a session; the other two do not, since what they reach may be on
            // a different host from the passthrough one in front.
            Button(model.activeSessionIsPinned ? "Unpin Session" : ApplicationShortcut.togglePinSession.title) {
                model.togglePinForActiveSession()
            }
            .keyboardShortcut(.togglePinSession, in: keymap)
            .disabled(model.activeHostIsPassthrough)
            Button(ApplicationShortcut.previousSession.title) { model.switchToPreviousSession() }
                .keyboardShortcut(.previousSession, in: keymap)
                .disabled(!model.activeWindowHasPreviousSession)
            // Every slot always has an item, titled with its session once it has one: the chord
            // already says which slot it is, and the name is what the menu is for. An empty slot is
            // still an item, and an enabled one, because a chord no menu item claims is not dropped —
            // it falls through to the pane, and ⌃⌘3 with two pins would type into the shell. So the
            // empty slot claims it and beeps, the way a browser answers ⌘7 with six tabs.
            let pins = model.activePins
            Menu("Pinned Sessions") {
                ForEach(Array(ApplicationShortcut.pinnedSessions.enumerated()), id: \.element) { index, shortcut in
                    Button(index < pins.count ? model.menuTitle(for: pins[index]) : shortcut.title) {
                        model.openPinnedSession(at: index)
                    }
                    .keyboardShortcut(shortcut, in: keymap)
                }
            }
            Divider()
            Button(ApplicationShortcut.closeWindow.title) { model.requestCloseWindowFromMenu() }
                .keyboardShortcut(.closeWindow, in: keymap)
                .disabled(model.activeHostIsPassthrough)
            Button(ApplicationShortcut.closePane.title) { model.closePane() }
                .keyboardShortcut(.closePane, in: keymap)
                .disabled(model.activeHostIsPassthrough)
        }
        CommandMenu("Pane") {
            // Every item here is about a pane or a tmux window, neither of which a passthrough host
            // has. `CommandMenu` itself takes no `.disabled`, so the group inside it does.
            Group {
                Button(ApplicationShortcut.zoomPane.title) { model.toggleZoom() }
                    .keyboardShortcut(.zoomPane, in: keymap)
                Divider()
                Button(ApplicationShortcut.focusNextPane.title) { model.focusAdjacentPane(offset: 1) }
                    .keyboardShortcut(.focusNextPane, in: keymap)
                Button(ApplicationShortcut.focusPreviousPane.title) { model.focusAdjacentPane(offset: -1) }
                    .keyboardShortcut(.focusPreviousPane, in: keymap)
                Divider()
                Button(ApplicationShortcut.nextWindow.title) { model.selectAdjacentWindow(offset: 1) }
                    .keyboardShortcut(.nextWindow, in: keymap)
                Button(ApplicationShortcut.previousWindow.title) { model.selectAdjacentWindow(offset: -1) }
                    .keyboardShortcut(.previousWindow, in: keymap)
                Divider()
                copyMode
            }
            .disabled(model.activeHostIsPassthrough)
        }
    }

    /// tmux's copy mode, as a small documented vocabulary rather than an emulation of its key table.
    ///
    /// Everything here is `send-keys -X`, which names the *action* — so it means the same thing
    /// whether the user's `mode-keys` is emacs or vi, which a key name would not. The pane itself is
    /// unaffected: a key typed into a pane in copy mode still goes to tmux and is still looked up in
    /// whichever table the user configured (verified on 3.7b — `Up` moves the copy cursor), so this
    /// adds a way in and a way to reach the Mac's pasteboard without taking anything away.
    @ViewBuilder
    private var copyMode: some View {
        let keymap = model.keymap
        // One item for entering and leaving. Which one applies is never in doubt once the pane is in
        // front of you, and two items would leave one of them permanently greyed out.
        Button(model.focusedPaneIsInCopyMode ? "Leave Copy Mode" : ApplicationShortcut.copyMode.title) {
            model.toggleCopyMode()
        }
        .keyboardShortcut(.copyMode, in: keymap)
        // Outside the submenu and deliberately never disabled: the service enters copy mode itself,
        // which is what makes searching tmux's history one action from an ordinary shell prompt
        // rather than a thing that does nothing until you have entered the mode first.
        Button(ApplicationShortcut.copyModeSearch.title) { model.requestCopyModeSearchFromMenu() }
            .keyboardShortcut(.copyModeSearch, in: keymap)
        Menu("Copy Mode") {
            Button(ApplicationShortcut.copyModeStartSelection.title) {
                model.copyModeAction(.beginSelection)
            }
            .keyboardShortcut(.copyModeStartSelection, in: keymap)
            Button(ApplicationShortcut.copyModeCopy.title) { model.copySelection() }
                .keyboardShortcut(.copyModeCopy, in: keymap)
            Button("Clear Selection") { model.copyModeAction(.clearSelection) }
            Divider()
            Button("Page Up") { model.copyModeAction(.pageUp) }
            Button("Page Down") { model.copyModeAction(.pageDown) }
            Button("Top of History") { model.copyModeAction(.historyTop) }
            Button("Bottom of History") { model.copyModeAction(.historyBottom) }
            Divider()
            Button("Find Next") { model.copyModeAction(.searchAgain) }
            Button("Find Previous") { model.copyModeAction(.searchReverse) }
        }
        // Every item in here acts *inside* the mode, and `SessionService` refuses one sent to a pane
        // that is not in a mode — so outside it they would each be a click that silently did nothing.
        // Search is deliberately not in here, for exactly that reason.
        .disabled(!model.focusedPaneIsInCopyMode)
    }
}

/// ⌘N, as a view rather than a bare `Button`.
///
/// `openWindow` is an `@Environment` action and `Commands` has no environment to read it from, so the
/// menu item has to be something that does. `AppModel.requestedWindow` works around the same
/// restriction for windows the model asks for; this needs no round trip because it opens a plain
/// window with nothing to seed it with.
private struct NewAppWindowButton: View {
    let title: String
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            // Takes after the window it was asked from, which the Dock's identically-titled item
            // deliberately does not — see `openNewAppWindowFromMenu`. What it must not do is what it
            // did before: open a bare window with no seed, leaving the tree to `.automatic`, which
            // is AppKit's judgement rather than an instruction and came up collapsed however the
            // asking window looked.
            model.openAppWindow = { openWindow(id: RootScene.mainWindowId) }
            model.openNewAppWindowFromMenu()
        }
    }
}

/// Cut, Copy, Paste and Select All, sent to whatever has the keyboard.
///
/// The Edit menu's own items are replaced (see `menuCommands`), and a replacement that only knew
/// about panes is the bug this exists for: ⌘V in the host editor's ssh options field pasted into
/// the terminal *behind the sheet*. A text field with the keyboard — any sheet's, the launcher's,
/// the find bar's, Settings' — gets AppKit's own action, exactly as the standard menu would have
/// sent it. A pane gets tetmux's routes.
@MainActor
enum EditMenu {
    /// Where an Edit command goes, decided from what has the keyboard and nothing else.
    enum Route: Equatable {
        /// A text field is being typed in; it gets AppKit's own action.
        case textEditor(NSText)
        /// No text field has the keyboard, and the window it is in is one showing panes.
        case pane
        /// A sheet or another window is in front with no text field focused.
        case nowhere
    }

    /// `paneWindow` is the macOS window whose panes a pane route would reach. A text field wins
    /// wherever it is; otherwise anything other than that window in front — a sheet over it, which is
    /// a window of its own, or Settings — reaches nothing: the pane behind a sheet is not where
    /// anybody is typing. Without a `paneWindow` to compare against, the pane, as before this existed.
    static func route(firstResponder: NSResponder?, keyWindow: NSWindow?, paneWindow: NSWindow?) -> Route {
        // The field editor of a `TextField` or `SecureField` while it is being typed in, or the view
        // behind a `TextEditor`. A pane is never one: `TerminalView` is a plain `NSView`.
        if let editor = firstResponder as? NSText { return .textEditor(editor) }
        if let keyWindow, let paneWindow, keyWindow !== paneWindow { return .nowhere }
        return .pane
    }

    static func cut(_ model: AppModel) {
        if case .textEditor(let editor) = current(model) { send(#selector(NSText.cut(_:)), to: editor) }
    }

    static func copy(_ model: AppModel) {
        switch current(model) {
        case .textEditor(let editor): send(#selector(NSText.copy(_:)), to: editor)
        case .pane: copySelection(of: NSApp.keyWindow?.firstResponder as? TerminalView)
        case .nowhere: break
        }
    }

    /// A pane's goes through `pasteIntoFocusedPane`, never SwiftTerm's keystroke-per-character
    /// `paste(_:)`.
    static func paste(_ model: AppModel) {
        switch current(model) {
        case .textEditor(let editor): send(#selector(NSText.paste(_:)), to: editor)
        case .pane: model.pasteIntoFocusedPane()
        case .nowhere: break
        }
    }

    /// A pane's is SwiftTerm's: the emulator's whole buffer, ready for ⌘C, as in Terminal.app.
    static func selectAll(_ model: AppModel) {
        switch current(model) {
        case .textEditor(let editor): send(#selector(NSText.selectAll(_:)), to: editor)
        case .pane: (NSApp.keyWindow?.firstResponder as? TerminalView)?.selectAll(nil)
        case .nowhere: break
        }
    }

    /// Copies what a pane has selected, and nothing when it has nothing. SwiftTerm's own `copy(_:)`
    /// does not check: with no selection it empties the pasteboard, a silent loss of whatever was
    /// there.
    static func copySelection(of terminal: TerminalView?) {
        guard let terminal, let selection = terminal.getSelection(), !selection.isEmpty else { return }
        terminal.copy(terminal)
    }

    private static func current(_ model: AppModel) -> Route {
        route(
            firstResponder: NSApp.keyWindow?.firstResponder,
            keyWindow: NSApp.keyWindow,
            paneWindow: model.activeWindowState?.nsWindow
        )
    }

    /// Sends an action only if the editor would enable it, which is how a secure field refuses to
    /// hand its contents to Copy and Cut. Asked the way an `NSMenu` asks: `validateMenuItem` where
    /// the target has one, `validateUserInterfaceItem` otherwise.
    private static func send(_ action: Selector, to editor: NSText) {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        if let validating = editor as? NSMenuItemValidation {
            guard validating.validateMenuItem(item) else { return }
        } else if let validating = editor as? NSUserInterfaceValidations {
            guard validating.validateUserInterfaceItem(item) else { return }
        }
        NSApp.sendAction(action, to: editor, from: item)
    }
}

/// A SwiftPM executable has no app bundle, so nothing sets the activation policy for us; without
/// this the window opens behind everything and never takes focus.
@MainActor
public final class TetmuxAppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the scene as it comes up. Weak, because the delegate outlives nothing but the process
    /// and must not be the reason the model is kept alive.
    public weak var model: AppModel?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // Otherwise a second window opens as a *tab* of the first, which is AppKit's default and is
        // wrong for this app twice over: ⌥-clicking a session in the menu bar asks for a window and got
        // a tab, and a tab bar full of macOS tabs sits directly above the tab bar of tmux windows,
        // which are the tabs this app is actually about.
        NSWindow.allowsAutomaticWindowTabbing = false

        // A packaged build gets its Dock icon from CFBundleIconFile, but `swift run` has no bundle to
        // read one from and comes up as a generic executable. Setting it by hand covers that case; in
        // the .app it just re-asserts the icon already on screen. `PackageResources` rather than
        // `Bundle.module`, which cannot fail without taking the process with it — see there.
        if let url = PackageResources.url(forResource: "tetmux", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }

        // P6.7, and only when a measurement asked: the window exists by now and has not drawn, which
        // is the one moment a probe can close the interval on the frame that puts it on screen.
        LaunchProbe.installIfRequested()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The menu bar extra (F4.30) is the point of staying resident.
        false
    }

    /// Hands `window-size` back before the process goes.
    ///
    /// tetmux sets `window-size manual` on each session it displays so that a torn-off macOS window
    /// can size its tmux window independently — a change to the *user's* session, which persists
    /// after tetmux is gone. `disconnectHost` puts it back and waits for tmux's own `%end` before
    /// hanging the channel up, but until now only a deliberate per-host disconnect reached it. ⌘Q,
    /// which is how a Mac application is normally closed, skipped all of it and left every attached
    /// session `manual` for the next plain `tmux attach` to find.
    ///
    /// `.terminateLater` because the work is a round trip per host and `applicationWillTerminate`
    /// cannot wait for one. The timeout is the point of the whole arrangement being here rather than
    /// in the model: a channel can accept a write and never answer, and a quit that hangs is worse
    /// than an option left set. `sendAndAwait` already bounds each command; this bounds the lot, so a
    /// host that is wedged at the transport layer cannot hold the app open either.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        // Synchronously, and before anything else: the debounced save may not have fired since the
        // last window was moved, and after this returns there may be no run loop left to fire it in.
        // ⌘Q is also the *usual* way this app is closed, since it deliberately outlives its windows.
        model.saveWorkspaceNow()
        Task { @MainActor in
            let cleanup = Task { await model.service.shutdown() }
            let deadline = Task { try? await Task.sleep(for: .seconds(3)) }
            // A race, not a wait-then-check: quitting must cost whatever the cleanup actually costs
            // — a few milliseconds against local tmux — and the deadline exists only for the channel
            // that never answers. Cancelling `cleanup` is not enough on its own to guarantee that,
            // since a task parked on a continuation does not resume on cancellation, so the reply is
            // sent by whichever of the two finishes first.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { _ = await cleanup.result }
                group.addTask { _ = await deadline.result }
                await group.next()
                group.cancelAll()
            }
            cleanup.cancel()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// The Dock icon's menu.
    ///
    /// One item, and it is the one the Dock cannot otherwise offer: with every window closed the app
    /// is still running — `applicationShouldTerminateAfterLastWindowClosed` above says so — and the
    /// Dock's own menu has nothing in it that brings a window back. Sessions are deliberately not
    /// listed here; that is the menu bar extra's job, and it can say what ⌥ would do, which a Dock
    /// menu cannot.
    /// The Dock menu, which is the app's only surface while it has no windows and is not frontmost.
    ///
    /// Rebuilt on every click rather than kept: AppKit asks for it each time, and the host list is
    /// live — a remote connected since the last look has to be in it.
    ///
    /// It used to offer New Window alone, and a window opened that way reconciles to the first host's
    /// *active* session and window — which is very often the window already on screen, so the item
    /// mostly produced a second view of what the user was already looking at. The two session items
    /// are the fix: they are the reason to reach for the Dock icon at all, and neither can be a plain
    /// "open a window" because control mode's `new-session` answers with no id — the window can only
    /// be opened once the topology says what it should show, which is what `RevealRequest` is for.
    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()

        let newWindow = NSMenuItem(
            title: ApplicationShortcut.newAppWindow.title,
            action: #selector(openNewAppWindow),
            keyEquivalent: ""
        )
        newWindow.target = self
        menu.addItem(newWindow)

        menu.addItem(.separator())

        let hosts = model?.hosts ?? []

        // No action rather than `isEnabled = false` when there is no local host to act on: the menu
        // auto-enables, so a manually cleared flag is overwritten at display time while an item with
        // no action is greyed out for us. (It cannot happen — `loadHosts` synthesises the local host
        // — but an item whose action creates a session on `nil` is not the way to say so.)
        let localId = hosts.first { $0.config.isLocal }?.id
        let local = NSMenuItem(
            title: "New Local Session",
            action: localId == nil ? nil : #selector(newSessionOnHost(_:)),
            keyEquivalent: ""
        )
        local.target = self
        local.representedObject = localId
        menu.addItem(local)

        let remotes = hosts.filter { !$0.config.isLocal }
        let remoteParent = NSMenuItem(title: "New Remote Session", action: nil, keyEquivalent: "")
        let remoteMenu = NSMenu()
        if remotes.isEmpty {
            // A disabled row rather than an empty submenu, which reads as broken.
            let empty = NSMenuItem(title: "No remote hosts", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            remoteMenu.addItem(empty)
        } else {
            for host in remotes {
                let item = NSMenuItem(
                    title: host.config.name,
                    action: #selector(newSessionOnHost(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = host.id
                remoteMenu.addItem(item)
            }
        }
        remoteParent.submenu = remoteMenu
        menu.addItem(remoteParent)

        return menu
    }

    @objc private func openNewAppWindow() {
        model?.openNewAppWindow()
    }

    /// One item for the local host and one per remote, distinguished by `representedObject`.
    ///
    /// A window of its own every time — `preferNewWindow` — because the Dock is reached from outside
    /// the app, so there is no "current window" the user meant to retarget, and often no window at
    /// all. A host that is not connected is connected first: `createSession` already branches to
    /// `connectHost` for that, which is the same path the sidebar's `+` takes.
    @objc private func newSessionOnHost(_ sender: NSMenuItem) {
        guard let hostId = sender.representedObject as? String else { return }
        model?.createSessionWithDefaultName(hostId: hostId, revealIn: nil, preferNewWindow: true)
    }
}

/// Scene identifiers. Explicit because windows are opened by id from the menu, from the sidebar, and
/// from the menu bar extra.
public enum RootScene {
    public static let mainWindowId = "tetmux.main"
}

struct RootView: View {
    @Bindable var model: AppModel

    /// This window's own selection, sheets, and §3.3 size-ownership identity. One per macOS window —
    /// see `WindowState` for why sharing it amounted to two separate bugs.
    @State private var state = WindowState()

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.openWindow) private var openWindow

    private var host: HostState? { state.selectedHost(in: model.hosts) }
    private var session: TmuxSession? { state.selectedSession(in: model.hosts) }
    private var window: TmuxWindow? { state.selectedWindow(in: model.hosts) }

    var body: some View {
        NavigationSplitView(columnVisibility: $state.sidebarVisibility) {
            SidebarView(model: model, state: state)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 380)
        } detail: {
            detail
                // On the detail column, not the split view: attached there, every item — the
                // spacer included — went into one leading cluster, and the attach button sat
                // beside the title instead of at the trailing edge. Checked against the running
                // app by reading the `NSToolbar`'s item frames.
                .toolbar {
                    sessionTitleItem
                    // AppKit's title used to take the free width; the drawn one does not.
                    #if compiler(>=6.2)
                    if #available(macOS 26, *) {
                        ToolbarSpacer(.flexible)
                    }
                    #endif
                    attachCommandItem
                }
        }
        .overlay {
            LauncherOverlay(isPresented: $state.isLauncherPresented, items: model.launcherItems(for: state))
        }
        // Item 9 needs to bring a *particular* window forward, which SwiftUI cannot do.
        .background(WindowAccessor {
            state.nsWindow = $0
            // `sessionTitleItem` draws the title instead, so it can be double-clicked.
            $0.titleVisibility = .hidden
            // `workspace.json` restores the windows; AppKit must not as well. A restart with "Reopen
            // windows when logging back in" — and every restart for a macOS update — relaunches the
            // app through loginwindow, and AppKit recreated every window of the last session before
            // `bootstrap` had read the file, while the workspace opened its own beside them. The
            // system's copy knows only frames, so it is the one to go: the relaunch still happens,
            // onto one window that the workspace fills and extends. Per window, because the scene's
            // `.restorationBehavior(.disabled)` is macOS 15 and `SceneBuilder` takes no
            // `#available`; `AppModel.adoptWorkspace` is the other half, for state saved before this.
            $0.isRestorable = false
        })
        .onAppear {
            // Handed over rather than claimed: the model has to be able to open a window when there
            // is none left to observe `requestedWindow`, and `openWindow` can only be read here.
            model.openAppWindow = { openWindow(id: RootScene.mainWindowId) }
            // Where this window was when the app last quit, if there is an entry left for it. Taken
            // before `registerWindow`, which is what asks for the *next* restored window — so the
            // queue is one shorter by the time that happens and the chain terminates.
            if let saved = model.consumeRestore() { state.beginRestore(saved) }
            // A window opened to show something specific starts there rather than on whatever the
            // reconciler would otherwise pick. Consumed once, so ⌘N's plain window is unaffected.
            if let seed = model.consumeSeed() { state.apply(seed) }
            model.registerWindow(state)
            state.reconcile(with: model.hosts)
            if controlActiveState == .key { model.focus(state) }
        }
        .onDisappear {
            model.unregisterWindow(state.id)
            state.liveResize.stopObserving()
        }
        // Every window publishes what it is showing when it takes focus, main windows included. There
        // is no privileged window for menu commands to fall back to any more, because with several
        // main windows open there is no longer a "the" main window.
        .onChange(of: controlActiveState) { _, active in
            if active == .key { model.focus(state) }
        }
        // Each window keeps its own place in the tree as the topology changes.
        .onChange(of: model.hosts) { _, hosts in
            state.reconcile(with: hosts)
            if controlActiveState == .key { model.activeScope = state.scope(in: hosts) }
        }
        // Collapsing the tree, moving the window, and resizing it are all workspace state that
        // nothing else observes — the frame is read out of the `NSWindow` at save time, so without a
        // nudge here it would only ever be recorded when something unrelated changed. The move and
        // resize notifications are AppKit's because SwiftUI publishes neither, and they are filtered
        // to this window: every open window is listening to the same two.
        .onChange(of: state.sidebarVisibility) { _, _ in model.scheduleWorkspaceSave() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMoveNotification)) { note in
            if (note.object as? NSWindow) === state.nsWindow { model.scheduleWorkspaceSave() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { note in
            if (note.object as? NSWindow) === state.nsWindow { model.scheduleWorkspaceSave() }
        }
        .onChange(of: state.focusedPaneId) { _, _ in
            if controlActiveState == .key { model.activeScope = state.scope(in: model.hosts) }
        }
        // The model can ask for a window but cannot open one, so whichever window sees the request
        // first performs it. Every open window observes this, hence the claim rather than a plain nil
        // check on the delivered value — otherwise one request opens one window per window.
        .onChange(of: model.requestedWindow) { _, _ in
            if model.claimWindowRequest() { openWindow(id: RootScene.mainWindowId) }
        }
        .sheet(item: $state.hostDraft) { draft in
            HostEditorView(
                draft: draft,
                automaticColor: { model.automaticHostColor(for: $0) },
                onSave: { model.saveHost($0, password: $1, savePassword: $2, in: state) },
                onCancel: { state.hostDraft = nil }
            )
        }
        // Host-level and unrequested, so exactly one window presents it. Bound to a constant nil in
        // the others: an ssh prompt shown in four windows is a password typed four times.
        .sheet(item: model.presentsHostLevelSheets(state.id) ? $model.pendingAuthentication : .constant(nil)) { pending in
            AuthenticationSheet(
                pending: pending,
                onSubmit: { model.submitAuthentication(secret: $0, saveInKeychain: $1) },
                onCancel: { model.cancelAuthentication() }
            )
        }
        .sheet(item: $state.pendingClose) { pending in
            DestructiveActionModal(
                title: "Close Tab",
                targetName: pending.windowName,
                paneCount: pending.paneCount,
                runningCommands: pending.runningCommands,
                subject: .window,
                // Read from the model rather than captured into `pending`, so the `list-clients` the
                // request sent on its way up lands in the sheet that is already on screen.
                otherClients: model.otherClients(hostId: pending.hostId, sessionId: pending.sessionId),
                clientsAreKnown: model.knowsAttachedClients(hostId: pending.hostId),
                onConfirm: { model.confirmCloseWindow(in: state) },
                onCancel: { state.pendingClose = nil }
            )
        }
        .sheet(item: $state.pendingRename) { pending in
            RenameSheet(
                pending: pending,
                onCommit: { model.commit(pending, to: $0); state.pendingRename = nil },
                onCancel: { state.pendingRename = nil }
            )
        }
        .sheet(item: $state.pendingCopyModeSearch) { pending in
            CopyModeSearchSheet(
                onCommit: { model.commit(pending, needle: $0); state.pendingCopyModeSearch = nil },
                onCancel: { state.pendingCopyModeSearch = nil }
            )
        }
        // Item 3 — killing a session ends everything in it, so it always asks.
        .sheet(item: $state.pendingKillSession) { pending in
            DestructiveActionModal(
                title: "Kill Session",
                targetName: pending.sessionName,
                paneCount: pending.windowCount,
                runningCommands: pending.runningCommands,
                subject: .session,
                otherClients: model.otherClients(hostId: pending.hostId, sessionId: pending.sessionId),
                clientsAreKnown: model.knowsAttachedClients(hostId: pending.hostId),
                onConfirm: { model.confirmKillSession(in: state) },
                onCancel: { state.pendingKillSession = nil }
            )
        }
        // The tmux session is what this window is *of*, so it is what the title bar says. The host is
        // the subtitle rather than part of the title: two hosts can each have a `work` session, and the
        // distinction only matters when it does.
        .navigationTitle(session?.name ?? "tetmux")
        .navigationSubtitle(host?.config.name ?? "")
    }

    /// The title bar's text, drawn here rather than by AppKit so that it can be double-clicked.
    ///
    /// The tab strip renames a tab on double-click, and the session wants the same thing — with the
    /// sidebar collapsed it is otherwise reachable only from the menu bar. AppKit's own title takes
    /// no clicks of ours: a double-click on it is the window's zoom, and `.toolbarTitleMenu` draws
    /// nothing in a window that is not a document's (checked against the running app). So
    /// `WindowAccessor` hides the system title and this takes its place, at the leading edge where
    /// it was. `.navigationTitle` stays set regardless — it is still what the Window menu, Mission
    /// Control and VoiceOver read.
    @ToolbarContentBuilder
    private var sessionTitleItem: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            // Liquid Glass puts a capsule behind every toolbar item, and a title is not a control.
            ToolbarItem(placement: .automatic) { sessionTitle }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .automatic) { sessionTitle }
        }
        #else
        ToolbarItem(placement: .automatic) { sessionTitle }
        #endif
    }

    private var sessionTitle: some View {
        SessionTitle(host: host, hostColor: host.flatMap { model.hostColor($0.id) }, session: session) {
            guard let host, let session else { return }
            // This window's own ids rather than `activeScope`'s: the click happened here, and the
            // menus may last have heard from another window.
            model.requestRenameSession(in: state, hostId: host.id, sessionId: session.id)
        }
    }

    /// The window's copy of the tree's Copy Attach Command, next to the title that names the session
    /// it acts on.
    ///
    /// The title bar is where this window says which session it is showing, so it is where the
    /// command reaching that session from a shell belongs — and it is the one action here that is
    /// about leaving this application, which no context menu in a collapsed tree can offer.
    ///
    /// The button is a separate view, and that is load-bearing: it reads the modifier monitor, and
    /// SwiftUI re-evaluates whichever body reads one. See `AttachCommandButton`.
    @ToolbarContentBuilder
    private var attachCommandItem: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            AttachCommandButton(model: model, host: host, session: session)
        }
    }

    /// F4.38 — the band under the toolbar for a coloured host, over whatever the detail is showing:
    /// the panes, §4.6's passthrough, or the placeholder. It says which machine this window is on,
    /// which is as true before a session is open as after.
    ///
    /// In the layout, not overlaid, so it takes three points from the panes rather than covering the
    /// tab strip. The panes then ask tmux for a grid that fits, by the same path a banner appearing
    /// takes (§3.3); a colour changing to or from none is a resize like any other.
    private var detail: some View {
        VStack(spacing: 0) {
            if let host, let color = model.hostColor(host.id) {
                HostLine(color: color)
            }
            detailContent
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        // §4.6 first, because a passthrough host deliberately has no sessions and would otherwise
        // fall through to the placeholder — which would offer to connect a host that is connected.
        if let host, host.passthrough != nil {
            PassthroughView(
                host: host,
                theme: model.theme,
                service: model.service,
                onStart: { model.startPassthrough(host.id) },
                onTryControlMode: { model.tryControlMode(host.id) }
            )
        } else if let host, let session, let window {
            VStack(spacing: 0) {
                // The panes stay on screen when a channel dies — they hold real scrollback and the
                // window list is still meaningful — so this is the only place the user is told the
                // terminal in front of them is frozen, and the only reconnect they can reach
                // without knowing the sidebar dot is clickable.
                ConnectionBanner(state: host.connectionState) { model.reconnect(host.id) }
                CommandFailureBanner(failure: host.lastCommandFailure) {
                    model.dismissCommandFailure(host.id)
                }
                // Only the attached session receives `%output`, and there is one channel per host, so
                // a second window showing a *different* session of the same host is looking at a
                // snapshot. That used to be impossible to reach in a main window and so lived only in
                // the torn-off one; with several main windows it is an ordinary situation, and panes
                // that quietly stop moving are the worst way to discover it.
                NotAttachedBanner(host: host, session: session)
                WindowTabBar(model: model, state: state, session: session)
                Divider()
                // Every window of the session is built, and the ones that are not selected are hidden
                // rather than omitted.
                //
                // Building only the selected one tore down its `TerminalView`s on every tab switch,
                // and with them the entire local scrollback — the return trip replays `capture-pane`,
                // whose payload begins `ESC[H ESC[2J ESC[3J`: screen *and* scrollback, capped at the
                // capture budget. So "scroll up to see what that build printed" worked until you
                // looked at another tab, which is when you would want it.
                //
                // Hidden with `opacity`, never with `if`: a ZStack hands every child the same frame,
                // so a background tab keeps measuring the size it would really have and keeps asking
                // tmux for that grid. Dropping it from the tree instead would resize its tmux window
                // to nothing and reflow everything running in it.
                ZStack {
                    ForEach(session.windows) { candidate in
                        terminalContainer(
                            host: host, window: candidate, state: state,
                            isSelectedTab: candidate.id == window.id
                        )
                            .opacity(candidate.id == window.id ? 1 : 0)
                            .allowsHitTesting(candidate.id == window.id)
                            // Keeps AppKit from moving focus into a pane nobody can see.
                            .accessibilityHidden(candidate.id != window.id)
                            .id(candidate.id)
                    }
                }
                Divider()
                StatusBarView(
                    host: host, session: session, window: window,
                    focusedPaneId: state.focusedPaneId,
                    model: model,
                    literalEscapeArmed: model.literalEscapeArmed
                )
            }
        } else if let host {
            HostPlaceholderView(
                host: host,
                endedSessionName: state.recreatableSessionName(in: host),
                onConnect: { model.reconnect(host.id) },
                // Two ways to put a session back, and which one applies is a question about the
                // *host*, not about the name. A session that ended under a host that is still
                // connected is an ordinary `new-session` down the channel that is already open;
                // `recreateEndedSession` would connect, which is right only when the whole server
                // went away. Sending the live case through it is idempotence-guarded into doing
                // nothing at all.
                onRecreate: {
                    if state.sessionEndedWhileHostLives(in: host),
                       let name = state.recreatableSessionName(in: host) {
                        model.createSession(hostId: host.id, name: name, revealIn: state)
                    } else {
                        model.recreateEndedSession(host.id)
                    }
                },
                // The same path the sidebar's New Session takes, which already copes with either:
                // on a live host it is a `new-session`, and on a dead one it connects with
                // `new-session -A -s <fresh name>`.
                onNewSession: {
                    model.createSessionWithDefaultName(hostId: host.id, revealIn: state)
                }
            )
        } else {
            EmptyStateView { model.presentNewHost(in: state) }
        }
    }

    private func terminalContainer(
        host: HostState, window: TmuxWindow, state: WindowState, isSelectedTab: Bool
    ) -> some View {
        TerminalContainerView(
            hostId: host.id,
            window: window,
            theme: model.theme,
            service: model.service,
            focusedPaneId: $state.focusedPaneId,
            owner: state.id,
            // §3.3 — a client has exactly one size, so exactly one window may drive it. The
            // per-*window* size is owned per tmux window by `windowSizeOwners`; this is the
            // client-wide fallback that matters below tmux 2.9, where it is the only sizing
            // mechanism there is. Two windows driving it trade `%layout-change`es forever.
            // Keyed on the last-focused window rather than on `controlActiveState`, which is
            // false for every window when the app itself is not frontmost — that would leave
            // the client size with no owner at all.
            //
            // Below 2.9 that also has to mean the *selected* tab and not merely the focused macOS
            // window, now that every tab is built: the hidden ones are real views with real frames,
            // and letting them drive the one client size would put the last one laid out in charge.
            drivesClientSize: model.activeWindowState?.id == state.id
                && state.selectedWindowId == window.id,
            // Gates first responder: a hidden tab's panes are real views and would otherwise keep
            // the keyboard after a switch.
            isSelectedTab: isSelectedTab,
            // T5.6 — the host's own opt-in, denied unless someone said otherwise for this host.
            allowsRemoteClipboardWrite: host.config.allowRemoteClipboardWrite,
            // R3.7 — this macOS window's, so a drag on another window's edge silences nothing here.
            liveResize: state.liveResize,
            newTabInput: state.newTabInput
        )
    }
}

/// The session's name and its host, in the place and type of AppKit's title and subtitle, renamed
/// on double-click like a tab. See `RootView.sessionTitleItem`.
private struct SessionTitle: View {
    let host: HostState?
    /// F4.38 — set for a remote host, which then shows its name as a chip in this colour.
    let hostColor: HostColor?
    let session: TmuxSession?
    let rename: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: hostColor == nil ? 0 : 2) {
            Text(session?.name ?? "tetmux")
                .font(.headline)
            if let host {
                if let hostColor {
                    HostChip(name: host.config.name, color: hostColor)
                } else {
                    Text(host.config.name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .lineLimit(1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if session != nil { rename() } }
        .contextMenu {
            if session != nil {
                Button("Rename Session…", action: rename)
            }
        }
        .help(session != nil ? "Double-click to rename the session" : "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The toolbar's Copy Attach Command (F4.36) — a leaf view, so the modifier monitor invalidates
/// this button alone.
///
/// `ModifierKeyMonitor` publishes on every ⌘ or ⌥ transition anywhere in the app, and SwiftUI
/// re-evaluates whichever body read it. Read from `RootView`'s toolbar, that was the whole window —
/// the split view, the sheets and the pane tree, twice per keyboard chord, in every open window —
/// with nothing on screen to show for it, since diffing spares the `NSView`s. The F4.29 rule
/// again: a value that changes this often wants exactly one reader, and `RoundTripIndicator` is
/// the shape.
private struct AttachCommandButton: View {
    let model: AppModel
    let host: HostState?
    let session: TmuxSession?

    /// ⌥, which takes the ssh half off the command this copies. Held so the *glyph* can arm while
    /// it is down — the one part of this control that verifiably redraws mid-hover. It used to
    /// drive the tooltip's text instead, which read correctly and displayed wrongly: verified
    /// against the running app 2026-08-11, an AppKit tooltip samples `.help` when it appears and
    /// never again, so following the tooltip's own "hold ⌥" hint left the ssh line on screen while
    /// the click copied the short one — for the whole hover, not the one frame the monitor
    /// convention budgets for. The tooltip now states both lines up front (see `help` below), so
    /// there is nothing for a stale tooltip to be wrong about.
    @State private var modifiers = ModifierKeyMonitor()

    /// The copy acknowledgement — the exact string the last click put on the pasteboard — and the
    /// task that withdraws it. The string rather than a flag, because re-deriving the line at
    /// display time reads the monitor: ⌥ released between click and hover would caption the tick
    /// with a line that was never copied. Per window, like every other piece of state a window can
    /// be in on its own.
    @State private var copiedCommand: String?
    @State private var copyConfirmation: Task<Void, Never>?

    var body: some View {
        Button {
            guard let host, let session else { return }
            let fromShellOnHost = OptionKey.isHeld
            guard let copied = model.attachCommand(
                hostId: host.id, sessionName: session.name, fromShellOnHost: fromShellOnHost
            ) else { return }
            model.copyAttachCommand(
                hostId: host.id, sessionName: session.name, fromShellOnHost: fromShellOnHost
            )
            copyConfirmation?.cancel()
            copyConfirmation = Task {
                copiedCommand = copied
                try? await Task.sleep(for: .seconds(1.6))
                // The cancelled task still gets here — `try?` swallows the `CancellationError`
                // — and would clear the tick the *new* one has just set, which is the exact
                // early withdrawal cancelling was meant to prevent.
                guard !Task.isCancelled else { return }
                copiedCommand = nil
            }
        } label: {
            // A copy that says nothing is indistinguishable from a click that missed, and this one
            // has no visible result anywhere: the clipboard is not on screen. So the glyph becomes
            // a tick for a moment — and fills while ⌥ is held, where ⌥ changes the answer, which
            // is the surface's only live acknowledgement that the modifier registered: the button
            // redraws mid-hover and the tooltip beside it does not.
            Image(systemName: glyph)
        }
        .help(help)
        .disabled(fullCommand == nil)
        .accessibilityLabel(
            modifiers.isOptionHeld && commandChangesWithModifier
                ? "Copy attach command without ssh" : "Copy attach command"
        )
    }

    private var glyph: String {
        if copiedCommand != nil { return "checkmark" }
        return modifiers.isOptionHeld && commandChangesWithModifier ? "terminal.fill" : "terminal"
    }

    /// The command itself, because the point of copying it is to run it somewhere else and the
    /// tooltip is the only chance to see what is being copied before it replaces the clipboard.
    /// It names *both* lines where ⌥ would change the answer, and deliberately does not read the
    /// monitor: an AppKit tooltip already on screen keeps the string it appeared with (verified
    /// 2026-08-11), so a text that switched with ⌥ was a promise the display could not keep. A
    /// sentence that is true in either modifier state has nothing to go stale. The ⌥ half is
    /// offered only where it would change the line — on a local host the two are the same, and a
    /// modifier advertised where it does nothing is one nobody trusts anywhere. The tick's caption
    /// is the snapshot of what was copied, never re-derived: ⌥ may have changed since the click,
    /// and the confirmation reports the past, which no monitor can answer for.
    private var help: String {
        if let copiedCommand { return "Copied: \(copiedCommand)" }
        guard let fullCommand else { return "Copy attach command" }
        guard let hostLocalCommand else { return "Copy attach command: \(fullCommand)" }
        return "Copy attach command: \(fullCommand)\n⌥-click copies it for a shell already on the host: \(hostLocalCommand)"
    }

    /// The line an unmodified click copies, and the one ⌥ shortens it to — the second only where
    /// the two differ, which is the same gate the hint and the accessibility label ask.
    private var fullCommand: String? {
        guard let host, let session else { return nil }
        return model.attachCommand(hostId: host.id, sessionName: session.name)
    }

    private var hostLocalCommand: String? {
        guard commandChangesWithModifier, let host, let session else { return nil }
        return model.attachCommand(
            hostId: host.id, sessionName: session.name, fromShellOnHost: true
        )
    }

    /// The shared F4.36 gate, by this button's host — asked by the tooltip, the glyph and the
    /// accessibility label alike, so the three cannot drift about where ⌥ does something.
    private var commandChangesWithModifier: Bool {
        host.map { model.attachCommandDependsOnShellLocation(hostId: $0.id) } == true
    }
}

/// F4.6 — one application tab per tmux window.
struct WindowTabBar: View {
    @Bindable var model: AppModel
    let state: WindowState
    let session: TmuxSession
    @Environment(\.openWindow) private var openWindow
    /// §7 — Reduce Motion is a system preference about vestibular comfort, not a style choice, so
    /// the movement is dropped and the outcome kept: the tab still ends up on screen.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The tab currently being dragged, shared by the strip rather than held per tab.
    ///
    /// A drop's insertion point is on one side of the target or the other depending on which way the
    /// drag is travelling, and `isTargeted` says only *that* something is over the tab, never what.
    /// Without this the indicator would be drawn on the leading edge always and would be wrong for
    /// every rightward drag — an insertion marker that lies is worse than none.
    @State private var draggingWindowId: String?

    var body: some View {
        HStack(spacing: 0) {
            // The selected tab has to be brought into view, because the selection moves from places
            // that are nowhere near the tab strip — the launcher, the sidebar, ⇧⌘], the reveal after
            // creating a window. With a dozen tmux windows the strip scrolls, and a plain `ScrollView`
            // left the newly selected one off-screen with nothing to say it had moved.
            ScrollViewReader { scroller in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(session.windows) { window in
                            tab(window).id(window.id)
                        }
                    // Inside the scroller and after the last tab, not pinned to the far right: the
                    // button means "another one of these", and it only reads that way when it sits
                    // where the next tab would appear.
                        Button { model.newWindow() } label: {
                            Image(systemName: "plus").font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .padding(.leading, 2)
                        .help("New Tab (⌘T)")
                        .accessibilityLabel("New Tab")
                    }
                    .padding(.horizontal, 6)
                }
                .onChange(of: state.selectedWindowId) { _, selected in
                    guard let selected else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        scroller.scrollTo(selected, anchor: .center)
                    }
                }
            }

            Divider().frame(height: 18)

            // What is left here acts on the *pane*, not on the tab strip. Closing a window moved onto
            // the tabs themselves, where the thing being closed is the thing under the pointer.
            Group {
                Button { model.split(leftRight: true) } label: { Image(systemName: "rectangle.split.2x1") }
                    .help("Split right (⌘D)")
                Button { model.split(leftRight: false) } label: { Image(systemName: "rectangle.split.1x2") }
                    .help("Split down (⇧⌘D)")
                // Item 12 — the same thing the context menu offers, where the split buttons are.
                Button {
                    model.showSession(
                        hostId: state.selectedHostId ?? "",
                        sessionId: session.id,
                        // The window in front, not the session's first: "open this in a new window"
                        // means *this*, and landing on some other window of the same session is a
                        // different request nobody made.
                        windowId: state.selectedWindowId,
                        collapseSidebar: true,
                        preferNewWindow: true
                    )
                } label: {
                    Image(systemName: "macwindow.badge.plus")
                }
                .help("Open this session in a new window")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 4)
        }
        .padding(.vertical, 5)
        .background(.bar)
    }

    private func tab(_ window: TmuxWindow) -> some View {
        WindowTab(
            model: model,
            state: state,
            session: session,
            window: window,
            isSelected: window.id == state.selectedWindowId,
            draggingWindowId: $draggingWindowId,
            openWindow: openWindow
        )
    }
}

/// One tab in the strip.
///
/// Its own view rather than a function on `WindowTabBar` because it needs hover state, and hover state
/// on the bar would be one value shared by every tab.
private struct WindowTab: View {
    @Bindable var model: AppModel
    let state: WindowState
    let session: TmuxSession
    let window: TmuxWindow
    let isSelected: Bool
    @Binding var draggingWindowId: String?
    let openWindow: OpenWindowAction

    @State private var isHovering = false
    /// Whether a dragged tab is currently over this one, which is the only thing that says where it
    /// would land — a tab strip has no gaps to open up the way a list does.
    @State private var isDropTarget = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    /// ⌥ skips the close confirmation here for the same reason it does in the tree — this is the same
    /// action on the same window, and a modifier that worked in one of the two places would read as a
    /// bug in the other.
    @State private var modifiers = ModifierKeyMonitor()

    private func select() {
        model.select(in: state, host: state.selectedHostId ?? "", session: session.id, window: window.id)
    }

    /// F4.9 — the sessions this window is in, which decides what closing the tab does.
    private var linkedSessions: [TmuxSession] {
        guard let hostId = state.selectedHostId else { return [] }
        return model.linkedSessions(hostId: hostId, windowId: window.id)
    }

    /// The tab's own tooltip, which is where a linked window says where else it lives — the badge
    /// beside the name can only count them, and on a tab there is no second row to point at.
    private var tabHelp: String {
        let base = "\(window.displayLabel), \(window.paneCount) panes"
        let others = linkedSessions.filter { $0.id != session.id }.map(\.name)
        guard !others.isEmpty else { return base }
        let named = others.count > 1
            ? others.dropLast().joined(separator: ", ") + " and " + (others.last ?? "")
            : (others.first ?? "")
        return "\(base) — also in \(named)"
    }

    /// What the ✕ will do, in words. See `AppModel.closeDescription`.
    private var closeHelp: String {
        guard let hostId = state.selectedHostId else { return "Close \(window.name)" }
        let sentence = model.closeDescription(
            hostId: hostId, windowId: window.id, in: session.id, windowName: window.name
        )
        return modifiers.isOptionHeld ? "\(sentence), without asking" : sentence
    }

    /// §7 — the ⌥ state has to be readable without hue, and only when the user has asked for that.
    private var saysArmedWithoutColour: Bool {
        modifiers.isOptionHeld && differentiateWithoutColor
    }

    /// Which side of this tab a drop would insert on — the side the drag came from, which is where
    /// the gap in the strip conceptually is. Matches `TabOrder.dropDestination`'s rule, so the marker
    /// and the command agree.
    private var dropIndicatorEdge: Alignment {
        guard let dragged = draggingWindowId,
              let from = session.windows.firstIndex(where: { $0.id == dragged }),
              let onto = session.windows.firstIndex(where: { $0.id == window.id }) else { return .leading }
        return from < onto ? .trailing : .leading
    }

    /// The window's label, with the focused pane's part in medium.
    ///
    /// A split window is labelled by what is running in *every* pane — `zsh · vim · tail` — which says
    /// what the window holds but not which of them the keyboard is pointing at. Weight rather than
    /// colour: the tab strip already spends colour on selection and on the activity dot, and a third
    /// colour there would be one signal too many. Medium is also the smallest step that survives the
    /// tab's size, where a colour shift would not.
    ///
    /// One `Text` built by concatenation rather than an `HStack` of several, so the label truncates as
    /// a single run — an HStack would shrink the parts independently and put an ellipsis in the middle
    /// of each.
    private var title: Text {
        guard let segments = window.displayLabelSegments, segments.count > 1 else {
            return Text(window.displayLabel)
        }
        // For the tab in front, the pane the user is actually typing into; for the others, the pane
        // tmux considers current, which is where typing would go if the tab were selected.
        let focused = isSelected
            ? (state.focusedPaneId ?? window.activePaneId)
            : window.activePaneId

        return segments.enumerated().reduce(Text("")) { partial, entry in
            let (index, segment) = entry
            let separator = index > 0 ? Text(TmuxWindow.labelSeparator) : Text("")
            let piece = segment.paneId == focused
                ? Text(segment.text).fontWeight(.medium)
                : Text(segment.text)
            return partial + separator + piece
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Button(action: select) {
                HStack(spacing: 5) {
                    if window.hasActivity && !isSelected {
                        Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                    }
                    // The same text the sidebar shows. A tab and its row naming the window
                    // differently is the sort of thing that makes a tree feel unrelated to its content.
                    title.lineLimit(1).truncationMode(.tail)
                    if window.paneCount > 1 {
                        Text("\(window.paneCount)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    // The same marker the tree carries. Here it is the *whole* visible answer rather
                    // than half of one: the strip shows a single session's windows, so there is no
                    // second tab it could point at — which is why the glyph comes with a count and
                    // the tooltip below names the sessions.
                    LinkedWindowBadge(sessionCount: linkedSessions.count)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Double-click to rename, as a tab bar is expected to. `simultaneousGesture` rather than
            // `onTapGesture`, so the button's own click handling is not replaced — the first click
            // still selects the tab, which is what makes renaming the tab you just double-clicked
            // correct.
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                model.requestRenameWindow(in: state, hostId: state.selectedHostId, windowId: window.id)
            })

            // Selecting first is what makes this close *this* tab: every command acts on the active
            // scope, and the pointer being over a tab is not something the scope knows about.
            Button {
                select()
                model.requestCloseWindow(in: state, skippingConfirmation: OptionKey.isHeld)
            } label: {
                Image(systemName: "xmark")
                    // §7 — with `differentiateWithoutColor` on, red is the only thing saying this
                    // click will not stop to ask. Weight *and* a chip, the same pairing the sidebar's
                    // armed row button uses: the weight alone was measured there and does not read.
                    .font(.system(size: 8, weight: saysArmedWithoutColour ? .black : .bold))
                    .frame(width: 13, height: 13)
                    .background(
                        Circle().fill(saysArmedWithoutColour ? Color.primary.opacity(0.30) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(modifiers.isOptionHeld ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
            // Always laid out, only sometimes visible: hiding it outright would resize the tab under
            // the pointer on hover, and the strip would shuffle as the mouse crossed it.
            .opacity(isHovering || isSelected ? 1 : 0)
            .help(closeHelp)
            .accessibilityLabel(closeHelp)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? ContrastPolicy.selectionFill(contrast) : Color.clear)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(ContrastPolicy.selectionBorder(contrast), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        // Where a dragged tab would land. A rule between two tabs rather than a fill on one, because
        // the answer *is* a position between two tabs — highlighting the target would say "onto this
        // one", which is not what dropping does — and on the side the drag is coming from.
        .overlay(alignment: dropIndicatorEdge) {
            if isDropTarget, draggingWindowId != nil, draggingWindowId != window.id {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 2)
                    .allowsHitTesting(false)
            }
        }
        .onHover { isHovering = $0 }
        // Plain text rather than a declared UTType: an exported type needs an Info.plist to be
        // declared in, and `swift run` has no bundle. Every drop is checked against this session's
        // own window ids below, so a stray text drag from another application matches nothing and is
        // refused — which is the same protection a private type would have given.
        .onDrag {
            draggingWindowId = window.id
            return NSItemProvider(object: window.id as NSString)
        }
        .onDrop(of: [.text], isTargeted: $isDropTarget) { providers in
            defer { draggingWindowId = nil }
            guard let provider = providers.first, let hostId = state.selectedHostId else { return false }
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let dragged = object as? String else { return }
                Task { @MainActor in
                    // The id has to name a window of *this* session. A tab dragged from another
                    // window of the app is a different gesture (it would be a move between sessions,
                    // which is the menu below), and anything else is not ours at all.
                    guard session.windows.contains(where: { $0.id == dragged }) else { return }
                    model.moveWindow(
                        hostId: hostId, sessionId: session.id, dragged: dragged, onto: window.id
                    )
                }
            }
            return true
        }
        .help(tabHelp)
        .accessibilityLabel(tabHelp)
        .contextMenu {
            Button("Rename Tab…") {
                model.requestRenameWindow(in: state, hostId: state.selectedHostId, windowId: window.id)
            }
            Button("Open in New Window") {
                guard let hostId = state.selectedHostId else { return }
                model.showSession(
                    hostId: hostId, sessionId: session.id, windowId: window.id,
                    collapseSidebar: true, preferNewWindow: true
                )
            }
            WindowSessionMenus(
                model: model,
                hostId: state.selectedHostId,
                sessionId: session.id,
                windowId: window.id,
                revealIn: state
            )
            Divider()
            Button("Close Tab…", role: .destructive) {
                select()
                model.requestCloseWindow(in: state)
            }
        }
    }
}

/// "Move to Session" and "Link to Session", which are the same two items wherever a window is
/// listed — the tab strip and the sidebar's window row.
///
/// Both are non-destructive and neither has a keyboard route, so they live in the context menu with
/// the other things done *to* a window. **Link** is absent when the host has only the one session:
/// a submenu whose only content is "no other sessions" is a worse answer than not offering it, and
/// there is nothing to link to. **Move** is always there, because its first item makes the session
/// it moves into.
struct WindowSessionMenus: View {
    @Bindable var model: AppModel
    let hostId: String?
    let sessionId: String
    let windowId: String
    /// The window this menu was opened in, for the one item that has something to show afterwards.
    /// Named rather than inferred from focus, like every other item here that acts on a window.
    var revealIn: WindowState?

    var body: some View {
        let others = hostId.map { model.otherSessions(hostId: $0, excluding: sessionId) } ?? []
        // F4.31 — per window, because that is the only scope at which activity means anything: every
        // window would be constant noise, and the one running the long job is the whole point. Here
        // rather than in either menu separately, so the tab and the tree cannot drift apart about
        // what a window can be asked to do.
        if let hostId {
            Divider()
            Toggle(
                "Notify on Activity",
                isOn: Binding(
                    get: { model.isWatching(hostId: hostId, windowId: windowId) },
                    set: { _ in model.toggleWatch(hostId: hostId, windowId: windowId) }
                )
            )
            .help("Post a notification when this tab prints while tetmux is in the background.")
        }
        if let hostId {
            Divider()
            // Offered whether or not the host has another session, unlike Link below: a new one is
            // always somewhere to go, and a host with a single session is exactly where wanting a
            // second is most likely. First in the menu because it is the item that needs no reading —
            // the rest are names to pick between.
            Menu("Move to Session") {
                Button("New Session") {
                    model.moveWindowToNewSession(
                        hostId: hostId, windowId: windowId, from: sessionId, revealIn: revealIn
                    )
                }
                if !others.isEmpty { Divider() }
                ForEach(others) { target in
                    Button(target.name) {
                        model.moveWindowToSession(
                            hostId: hostId, windowId: windowId, from: sessionId, to: target.id
                        )
                    }
                }
            }
        }
        if let hostId, !others.isEmpty {
            Menu("Link to Session") {
                ForEach(others) { target in
                    Button(target.name) {
                        model.linkWindowToSession(hostId: hostId, windowId: windowId, to: target.id)
                    }
                }
            }
        }
    }
}

/// Shown above the tab bar whenever the channel behind the visible panes is not healthy.
///
/// Automatic recovery is best-effort: ssh takes its keepalive interval to notice a dead link, and
/// the backoff gives up after eight attempts (F4.14). The button is the guaranteed path — the user
/// knows they are back on the right network long before we can infer it.
struct ConnectionBanner: View {
    let state: ConnectionState
    let onReconnect: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if let message {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if case .connecting = state {
                        ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    // §7 — whatever ssh or tmux said, verbatim, not a paraphrase of it.
                    Text(message)
                        .font(.caption)
                        .lineLimit(2)
                        .textSelection(.enabled)

                    Spacer(minLength: 8)

                    if showsButton {
                        Button("Reconnect", action: onReconnect)
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ContrastPolicy.bannerFill(contrast, .orange))
                Divider()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Connection \(state.accessibilityDescription)")
        }
    }

    private var message: String? {
        switch state {
        case .connected:
            return nil
        case .connecting:
            return "Connecting…"
        case .disconnected:
            return "Disconnected — the panes below are a snapshot and are not live."
        case .reconnecting(let attempt, let seconds):
            return "Connection lost. Reconnecting (attempt \(attempt), retrying in \(Int(seconds))s)…"
        case .degraded(let reason):
            return reason
        case .failed(let reason):
            return reason
        }
    }

    /// Nothing to offer while a connect is already in flight.
    private var showsButton: Bool {
        if case .connecting = state { return false }
        return true
    }
}

/// Says that this session's panes are a photograph, on the rare occasions that is still true.
///
/// Every session on screen gets a client of its own now, so the ordinary reasons this used to appear
/// — a second window on a second session, or the moment between picking a session and tmux answering
/// `switch-client` — are gone. `liveSessionIds` counts a channel that is still connecting as live
/// precisely so the second case cannot flash a banner and withdraw it.
///
/// What is left is the honest case: tmux refused the attach, or the client for this session died and
/// the host is still up. Stating it is all this does; the next reconcile is already trying again, so
/// a button here would offer an action that is running.
struct NotAttachedBanner: View {
    let host: HostState
    let session: TmuxSession
    @Environment(\.colorSchemeContrast) private var contrast

    /// `session_attached` counts every client of the server, including terminals elsewhere on the
    /// machine that have nothing to do with this app, so what *tetmux* is attached to is the only
    /// trustworthy signal.
    private var isLive: Bool { host.isLive(session.id) }

    var body: some View {
        // Only while the host itself is up. A host that is reconnecting has its own banner saying so,
        // and two of them stacked would describe one problem twice.
        if !isLive, host.connectionState.isActive {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("Not attached — these panes are a snapshot. tetmux has no tmux client on this session.")
                        .font(.caption)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ContrastPolicy.bannerFill(contrast, .orange))
                Divider()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Not attached. These panes are a snapshot.")
        }
    }
}

/// §7 — a command the user asked for that tmux refused, in tmux's own words.
///
/// Separate from `ConnectionBanner` because it says something different: the channel is fine, and one
/// command did not happen. Folding the two together would either hide a refusal behind a healthy
/// connection or make a failed rename look like a connection problem.
struct CommandFailureBanner: View {
    let failure: CommandFailure?
    let onDismiss: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if let failure {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)

                    // "Rename window failed: duplicate session: work". The action is ours; everything
                    // after the colon is tmux's, unedited — it names the thing it could not find.
                    Text("\(failure.action) failed: ") .fontWeight(.medium)
                        + Text(failure.message)

                    Spacer(minLength: 8)

                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .accessibilityLabel("Dismiss")
                }
                .font(.caption)
                .lineLimit(3)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ContrastPolicy.bannerFill(contrast, .red))
                Divider()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(failure.action) failed. \(failure.message)")
        }
    }
}

struct HostPlaceholderView: View {
    let host: HostState
    /// F4.15's second half — the session this window was in, if it *ended* rather than went out of
    /// reach. `nil` is the ordinary disconnected case, which is a different sentence and one button.
    let endedSessionName: String?
    let onConnect: () -> Void
    let onRecreate: () -> Void
    let onNewSession: () -> Void

    /// Which of the two offers has the keyboard. Starts on New Session (`defaultFocus` below).
    private enum EndedSessionChoice: Hashable { case recreate, newSession }
    @FocusState private var focus: EndedSessionChoice?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: host.config.isLocal ? "laptopcomputer" : "server.rack")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(host.config.name).font(.title2).fontWeight(.semibold)

            switch host.connectionState {
            case .connecting:
                ProgressView("Connecting…").controlSize(.small)
            case .reconnecting(let attempt, let seconds):
                ProgressView("Reconnecting (attempt \(attempt), retrying in \(Int(seconds))s)…")
                    .controlSize(.small)
            case .failed(let reason), .degraded(let reason):
                // §7 — show what ssh or tmux actually said, not a paraphrase.
                ScrollView {
                    Text(reason)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: 560, maxHeight: 160)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                Button("Retry", action: onConnect).buttonStyle(.borderedProminent)
            case .connected:
                // A connected host with nothing to show is usually a server with no sessions — but
                // it is also every window whose *own* session ended while the host carried on,
                // which is what closing the last tab of a session does. The offer belongs to both;
                // the only difference is whether a name is remembered.
                if endedSessionName != nil {
                    endedSessionOffer
                } else {
                    Text("Connected — no sessions yet.").foregroundStyle(.secondary)
                }
            case .disconnected:
                // "The session you were in ended" and "you are not connected to this host" are the
                // same `ConnectionState` and completely different news. Said plainly, with the name,
                // because the name is the only thing left of it — and because the button beside it
                // is the one place recreating a session *by remembered name* is what the user asked
                // for rather than something done behind their back (F4.15).
                if endedSessionName != nil {
                    endedSessionOffer
                } else {
                    Button("Connect", action: onConnect).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Shared by both states that can reach it, so the sentence and the two buttons cannot drift
    /// apart depending on whether the host outlived the session.
    @ViewBuilder
    private var endedSessionOffer: some View {
        if let endedSessionName {
            Text("Session “\(endedSessionName)” ended.")
                .foregroundStyle(.secondary)
            Text("Its tabs and everything running in them are gone. Recreating makes an empty session under the same name; a new session gets a fresh one.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                // `lineLimit`, never `fixedSize`: a `NavigationSplitView` detail column measures its
                // content at an unspecified width, which a fixed-size text answers by wrapping at one
                // character per line — and the whole window ends up taller than itself with both
                // columns pushed off the top.
                .lineLimit(4)
                .frame(maxWidth: 420)
            // **Neither of these is "Connect"**, which is what stood here and could not do what it
            // said. Whichever state reached this, there is nothing to connect *to*: either the
            // server had nothing left, or it is connected already and only this window's session
            // went away. The real choice at this point is what the session about to be made should
            // be called, so that is what the two buttons offer.
            // **New Session is the default**, and Recreate is the deliberate one. Recreate was
            // prominent first, on the reasoning that it answers the sentence above it — but the
            // sentence says the session's contents are gone, so recreating it makes an *empty*
            // session wearing a name whose meaning left with the panes. Starting fresh is the
            // commoner intent and the one that surprises nobody; wanting the name back is worth a
            // deliberate press.
            //
            // Return activates New Session wherever focus is, since it is the default. Both buttons
            // are focusable so ⇥ and the arrow keys move between them and Space activates the one
            // with the ring — ⇥ between controls is the system's "Keyboard navigation" preference
            // and off by default, which is why Return is not the only way in.
            HStack(spacing: 10) {
                Button("Recreate “\(endedSessionName)”", action: onRecreate)
                    .focusable()
                    .focused($focus, equals: .recreate)
                Button("New Session", action: onNewSession)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .focusable()
                    .focused($focus, equals: .newSession)
            }
            .onMoveCommand { direction in
                // Arrow keys move between the two without needing the system preference above.
                switch direction {
                case .left: focus = .recreate
                case .right: focus = .newSession
                default: break
                }
            }
            .defaultFocus($focus, .newSession)
        }
    }
}

struct EmptyStateView: View {
    let onAddHost: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("tetmux").font(.title).fontWeight(.semibold)
            Text("Select a host in the sidebar, or press ⌘K.")
                .foregroundStyle(.secondary)
            Button("Add SSH Host…", action: onAddHost)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// F4.30 — every known session, reachable without going to the Dock.
///
/// The list is ordered by what is already on screen: the sessions a macOS window is showing come
/// first in each host's section, in bold, and everything else follows. That is the one distinction
/// worth making here, because it is what a click *means*. A session already open is somewhere to go
/// back to, so picking it raises the window showing it. A session that is not open has no window to
/// raise, so picking it gets one of its own — every time, with no modifier to hold: a tray that
/// retargeted whichever window was last used would take a window away from what it was showing to
/// put something else there, which is the thing `showSession`'s first rule exists to avoid, arrived
/// at from the other side.
///
/// **The second level is for the case a single click cannot answer.** With two windows on one
/// session, "the one showing it" is a guess; the submenu names them all — most recently focused
/// first, which is also what the row itself raises — and adds "Open in New Window" so that a third
/// is still one click away. It is the same list `windows(showing:on:)` gives, so what the rows say
/// and what the row above them does cannot disagree.
struct MenuBarContent: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    /// A window this session already has, and one it does not: the glyph says which kind of click
    /// this is, which is what the ⌥ this menu used to advertise was for.
    private let openIcon = "macwindow"
    private let newWindowIcon = "macwindow.badge.plus"

    var body: some View {
        ForEach(model.hosts) { host in
            Section(host.config.name) {
                // F4.4 — including the sessions a probe found on a host nothing is attached to, which
                // is what makes this menu's "every known session" true rather than "every session we
                // happen to have a client on". Picking one attaches to *it*; a discovered session is
                // never open, since nothing is showing what nothing is attached to.
                ForEach(model.menuBarSessions(for: host)) { entry in
                    if entry.isOpen {
                        openSession(host: host, entry: entry)
                    } else {
                        Button {
                            openInNewWindow(host: host, session: entry.session)
                        } label: {
                            Label(entry.session.name, systemImage: newWindowIcon)
                        }
                    }
                }
                // Item 10 — a host with no sessions still needs a way to get one, and a host with
                // sessions still needs another.
                //
                // Not for the local host, for the reason the tree's menu drops Reconnect: there is
                // no connection to make. Local tmux is on this machine, needs no credentials and
                // cannot be unreachable, so "disconnected" there means only that its server is
                // empty — and New Session below attaches on its way to creating one
                // (`createSession` routes a host with no channel through `connectHost`). Connect
                // beside it was a second button doing less, named after a problem this host has not
                // got.
                if host.browsableSessions.isEmpty && !host.connectionState.isActive
                    && !host.config.isLocal {
                    Button("Connect") { model.connect(host.id) }
                }
                Button {
                    newSession(host: host)
                } label: {
                    Label("New Session", systemImage: "plus")
                }
            }
        }
        Divider()
        Button("Quit tetmux") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    /// A session with a window on it: click to raise that window, or open the submenu to say which.
    ///
    /// `primaryAction` is what keeps the row clickable at all — an item with a submenu and nothing
    /// else is a heading you can only hover — and it is the same call the first row of the submenu
    /// makes, since both mean "the window you were last in".
    private func openSession(host: HostState, entry: AppModel.MenuBarSession) -> some View {
        Menu {
            ForEach(entry.windows) { window in
                Button(title(of: window)) { focus(host: host, session: entry.session, in: window) }
            }
            Divider()
            Button {
                openInNewWindow(host: host, session: entry.session)
            } label: {
                Label("Open in New Window", systemImage: newWindowIcon)
            }
        } label: {
            Label {
                Text(entry.session.name).fontWeight(.bold)
            } icon: {
                Image(systemName: openIcon)
            }
        } primaryAction: {
            focus(host: host, session: entry.session, in: entry.windows.first)
        }
    }

    /// What to call one macOS window in the submenu.
    ///
    /// Numbered by *registration* order rather than by its place in this list, which is recency and
    /// moves: the number is how the user tells two windows apart, so it has to be the same number
    /// the next time the menu opens. The tab it is showing is what actually identifies it on screen,
    /// and "Window" here means the macOS one, as it does everywhere else in the UI.
    private func title(of state: WindowState) -> String {
        let number = (model.openWindows.firstIndex { $0 === state } ?? 0) + 1
        guard let tab = state.selectedWindow(in: model.hosts)?.displayLabel, !tab.isEmpty else {
            return "Window \(number)"
        }
        return "Window \(number) — \(tab)"
    }

    /// Leaves the model able to open a window on its own.
    ///
    /// The menu bar outlives every window, so this menu is the one view still around when the last
    /// one closes — and `openWindow` is readable only from a view. Re-set on each use rather than
    /// once, because the action a closed window handed over is the one thing here that could have
    /// gone stale, and this costs nothing.
    private func adoptWindowOpener() {
        model.openAppWindow = { openWindow(id: RootScene.mainWindowId) }
    }

    /// Brings a window that is already showing this session forward.
    ///
    /// The window is optional because the menu is built once and clicked afterwards: the window
    /// named by a row can have closed in between, and the ordinary router is the right answer then —
    /// another window may still be showing the session, and if none is, the last-used one takes it
    /// rather than the click doing nothing.
    private func focus(host: HostState, session: TmuxSession, in state: WindowState?) {
        adoptWindowOpener()
        if let state {
            model.showSession(hostId: host.id, sessionId: session.id, in: state)
        } else {
            model.showSession(
                hostId: host.id, sessionId: session.id, windowId: session.activeWindow?.id
            )
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A window of this session's own — every click on a closed session, and the submenu's last row.
    ///
    /// One function for both because they are the same request: the difference between them is
    /// whether the session already had a window, which is exactly what the caller's own row says.
    private func openInNewWindow(host: HostState, session: TmuxSession) {
        adoptWindowOpener()
        model.openSessionInNewWindow(host: host, session: session)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A session that does not exist yet is open in no window, so it gets one — the same rule the
    /// closed rows follow, reached before there is anything to click.
    ///
    /// The window cannot be opened now — `new-session` answers with no id — so the intent travels
    /// with the reveal request and the window appears when tmux confirms the session.
    private func newSession(host: HostState) {
        adoptWindowOpener()
        model.createSessionWithDefaultName(
            hostId: host.id, revealIn: nil, preferNewWindow: true
        )
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// ⌥ as it is *at this instant*, for an action that has already been triggered.
///
/// Every control that treats ⌥ as part of the click reads it here rather than from the monitor
/// below: that one exists to keep a *display* current and is allowed to be a frame behind, and a
/// button whose behaviour disagreed with its own icon by one frame would be the one bug this is
/// least able to explain to the person it happened to. The flags are live and correct for as long as
/// the action's own call stack, wherever it was triggered from.
@MainActor
enum OptionKey {
    static var isHeld: Bool { NSEvent.modifierFlags.contains(.option) }
}

/// Whether ⌥ is down, for a control in an ordinary window: so a close button can say that clicking
/// it will not stop to ask, and so the toolbar's copy can arm its glyph and its accessibility label
/// while the shorter line is the one a click would take.
///
/// One flag for both, because ⌥ is the one variant modifier in this application: it is what every
/// control means by "the other reading of this click". Nothing here samples ⌘, which is the key
/// that *invokes* — and which a `List` row and a pane's link already answer to.
///
/// A window's events go through the normal responder chain, so `.flagsChanged` simply arrives — no
/// Accessibility permission, no timer, and nothing running while the key is not being pressed. A
/// *menu* cannot be watched this way (it tracks events in a run loop of its own, where a local
/// monitor sees nothing), which is why the menu bar extra no longer advertises a modifier at all:
/// the polling timer that used to do it went with the ⌥ it was displaying.
///
/// One instance per window, which is what SwiftUI ownership gives; the monitor is app-wide either
/// way, so several simply agree.
@MainActor
@Observable
final class ModifierKeyMonitor {
    private(set) var isOptionHeld = false

    /// `nonisolated(unsafe)` so `deinit` can take it back. It is written once in `init` and read once
    /// in `deinit`, and `NSEvent.removeMonitor` is safe from either.
    @ObservationIgnored nonisolated(unsafe) private var monitor: Any?

    init() {
        // `.flagsChanged` alone would go stale while the app is in the background, where a modifier
        // pressed elsewhere is never reported. `.mouseEntered` corrects it at the one moment that
        // matters: the buttons this drives are revealed by hovering the row in the first place, so
        // the pointer crossing into one is always the event before the click.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .mouseEntered]) {
            [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let option = event.modifierFlags.contains(.option)
                if option != self.isOptionHeld { self.isOptionHeld = option }
            }
            return event
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
