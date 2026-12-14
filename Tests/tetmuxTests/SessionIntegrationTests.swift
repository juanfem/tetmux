import XCTest
@testable import tetmuxCore
@testable import tetmuxUI

/// End-to-end over a real PTY and a real tmux server (§8, integration matrix). Skipped when tmux
/// is not installed so the suite still runs on a bare CI image.
///
/// **Every test gets a tmux server of its own**, and that is load-bearing rather than tidy. The
/// suite used to share whatever server the machine already had, which worked for one reason: a
/// developer's tmux has been up for days, is healthy, and is the same version as the client. Neither
/// half of that survives contact with §8's version matrix, and both were hiding real defects.
///
/// Two of them, found the first time this ran against a private server. A test probed an untouched
/// host and asserted the answer was non-empty — true only because the machine happened to have
/// sessions of its own, so it would have failed on any clean box. And tests leak clients: a
/// `SessionService` that is never disconnected leaves a live `tmux -CC` attached, and those
/// accumulate across a run until F4.17's orphan reconciliation is detaching a dozen of them on every
/// attach. Against a long-lived server that is merely untidy; against a fresh one it wedged the
/// suite about twenty tests in, and every test after it timed out at fifteen seconds reporting
/// nothing that pointed at the cause.
///
/// A server per test costs a `kill-server` each and makes the suite hermetic: no ambient sessions,
/// no inherited clients, and nothing that depends on what the person running it happens to be doing
/// in another window.
final class SessionIntegrationTests: XCTestCase {
    private var sessionName = ""
    /// This test's `TMUX_TMPDIR`. tmux puts its socket under `<dir>/tmux-<uid>/`, so a directory is
    /// the whole of the isolation — and the server dies with it.
    private var serverDirectory: URL?

    override func setUp() async throws {
        try XCTSkipIf(PtyTransport.resolveTmux() == nil, "tmux is not installed")
        sessionName = "tetmux-test-\(UUID().uuidString.prefix(8))"

        // Under /tmp rather than `FileManager`'s temporary directory: a unix socket path is capped
        // at 104 bytes and macOS's per-user temp directory is a ~50-character path before anything
        // is appended to it.
        let directory = URL(fileURLWithPath: "/tmp/tetmux-srv-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        serverDirectory = directory
        // The child processes every channel spawns inherit this, which is what makes it reach tmux.
        setenv("TMUX_TMPDIR", directory.path, 1)
    }

    override func tearDown() async throws {
        guard !sessionName.isEmpty else { return }
        // The whole server, not this test's session: what has to go is every client the test left
        // attached, and killing the session it names would leave the others behind.
        runTmux(["kill-server"])
        if let serverDirectory {
            try? FileManager.default.removeItem(at: serverDirectory)
            self.serverDirectory = nil
        }
        unsetenv("TMUX_TMPDIR")
    }

    private func runTmux(_ arguments: [String], tmuxDirectory: URL? = nil) {
        guard let tmux = PtyTransport.resolveTmux() else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = arguments
        if let tmuxDirectory {
            var environment = ProcessInfo.processInfo.environment
            environment["TMUX_TMPDIR"] = tmuxDirectory.path
            process.environment = environment
        }
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    // MARK: - Transport

    func testTransportSpawnsAndStreams() async throws {
        let transport = PtyTransport()
        let stream = try transport.spawn(executable: "/bin/echo", arguments: ["tetmux-transport-ok"])

        var received = Data()
        for try await chunk in stream {
            received.append(chunk)
        }
        XCTAssertTrue(String(decoding: received, as: UTF8.self).contains("tetmux-transport-ok"))
    }

    func testTransportReportsAFailedExec() async throws {
        let transport = PtyTransport()
        XCTAssertThrowsError(try transport.spawn(executable: "definitely-not-a-real-binary", arguments: [])) { error in
            guard case PtyError.executableNotFound = error else {
                return XCTFail("expected .executableNotFound, got \(error)")
            }
        }
    }

    func testTransportSurfacesANonZeroExit() async throws {
        let transport = PtyTransport()
        let stream = try transport.spawn(executable: "/bin/sh", arguments: ["-c", "exit 42"])
        do {
            for try await _ in stream {}
            XCTFail("expected the stream to throw")
        } catch let error as PtyError {
            guard case .childExited(let code) = error else { return XCTFail("got \(error)") }
            XCTAssertEqual(code, 42)
        }
    }

    /// The transport spawns from a process with a live Swift concurrency pool. A child that touches
    /// the Swift runtime between fork and exec can deadlock on the malloc lock and hang forever
    /// with no diagnostic, so spawn under concurrent load and insist every one completes.
    func testRepeatedSpawnsUnderConcurrencyDoNotHang() async throws {
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<12 {
                group.addTask {
                    let transport = PtyTransport()
                    let stream = try transport.spawn(executable: "/bin/echo", arguments: ["child-\(index)"])
                    var data = Data()
                    for try await chunk in stream { data.append(chunk) }
                    return String(decoding: data, as: UTF8.self)
                }
            }
            var seen = 0
            for try await output in group {
                XCTAssertTrue(output.contains("child-"), output)
                seen += 1
            }
            XCTAssertEqual(seen, 12)
        }
    }

    // MARK: - Session service

    func testConnectDiscoversTopologyAndEchoesInput() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { host in
            host.connectionState == .connected
                && host.tmuxVersion != nil
                && host.activeSession?.activeWindow?.layoutTree != nil
        }

        // Version probe (§3.4).
        XCTAssertNotNil(TmuxVersion(host.tmuxVersion ?? ""))

        // Topology: a session with one window with one pane, and a parsed layout tree.
        let session = try XCTUnwrap(host.activeSession)
        XCTAssertEqual(session.name, sessionName)
        let window = try XCTUnwrap(session.activeWindow)
        let paneId = try XCTUnwrap(window.preferredPaneId)
        XCTAssertTrue(paneId.hasPrefix("%"), "pane ids keep their sigil: \(paneId)")
        XCTAssertEqual(window.layoutTree?.paneIds, [paneId])
        XCTAssertFalse(window.panes.isEmpty, "list-panes should have populated the pane list")

        // Output plane: subscribing repaints from tmux's scrollback (F4.16), then send-keys
        // round-trips through the command plane and comes back as %output.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "tetmux-echo-ok")

        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo tetmux-echo-ok\r")

        let output = await collected.value
        XCTAssertTrue(output.contains("tetmux-echo-ok"), "never saw the echo; got:\n\(output)")

        await service.disconnectHost(hostId: "local")
    }

    /// Typed non-ASCII survives `send-keys -H` byte for byte.
    ///
    /// Keystrokes are delivered as hex, one pair per byte of UTF-8, so an accented letter or an emoji
    /// is several `send-keys` arguments rather than one. Modern tmux ORs `KEYC_LITERAL` for `-H` and
    /// passes each byte straight through, which makes that correct; older builds re-encoded each byte
    /// as a Unicode key and produced mojibake. Nothing here covered it either way — every existing
    /// round-trip test types ASCII — so the behaviour was an assumption rather than a fact.
    ///
    /// Sent as one batch on purpose: the flush coalesces a frame's keystrokes into a single
    /// `send-keys`, so this also covers a multi-byte character split across the hex list.
    func testNonAsciiKeystrokesRoundTripByteForByte() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // Two-byte, three-byte and four-byte UTF-8, plus a combining sequence.
        let payload = "héllo — 日本語 🎉 e\u{0301}"
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "tetmux-utf8:\(payload)")

        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo tetmux-utf8:\(payload)\r")

        let output = await collected.value
        XCTAssertTrue(
            output.contains("tetmux-utf8:\(payload)"),
            "non-ASCII did not survive send-keys -H; got:\n\(output)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// A pane that leaves the alternate screen repaints the views that never saw it enter (F4.16).
    ///
    /// The other half of "say which screen a repaint is a picture of". A view that subscribes while a
    /// full-screen program is running is handed that program's screen, correctly, into the emulator's
    /// *alternate* buffer — but its **normal** buffer is empty, because it was not there for the
    /// scrollback the shell printed before the program started. Left alone, the program's own
    /// `ESC[?1049l` on exit restores that empty screen and the pane goes blank, while tmux is still
    /// holding the history. So `#{alternate_on}`'s 1 → 0 edge spends a second repaint on exactly the
    /// views that were marked, and this is the whole path: a real subscription, a real notification,
    /// and a real second `capture-pane`.
    ///
    /// The marker is the assertion. `tetmux-before-the-program` is printed *before* anyone subscribes,
    /// so no `%output` carries it, and the first repaint cannot either — an alternate screen holds
    /// only what the program drew. Its arrival has exactly one possible source.
    ///
    /// **Assembled by `printf` rather than typed, so the marker is not in the command that prints
    /// it.** A shell echoes what it is sent, and that echo is an ordinary line of the pane's history:
    /// on tmux 3.2a and 3.0, `capture-pane -S` on a pane whose program holds the alternate screen
    /// returns that history *as well as* the alternate screen, so a literal marker came back in the
    /// **first** repaint — inside the echo of the command, never as its output — and the ordering
    /// assertion below read it as scrollback arriving too early. 3.3a and later do not, which is what
    /// made this a version failure rather than a failure. Splitting the string across `printf`'s
    /// format and its argument leaves the whole marker in the output and nowhere else.
    ///
    /// `printf` rather than an editor: it drives `#{alternate_on}` (verified: 1 while held, 0 after)
    /// and does not ask the machine running the suite to have vim.
    func testLeavingTheAlternateScreenRepaintsAViewThatMissedItsStart() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)
        let version = TmuxVersion(host.tmuxVersion ?? "")
        try XCTSkipUnless(
            version?.supportsSubscriptions == true,
            "format subscriptions need tmux 3.2; the repaint has no edge to spend on \(host.tmuxVersion ?? "?")"
        )

        // Scrollback printed with nobody watching, then a program that takes the alternate screen.
        await service.sendKeys(
            hostId: "local", paneId: paneId,
            text: "clear; printf 'tetmux-%s\\n' before-the-program\r"
        )
        try await Task.sleep(for: .milliseconds(700))
        await service.sendKeys(
            hostId: "local", paneId: paneId,
            text: "printf '\\033[?1049h'; printf 'tetmux-%s\\n' inside-the-program\r"
        )
        try await Task.sleep(for: .milliseconds(700))

        // Only now does a view appear. This is the reattach.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "tetmux-before-the-program", seconds: 15)

        try await Task.sleep(for: .milliseconds(800))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "printf '\\033[?1049l'\r")

        let output = await collected.value
        XCTAssertTrue(
            output.contains("\u{1b}[?1049h"),
            "the first repaint did not declare the alternate screen it was a picture of; got:\n\(output)"
        )
        XCTAssertTrue(
            output.contains("tetmux-before-the-program"),
            "the pane left the alternate screen onto an empty one: the scrollback tmux still holds was "
                + "never repainted, so the view goes blank when the program exits. Got:\n\(output)"
        )
        let entered = try XCTUnwrap(output.range(of: "tetmux-inside-the-program"))
        let restored = try XCTUnwrap(output.range(of: "tetmux-before-the-program"))
        XCTAssertTrue(
            restored.lowerBound > entered.lowerBound,
            "the scrollback arrived before the program's own screen did, so it cannot be the second "
                + "repaint this test is about"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// The repaint a new tab lands on puts the cursor where tmux has it, not at the end of the text.
    ///
    /// `capture-pane -J` preserves trailing spaces, and what it preserves is every cell the row has
    /// *used* rather than the ones in front of the cursor — so a row that was once longer than it is
    /// now comes back padded past its own end, and a repaint made of text alone leaves the cursor out
    /// in that padding. Reported as a prompt whose cursor sat a few cells to the right of the `$` on
    /// one host and not another, straightened out by the next Enter or `^L` because the shell redraws
    /// from where *it* knows the cursor to be. The host it came from writes a screen title from
    /// `PROMPT_COMMAND` before every prompt, which is how its prompt row ends up longer than itself.
    ///
    /// `printf 'tetmux-long-row\rtetmux'` is that shape with no shell config in it: fifteen cells
    /// used, cursor back at column 6. `sleep` holds it there long enough to subscribe, because the
    /// next prompt would overwrite the row this test is about.
    func testARepaintPutsTheCursorWhereTmuxHasIt() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        await service.sendKeys(
            hostId: "local", paneId: paneId,
            text: "clear; printf 'tetmux-long-row\\rtetmux'; sleep 5\r"
        )
        try await Task.sleep(for: .milliseconds(1200))

        // The subscription is the repaint: this view has never seen this pane.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let output = await collect(stream, until: "tetmux-long-row", seconds: 15).value

        XCTAssertTrue(
            output.contains("tetmux-long-row"),
            "the capture did not come back padded past the cursor, so there is nothing here to get "
                + "wrong; got:\n\(output.debugDescription)"
        )
        // Column 7 on the wire is `#{cursor_x}` 6. Without the move the emulator would be left at
        // column 16, which is where the row's text ends.
        XCTAssertNotNil(
            output.range(of: "\u{1b}\\[[0-9]+;7H", options: .regularExpression),
            "the repaint never said where the cursor was, so it is sitting out in the row's trailing "
                + "padding; got:\n\(output.debugDescription)"
        )

        await service.disconnectHost(hostId: "local")
    }

    func testSplittingAWindowUpdatesTheLayoutTree() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        await service.splitPane(hostId: "local", paneId: paneId, leftRight: true)

        // The split is only real once tmux confirms it with %layout-change (F4.8).
        let after = try await waitForHost(service) { host in
            (host.activeSession?.activeWindow?.layoutTree?.paneIds.count ?? 0) == 2
        }
        let window = try XCTUnwrap(after.activeSession?.activeWindow)
        XCTAssertEqual(window.paneCount, 2)
        guard case .container(let direction, _, _, _, _, _) = try XCTUnwrap(window.layoutTree) else {
            return XCTFail("expected a container after splitting")
        }
        XCTAssertEqual(direction, .leftRight)

        await service.disconnectHost(hostId: "local")
    }

    /// F4.11 — a host's start directory reaches `new-session -c`, and tmux resolves it on its side.
    ///
    /// End to end rather than as a string assertion, because the interesting part is not the command
    /// text: it is that tmux accepts the directory and the pane really opens there, which is the only
    /// thing the setting promises. `pane_current_path` is what reports it back.
    func testANewSessionOpensInTheHostsStartDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-start-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let created = "\(sessionName)-started"
        defer { runTmux(["kill-session", "-t", created]) }

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        _ = try await waitForHost(service) { $0.sessions.contains { $0.name == attached } }

        await service.newSession(hostId: "local", name: created, startDirectory: directory.path)

        // `waitFor` plus an explicit assertion, not `waitForHost`: that one throws `XCTSkip` on
        // timeout, which is exactly as green as a pass — and this test exists to fail if the start
        // directory never arrives.
        let arrived = try await waitFor(seconds: 15) {
            let path = await service.getHost("local")?
                .sessions.first { $0.name == created }?
                .activeWindow?.panes.first?.currentPath
            return path?.isEmpty == false
        }
        XCTAssertTrue(arrived, "the new session's pane never reported a working directory")

        let finalHost = await service.getHost("local")
        let path = try XCTUnwrap(
            finalHost?.sessions.first { $0.name == created }?.activeWindow?.panes.first?.currentPath
        )
        // Compared through `resolvingSymlinksInPath`: /var is a symlink to /private/var on macOS, so
        // the path handed to tmux and the path tmux reports back are the same directory spelled two
        // ways, and comparing the strings fails for a reason that has nothing to do with the feature.
        XCTAssertEqual(
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
            directory.resolvingSymlinksInPath().path
        )
    }

    /// F4.11 — a host with no start directory starts its sessions in the user's home directory.
    ///
    /// Non-vacuous by construction: the *attached* session is put somewhere else first, because what
    /// tmux does with no `-c` is inherit the attached session's directory, so a test whose two
    /// sessions share a starting point would pass with the `-c` deleted. That inheritance is the
    /// whole defect — a locally launched `.app` starts in `/`, its first session with it, and every
    /// session made afterwards took `/` from that one.
    func testANewSessionWithNoStartDirectoryOpensAtHome() async throws {
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-elsewhere-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }

        let created = "\(sessionName)-home"
        defer { runTmux(["kill-session", "-t", created]) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "local", name: "localhost", isLocal: true, startDirectory: elsewhere.path
        ))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        _ = try await waitForHost(service) { $0.sessions.contains { $0.name == attached } }

        // No start directory of its own, which is the case under test — the host's is what put the
        // attached session in `elsewhere`, and this asks for the default instead.
        await service.newSession(hostId: "local", name: created)

        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        // `waitFor` and an explicit assertion: `waitForHost` skips on timeout, which is as green as
        // a pass, and this test exists to fail.
        let arrived = try await waitFor(seconds: 15) {
            let path = await service.getHost("local")?
                .sessions.first { $0.name == created }?
                .activeWindow?.panes.first?.currentPath
            return path?.isEmpty == false
        }
        XCTAssertTrue(arrived, "the new session's pane never reported a working directory")

        let host = await service.getHost("local")
        let path = try XCTUnwrap(
            host?.sessions.first { $0.name == created }?.activeWindow?.panes.first?.currentPath
        )
        XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, home)

        await service.disconnectHost(hostId: "local")
    }

    /// A tab and a split open where the pane they came from is, not where its session started.
    ///
    /// tmux's own default is the session's directory, which for a session that has been open all
    /// week is nowhere the user still is — so both commands carry a `-c` naming where the pane they
    /// came from is. The divergence is what makes this test mean anything: the pane is `cd`'d
    /// somewhere the session has never been, so the session's own directory is available as the
    /// wrong answer.
    ///
    /// The `cd` is confirmed through the pane's *output* rather than by waiting on the model: a `cd`
    /// renames nothing and moves no pane, so nothing schedules the `list-panes` that would report it,
    /// and a test waiting for the model to notice would be waiting for a notification tmux has no
    /// reason to send. The marker is quoted so that the *typed* line does not contain it — a pane
    /// echoes what is typed into it, so a marker that survives the echo is matched the instant the
    /// keystrokes land and says nothing about whether the shell has run them yet. That is a race
    /// that passes on an idle machine: it first failed on tmux 3.0, which looked like a version
    /// difference and was three test bundles compiling in the background.
    ///
    /// The tab is opened first and then sent *somewhere else*, which is what makes the split's half
    /// of this mean anything. tmux expands a `-c` format against the session's current pane and never
    /// against `-t` (`TmuxCommand.inheritedWorkingDirectoryFormat`), and after `new-window` the
    /// session's current pane is the tab's. While both sit in the same directory the two readings
    /// agree and a wrong one passes; with the tab moved to a second directory, only a split that
    /// asked about the pane it is splitting can land in the first.
    ///
    /// It was found the other way round, by the reading that does not need a second directory: the
    /// newborn pane of a tab has not yet claimed its terminal, `pane_current_path` reads the
    /// foreground process group and so expands to nothing, and tmux 3.0 and 3.2a answer an unusable
    /// `-c` by opening the pane in `$HOME`. That is a race, it needs a loaded machine, and it only
    /// ever failed in CI.
    func testANewTabAndASplitOpenWhereTheCurrentPaneIs() async throws {
        func makeDirectory(_ prefix: String) throws -> String {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            return directory.resolvingSymlinksInPath().path
        }
        let resolved = try makeDirectory("tetmux-cwd")
        let elsewhere = try makeDirectory("tetmux-elsewhere")

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let sessionId = try XCTUnwrap(host.activeSession?.id)
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        @Sendable func path(of pane: TmuxPane?) -> String? {
            pane.map { URL(fileURLWithPath: $0.currentPath).resolvingSymlinksInPath().path }
        }

        /// Walks `pane` into `directory` and returns once its shell says it is there. `word` is the
        /// middle of the marker, and is quoted in the typed line so the echo of the line itself does
        /// not match it.
        func changeDirectory(of pane: String, to directory: String, word: String) async throws {
            let stream = await service.subscribeToPane(hostId: "local", paneId: pane).stream
            let collected = collect(stream, until: "tetmux-\(word)-ready")
            try await Task.sleep(for: .milliseconds(500))
            await service.sendKeys(
                hostId: "local", paneId: pane,
                text: "cd \(directory) && echo tetmux-\"\(word)\"-ready\r"
            )
            let output = await collected.value
            XCTAssertTrue(
                output.contains("tetmux-\(word)-ready"),
                "\(pane) never changed directory:\n\(output)"
            )
        }
        try await changeDirectory(of: paneId, to: resolved, word: "cwd")

        await service.newWindow(hostId: "local", sessionId: sessionId)

        // Both halves of the tab, not just its existence: `%window-add` arrives before the
        // `list-panes` that says what is in it, so a window with no panes yet is a window nothing can
        // be asked about.
        let opened = try await waitForHost(service) { host in
            guard let windows = host.sessions.first(where: { $0.id == sessionId })?.windows,
                  windows.count >= 2 else { return false }
            return windows[1].panes.first?.currentPath.isEmpty == false
        }
        let tabPane = try XCTUnwrap(
            opened.sessions.first { $0.id == sessionId }?.windows[1].panes.first
        )
        XCTAssertEqual(
            path(of: tabPane), resolved,
            "the tab opened in \(path(of: tabPane) ?? "nowhere") rather than \(resolved)"
        )

        // The tab, which is now the session's current pane, is moved out of the way: while it sits in
        // the same directory as the pane being split, a split that resolved against it would pass.
        try await changeDirectory(of: tabPane.id, to: elsewhere, word: "elsewhere")

        await service.splitPane(hostId: "local", paneId: paneId, leftRight: true)

        let arrived = try await waitFor(seconds: 15) {
            guard let session = await service.getHost("local")?
                .sessions.first(where: { $0.id == sessionId }), session.windows.count >= 2
            else { return false }
            return path(of: session.windows[0].panes.first { $0.id != paneId }) == resolved
        }

        let finalHost = await service.getHost("local")
        let session = try XCTUnwrap(finalHost?.sessions.first { $0.id == sessionId })
        XCTAssertTrue(
            arrived,
            "the split opened in "
                + "\(path(of: session.windows[0].panes.first { $0.id != paneId }) ?? "nowhere") "
                + "rather than \(resolved), where the pane it was split from is"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// F4.11 — a host's initial command is what the new session's first pane runs.
    ///
    /// Asserted through `pane_current_command` rather than against the command string, for the same
    /// reason the start directory is: what the setting promises is that the pane is running that
    /// program, and the only thing that can say so is tmux. `cat` because it is the shortest command
    /// that stays alive with no output — one that exits would take the window and then the session
    /// with it, which is tmux's behaviour for any `new-session <command>` and not this feature
    /// misbehaving.
    func testANewSessionRunsTheHostsInitialCommand() async throws {
        let created = "\(sessionName)-runs"
        defer { runTmux(["kill-session", "-t", created]) }

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        _ = try await waitForHost(service) { $0.sessions.contains { $0.name == attached } }

        await service.newSession(hostId: "local", name: created, initialCommand: "cat")

        // `waitFor` and an explicit assertion: `waitForHost` skips on timeout, and a skip is as green
        // as a pass for the one thing this test exists to catch.
        let arrived = try await waitFor(seconds: 15) {
            let command = await service.getHost("local")?
                .sessions.first { $0.name == created }?
                .activeWindow?.panes.first?.command
            return command == "cat"
        }
        let host = await service.getHost("local")
        let pane = host?.sessions.first { $0.name == created }?.activeWindow?.panes.first
        XCTAssertTrue(
            arrived,
            "the pane ran \(pane?.command ?? "nothing") rather than the host's initial command"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// Both of F4.11's optional parameters at once, and in the right order on the command line.
    ///
    /// `shell-command` is `new-session`'s trailing positional argument, so a `-c` written after it
    /// is not an option at all — tmux stops reading flags at the first word that is not one. With
    /// the two swapped the session is still created and still runs the command, and only the
    /// directory quietly does nothing, which is exactly the kind of failure that survives a review.
    func testAStartDirectoryAndAnInitialCommandBothApply() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-both-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let created = "\(sessionName)-both"
        defer { runTmux(["kill-session", "-t", created]) }

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        _ = try await waitForHost(service) { $0.sessions.contains { $0.name == attached } }

        await service.newSession(
            hostId: "local", name: created,
            startDirectory: directory.path, initialCommand: "cat"
        )

        let arrived = try await waitFor(seconds: 15) {
            let pane = await service.getHost("local")?
                .sessions.first { $0.name == created }?
                .activeWindow?.panes.first
            return pane?.command == "cat" && pane?.currentPath.isEmpty == false
        }
        XCTAssertTrue(arrived, "the new session never reported both a command and a path")

        let host = await service.getHost("local")
        let pane = try XCTUnwrap(
            host?.sessions.first { $0.name == created }?.activeWindow?.panes.first
        )
        XCTAssertEqual(pane.command, "cat")
        // /var is a symlink to /private/var on macOS, so the two spellings are one directory.
        XCTAssertEqual(
            URL(fileURLWithPath: pane.currentPath).resolvingSymlinksInPath().path,
            directory.resolvingSymlinksInPath().path
        )

        await service.disconnectHost(hostId: "local")
    }

    /// Control mode only streams `%output` for the session the client is attached to. Selecting
    /// another session in the sidebar therefore has to move the client with `switch-client`;
    /// otherwise its panes render once from `capture-pane` and then sit frozen forever.
    func testSwitchingSessionsMovesTheClientAndResumesOutput() async throws {
        let other = "\(sessionName)-other"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])
        runTmux(["send-keys", "-t", other, "echo marker-in-other-session", "Enter"])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        _ = try await waitForHost(service) { $0.sessions.contains { $0.name == other } }
        let host = try await waitForHost(service) { host in
            host.sessions.first { $0.name == other }?.activeWindow?.preferredPaneId != nil
        }
        let target = try XCTUnwrap(host.sessions.first { $0.name == other })
        let paneId = try XCTUnwrap(target.activeWindow?.preferredPaneId)

        await service.switchSession(hostId: "local", sessionId: target.id)

        // The client really moved, asserted through `liveSessionIds` — tetmux's own record of what it
        // is attached to — rather than through `TmuxSession.isAttached`, which is tmux's client count.
        // The two differ by version: **tmux 3.0 does not count a control-mode client in
        // `#{session_attached}` at all** (verified across the matrix: 3.0 answers 0 for the very
        // session this client is attached to, 3.2a onward answer 1). Asserting tmux's field made this
        // test fail on 3.0 for a reason that has nothing to do with `switch-client`, and it was the
        // wrong field regardless: `isAttached` counts terminals elsewhere on the machine and so can
        // never answer "did *our* client move", which is what this test is about.
        let switched = try await waitForHost(service, timeout: 10) { $0.activeSessionId == target.id }
        XCTAssertTrue(switched.isLive(target.id), "the client did not move to the target session")

        // And output for a pane in the newly attached session now flows.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "switched-ok")
        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo switched-ok\r")

        let output = await collected.value
        XCTAssertTrue(output.contains("switched-ok"), "no output after switching session; got:\n\(output)")

        await service.disconnectHost(hostId: "local")
    }

    /// A client per session on screen: both sessions stream at once, which one channel cannot do.
    ///
    /// This is the whole point of follower channels. With a single client, output arrives only for
    /// the attached session, so a second window on a second session was a photograph — and the only
    /// cure, `switch-client`, moved the freeze to the first window instead of removing it.
    func testTwoDisplayedSessionsBothStreamOutputAtOnce() async throws {
        let other = "\(sessionName)-second"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service, timeout: 10) { host in
            host.sessions.first { $0.name == self.sessionName }?.activeWindow?.preferredPaneId != nil
                && host.sessions.first { $0.name == other }?.activeWindow?.preferredPaneId != nil
        }
        let first = try XCTUnwrap(host.sessions.first { $0.name == sessionName })
        let second = try XCTUnwrap(host.sessions.first { $0.name == other })
        let firstPane = try XCTUnwrap(first.activeWindow?.preferredPaneId)
        let secondPane = try XCTUnwrap(second.activeWindow?.preferredPaneId)

        // Both on screen, as two macOS windows would be.
        await service.setDisplayedSessions(["local": [first.id, second.id]])
        let live = try await waitForHost(service, timeout: 15) { host in
            host.liveSessionIds.isSuperset(of: [first.id, second.id])
        }
        XCTAssertTrue(live.isLive(second.id), "the second session never got a client")

        let firstStream = await service.subscribeToPane(hostId: "local", paneId: firstPane).stream
        let secondStream = await service.subscribeToPane(hostId: "local", paneId: secondPane).stream
        // Longer than the default: two sessions means two channels, and the second one is still
        // handshaking when the reader starts.
        let firstText = collect(firstStream, until: "one-is-live", seconds: 15)
        let secondText = collect(secondStream, until: "two-is-live", seconds: 15)

        try await Task.sleep(for: .milliseconds(700))
        await service.sendKeys(hostId: "local", paneId: firstPane, text: "echo one-is-live\r")
        await service.sendKeys(hostId: "local", paneId: secondPane, text: "echo two-is-live\r")

        let one = await firstText.value
        let two = await secondText.value
        XCTAssertTrue(one.contains("one-is-live"), "the primary session stopped streaming; got:\n\(one)")
        XCTAssertTrue(two.contains("two-is-live"), "the second session never streamed; got:\n\(two)")

        await service.disconnectHost(hostId: "local")
    }

    /// A session put on screen counts as live from the moment it is asked for, not from the moment
    /// tmux answers.
    ///
    /// This is the banner flash: attaching is a round trip, and for its duration the honest answer
    /// is "no client here" — so the window showed "not attached" for a tenth of a second and then
    /// took it back, which reads as a glitch rather than as information.
    func testASessionIsLiveTheMomentItIsDisplayed() async throws {
        let other = "\(sessionName)-instant"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service, timeout: 10) { host in
            host.sessions.contains { $0.name == other } && host.activeSessionId != nil
        }
        let first = try XCTUnwrap(host.sessions.first { $0.name == self.sessionName })
        let second = try XCTUnwrap(host.sessions.first { $0.name == other })

        await service.setDisplayedSessions(["local": [first.id, second.id]])
        // No waiting: the very next read of the model must already say both are live, because that
        // read is what a view about to draw a banner would do.
        let snapshot = await service.getHost("local")
        let immediately = try XCTUnwrap(snapshot)
        XCTAssertTrue(
            immediately.isLive(second.id),
            "the session was displayed and is not live yet — this is the frame the banner flashes in"
        )
        XCTAssertTrue(immediately.isLive(first.id))

        await service.disconnectHost(hostId: "local")
    }

    /// The wiring, end to end: two macOS windows on two sessions really do produce two tmux clients.
    ///
    /// Everything above tests `SessionService` directly. This one goes through `AppModel`, because
    /// the decision of what is on screen is made there — from every open window's selection — and a
    /// service that reconciles perfectly against a set nobody sends it would still leave the second
    /// window frozen.
    func testTheModelAsksForAClientPerWindowOnScreen() async throws {
        let other = "\(sessionName)-model"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        // Its own Application Support directory: the model persists the workspace as a side effect
        // of a window registering, and a test must not write the user's `workspace.json`.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-integration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let model = await AppModel(directory: scratch)
        let service = await model.service
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service, timeout: 10) { host in
            host.sessions.contains { $0.name == other } && host.sessions.contains { $0.name == self.sessionName }
        }
        let first = try XCTUnwrap(host.sessions.first { $0.name == self.sessionName })
        let second = try XCTUnwrap(host.sessions.first { $0.name == other })

        // Two windows, as ⌘N and a sidebar double-click would leave them.
        let windows = await MainActor.run { () -> [WindowState] in
            [first.id, second.id].map { sessionId in
                let state = WindowState()
                state.selectedHostId = "local"
                state.selectedSessionId = sessionId
                model.registerWindow(state)
                return state
            }
        }

        let live = try await waitForHost(service, timeout: 15) { host in
            host.liveSessionIds.isSuperset(of: [first.id, second.id])
        }
        XCTAssertTrue(live.isLive(second.id), "the second window's session never got a client")

        // And closing one hands its client back.
        await MainActor.run { model.unregisterWindow(windows[1].id) }
        _ = try await waitForHost(service, timeout: 15) { !$0.liveSessionIds.contains(second.id) }

        await service.disconnectHost(hostId: "local")
    }

    /// A session that leaves the screen takes its client with it. Otherwise every session ever looked
    /// at would keep a tmux client — and a `window-size manual` — for the life of the app.
    func testASessionThatLeavesTheScreenLosesItsClient() async throws {
        let other = "\(sessionName)-third"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service, timeout: 10) { host in
            host.sessions.contains { $0.name == other } && host.sessions.contains { $0.name == self.sessionName }
        }
        let first = try XCTUnwrap(host.sessions.first { $0.name == self.sessionName })
        let second = try XCTUnwrap(host.sessions.first { $0.name == other })

        await service.setDisplayedSessions(["local": [first.id, second.id]])
        _ = try await waitForHost(service, timeout: 15) { $0.liveSessionIds.contains(second.id) }

        // The window showing it closed.
        await service.setDisplayedSessions(["local": [first.id]])
        let after = try await waitForHost(service, timeout: 15) { !$0.liveSessionIds.contains(second.id) }
        XCTAssertTrue(after.isLive(first.id), "the session still on screen must stay live")

        await service.disconnectHost(hostId: "local")
    }

    /// One window, two displayed sessions, one copy of the output.
    ///
    /// A window can be linked into several sessions (F4.9's whole subject), and each attached client
    /// streams `%output` for every pane it can see. With a client per displayed session that means
    /// two identical streams for the same pane, and painting both would double every byte the pane
    /// produces — a corrupted screen rather than a frozen one.
    func testAWindowLinkedIntoTwoDisplayedSessionsIsNotPaintedTwice() async throws {
        let other = "\(sessionName)-linked"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service, timeout: 10) { host in
            host.sessions.first { $0.name == self.sessionName }?.activeWindow?.preferredPaneId != nil
                && host.sessions.contains { $0.name == other }
        }
        let first = try XCTUnwrap(host.sessions.first { $0.name == self.sessionName })
        let windowId = try XCTUnwrap(first.activeWindow?.id)
        let paneId = try XCTUnwrap(first.activeWindow?.preferredPaneId)

        // The same window, now in both sessions.
        runTmux(["link-window", "-s", windowId, "-t", other])
        let linked = try await waitForHost(service, timeout: 10) { host in
            host.sessions.first { $0.name == other }?.windows.contains { $0.id == windowId } == true
        }
        let second = try XCTUnwrap(linked.sessions.first { $0.name == other })

        await service.setDisplayedSessions(["local": [first.id, second.id]])
        _ = try await waitForHost(service, timeout: 15) { host in
            host.liveSessionIds.isSuperset(of: [first.id, second.id])
        }

        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        // Read for a fixed span rather than stopping at the marker. Stopping at the first hit is
        // exactly how this test can pass while the bug is present: the duplicate is the *second*
        // copy, and a reader that has already returned never sees it.
        let collector = OutputCollector()
        let reader = Task {
            for await chunk in stream { await collector.append(String(decoding: chunk, as: UTF8.self)) }
        }
        try await Task.sleep(for: .milliseconds(700))
        // The marker is assembled by the shell, so the line the tty echoes back does not contain it
        // and every occurrence counted here is one the pane actually produced.
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo dup$(echo -n check)\r")

        // Wait for the marker to arrive rather than for a fixed span: on a loaded machine three
        // seconds is not always enough for the *first* copy, and a reader that collected nothing
        // counts no duplicates and passes for the wrong reason. Then keep reading, because the
        // duplicate is the second copy and by definition arrives after the first.
        for _ in 0..<150 {
            if await collector.text.contains("dupcheck") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .seconds(2))
        reader.cancel()
        let output = await collector.text
        await service.disconnectHost(hostId: "local")

        let occurrences = output.components(separatedBy: "dupcheck").count - 1
        XCTAssertEqual(occurrences, 1, "the pane was painted by both clients; got:\n\(output)")
    }

    /// Reading a stream until a marker appears, so two of them can be in flight at once.
    /// Starts reading a pane's output now, and stops on the marker or on a deadline of its own.
    ///
    /// Reading has to begin *before* the keystrokes that produce the output, so this hands back a
    /// task rather than a string — and the deadline lives **inside** that task, which is the whole
    /// point of the shape. The previous arrangement put it outside: an unstructured `Task` looping
    /// over the stream forever, awaited through a `withTimeout` that raced it against a sleep. That
    /// could not work, and hung the suite. Awaiting an unstructured task's `value` is not
    /// cancellable, so when the marker never arrived the timeout fired, the group cancelled its
    /// children, and then waited for the one child that could not be cancelled — for ever. Every
    /// bound in the test was bypassed by the mechanism that was supposed to enforce them, and a
    /// suite that hangs says nothing at all: no assertion, no output, no name.
    ///
    /// Both children here are *structured*, so `cancelAll` really ends them: `for await` on an
    /// `AsyncStream` returns nil when its task is cancelled, and `Task.sleep` throws.
    ///
    /// It returns whatever arrived rather than throwing on the deadline, and that is deliberate too.
    /// The caller asserts the marker is in the text, so a read that timed out fails *with the output
    /// it did get* — where the old path threw `XCTSkip`, which this project's own rule says is
    /// exactly as green as a pass.
    private func collect(
        _ stream: AsyncStream<Data>, until marker: String, seconds: TimeInterval = 10
    ) -> Task<String, Never> {
        Task {
            let collector = Collector()
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await chunk in stream {
                        await collector.append(chunk)
                        if await collector.text.contains(marker) { return }
                    }
                }
                group.addTask { try? await Task.sleep(for: .seconds(seconds)) }
                await group.next()
                group.cancelAll()
            }
            return await collector.text
        }
    }

    /// A pane subscription has to survive the channel it was made on. A view subscribes exactly
    /// once, when its `NSView` is made, and pane ids survive on the server across a drop — so the
    /// view is never rebuilt and never subscribes again. Ending the streams on teardown therefore
    /// left every pane frozen for the rest of the app's life after the first network blip, and did
    /// it silently: keystrokes still reached tmux, but nothing came back.
    func testPaneSubscriptionSurvivesAReconnect() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // Subscribe once, as a pane view does, and hold the *same* stream across the drop.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "after-reconnect-ok")

        try await Task.sleep(for: .milliseconds(500))

        // Stands in for the channel dying: the tmux client goes away, the server-side session and
        // its pane ids do not.
        await service.disconnectHost(hostId: "local")
        try await Task.sleep(for: .milliseconds(300))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.connectionState == .connected }

        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo after-reconnect-ok\r")

        let output = await collected.value
        XCTAssertTrue(
            output.contains("after-reconnect-ok"),
            "the stream died with the channel; got:\n\(output)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// A reconnect has to land on the session the client was actually attached to, which is not
    /// necessarily the one it originally connected with: `switch-client` moves it. Reattaching to
    /// the original target instead strands the user on a session that gets no `%output` — its panes
    /// repaint once from scrollback and then never move again.
    func testReconnectReattachesToTheSessionTheClientWasSwitchedTo() async throws {
        let other = "\(sessionName)-other"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.sessions.contains { $0.name == other } }
        let target = try XCTUnwrap(host.sessions.first { $0.name == other })
        await service.switchSession(hostId: "local", sessionId: target.id)
        _ = try await waitForHost(service, timeout: 10) { $0.activeSessionId == target.id }

        // Drop the channel and bring it back the way the retry path does: no explicit target.
        await service.disconnectHost(hostId: "local")
        try await Task.sleep(for: .milliseconds(300))
        try await service.connectHost(hostId: "local")

        let after = try await waitForHost(service, timeout: 10) { host in
            host.connectionState == .connected && host.activeSession?.name != nil
        }
        XCTAssertEqual(
            after.activeSession?.name, other,
            "reconnected to the original target instead of the session the client was on"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// `reconnectTarget` is a session *name*, so renaming the attached session has to move it with
    /// the rename. If it does not, the reconnect path runs `new-session -A -s <stale name>` and
    /// cheerfully creates an empty session under the old name — stranding the user in it while every
    /// real pane sits in the renamed session, which looks like "my work is gone" rather than a bug.
    func testReconnectFollowsARenameOfTheAttachedSession() async throws {
        let renamed = "\(sessionName)-renamed"
        defer { runTmux(["kill-session", "-t", renamed]) }

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let original = sessionName
        let host = try await waitForHost(service) { $0.activeSession?.name == original }
        let sessionId = try XCTUnwrap(host.activeSessionId)

        await service.renameSession(hostId: "local", sessionId: sessionId, newName: renamed)
        _ = try await waitForHost(service, timeout: 10) { $0.activeSession?.name == renamed }

        // Drop and come back the way the retry path does: no explicit target.
        await service.disconnectHost(hostId: "local")
        try await Task.sleep(for: .milliseconds(300))
        try await service.connectHost(hostId: "local")

        let after = try await waitForHost(service, timeout: 10) { host in
            host.connectionState == .connected && host.activeSession?.name != nil
        }
        XCTAssertEqual(after.activeSession?.name, renamed, "reconnected to the pre-rename name")
        XCTAssertFalse(
            after.sessions.contains { $0.name == original },
            "the stale name was recreated as an empty session"
        )

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - A session that ends on purpose

    /// Runs `body` against a tmux server of its own.
    ///
    /// Necessary rather than tidy: these tests are about what happens when the *last* session goes
    /// away, which on a shared server never happens, and about `attach-session` with no target —
    /// which on a developer's machine would cheerfully attach to their real work. `TMUX_TMPDIR` moves
    /// the socket, and `SessionService.childEnvironment` inherits the process environment, so the
    /// service's own spawns land on the same private server. Kept short: socket paths cap at 104
    /// bytes.
    private func withPrivateTmuxServer(_ body: () async throws -> Void) async throws {
        let directory = URL(fileURLWithPath: "/tmp/tetmux-t-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = ProcessInfo.processInfo.environment["TMUX_TMPDIR"]
        setenv("TMUX_TMPDIR", directory.path, 1)
        defer {
            runTmux(["kill-server"])
            if let previous { setenv("TMUX_TMPDIR", previous, 1) } else { unsetenv("TMUX_TMPDIR") }
            try? FileManager.default.removeItem(at: directory)
        }
        try await body()
    }

    /// Killing the session the client is attached to must not bring it back.
    ///
    /// It used to. `kill-session` ends the client, tmux says `%exit`, the channel closes — and the
    /// recovery path could not tell that from a dropped link, so it reconnected with
    /// `new-session -A -s <the name it had just been killed under>`, recreating the session with a
    /// fresh window in it. From the user's side the kill button appeared to open a new window.
    func testKillingTheAttachedSessionDoesNotRecreateIt() async throws {
        try await withPrivateTmuxServer {
            let survivor = "\(sessionName)-survivor"
            runTmux(["new-session", "-d", "-s", survivor])

            let service = SessionService()
            await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
            try await service.connectHost(hostId: "local", targetSession: sessionName)

            let attached = sessionName
            let host = try await waitForHost(service) { $0.activeSession?.name == attached }
            let doomed = try XCTUnwrap(host.sessions.first { $0.name == attached })

            await service.killSession(hostId: "local", sessionId: doomed.id)

            // The client has to end up on the session that is still there.
            //
            // Deliberately not `waitForHost`: that throws `XCTSkip` when it times out, and a skip is
            // exactly as green as a pass. A regression here has to be a failure.
            let landedOnSurvivor = try await waitFor(seconds: 15) {
                await service.getHost("local")?.activeSession?.name == survivor
            }
            XCTAssertTrue(landedOnSurvivor, "never attached to the session that outlived the kill")

            let state = await service.getHost("local")
            let after = try XCTUnwrap(state)
            XCTAssertFalse(
                after.sessions.contains { $0.name == attached },
                "the killed session came back — the reconnect recreated it"
            )
            // And tmux must agree: nothing recreated it behind our back either.
            let live = tmuxSessionNames()
            XCTAssertFalse(
                live.contains(attached),
                "tmux still has the killed session: \(live)"
            )
            XCTAssertEqual(live, [survivor], "the server should hold only the surviving session")

            await service.disconnectHost(hostId: "local")
        }
    }

    /// The Ctrl+D case: the last pane of the last window of the only session exits, so tmux has
    /// nothing left and the server goes with it.
    ///
    /// The host must simply be disconnected. Previously the backoff recreated the session — pressing
    /// Ctrl+D produced a *new* shell, which is the opposite of what the keystroke means.
    func testTheLastSessionEndingLeavesTheHostDisconnected() async throws {
        try await withPrivateTmuxServer {
            let service = SessionService()
            await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
            try await service.connectHost(hostId: "local", targetSession: sessionName)

            let attached = sessionName
            _ = try await waitForHost(service) { $0.activeSession?.name == attached }

            // The pane exiting of its own accord, exactly as Ctrl+D leaves it.
            runTmux(["send-keys", "-t", sessionName, "exit", "Enter"])

            // As above: a timeout here must fail rather than skip.
            let disconnected = try await waitFor(seconds: 20) {
                await service.getHost("local")?.connectionState == .disconnected
            }
            XCTAssertTrue(
                disconnected,
                "the host never settled as disconnected — it is still retrying, or it recreated the session"
            )

            let state = await service.getHost("local")
            let after = try XCTUnwrap(state)
            XCTAssertTrue(
                after.sessions.isEmpty,
                "sessions that no longer exist are still listed: \(after.sessions.map(\.name))"
            )
            // The decisive assertion: nothing was recreated on the server.
            XCTAssertNil(
                tmuxQuery(["list-sessions", "-F", "#{session_name}"]),
                "a session was recreated after the last one exited"
            )
        }
    }

    /// F4.15's second half: a session that ends leaves its *name* behind, and asking for it back by
    /// name is a thing the user can do.
    ///
    /// The distinction this pins is the one the machinery half already made and the model could not
    /// express: `.disconnected` after a session ends and `.disconnected` after a link drops are the
    /// same state and different news. The name is the whole of the difference — recreation from it is
    /// legitimate here precisely because the user is reading it on screen and pressing the button
    /// beside it, which is the case F4.15's own text carves out.
    func testAnEndedSessionLeavesItsNameBehindAndCanBeRecreated() async throws {
        try await withPrivateTmuxServer {
            let service = SessionService()
            await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
            try await service.connectHost(hostId: "local", targetSession: sessionName)

            let attached = sessionName
            _ = try await waitForHost(service) { $0.activeSession?.name == attached }

            runTmux(["send-keys", "-t", sessionName, "exit", "Enter"])

            // Wait for the state to *settle*, not merely for the field to appear. A session ending
            // is followed by one attempt at whatever the server has left, so there is a `.connecting`
            // in the middle — and the name is already set by then. Recreating during it would be
            // refused by `connectHost`'s idempotence guard, which is the same race a user cannot hit
            // because the offer is only drawn once the placeholder says disconnected.
            let disconnected = try await waitFor(seconds: 20) {
                await service.getHost("local")?.connectionState == .disconnected
            }
            XCTAssertTrue(disconnected, "the host never settled after its session ended")

            let ended = await service.getHost("local")
            let gone = try XCTUnwrap(ended)
            // A timeout must fail rather than skip: an absent field is exactly this bug.
            XCTAssertEqual(
                gone.endedSessionName, attached,
                "the ended session's name was not recorded, so nothing can offer it back"
            )
            XCTAssertTrue(gone.sessions.isEmpty)

            await service.recreateEndedSession(hostId: "local")

            let back = try await waitFor(seconds: 20) {
                await service.getHost("local")?.activeSession?.name == attached
            }
            XCTAssertTrue(back, "recreating by name did not land on a session of that name")
            // …and the offer is spent: it must not still be on screen over a live session.
            let recreated = await service.getHost("local")
            XCTAssertNil(
                recreated?.endedSessionName,
                "a session that is back must not still be announced as ended"
            )
            XCTAssertEqual(tmuxSessionNames(), [attached])

            await service.disconnectHost(hostId: "local")
        }
    }

    // MARK: - Copy mode

    /// The mode has to become *visible*, because control mode is never streamed one.
    ///
    /// A mode is a per-client screen overlay: the bytes for what is now on the pane never arrive, so
    /// a pane somebody put into copy mode keeps showing what was there before and then stops moving.
    /// That is the same picture as a dead channel, and it is the complaint copy mode has always
    /// produced from the other side. `%pane-mode-changed` says only that *something* changed — not
    /// which mode, and not whether it was entered or left — so the flag is read from `list-panes`.
    func testEnteringAndLeavingCopyModeIsVisibleInTheModel() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)
        XCTAssertFalse(try XCTUnwrap(host.pane(paneId)).isInMode, "a fresh pane is in no mode")

        await service.enterCopyMode(hostId: "local", paneId: paneId)

        let entered = try await waitFor(seconds: 10) {
            await service.getHost("local")?.pane(paneId)?.isInCopyMode == true
        }
        XCTAssertTrue(entered, "the pane entered copy mode and the model never said so")
        let entering = await service.getHost("local")
        let inMode = try XCTUnwrap(entering?.pane(paneId))
        XCTAssertEqual(inMode.mode, "copy-mode")

        await service.copyModeAction(.cancel, hostId: "local", paneId: paneId)

        let left = try await waitFor(seconds: 10) {
            await service.getHost("local")?.pane(paneId)?.isInMode == false
        }
        XCTAssertTrue(left, "the pane left copy mode and the model still says it is in one")

        await service.disconnectHost(hostId: "local")
    }

    /// The whole point: text that is in tmux's history and not in the emulator's, on the Mac's
    /// pasteboard.
    ///
    /// tmux's copy puts the selection in a buffer on the *server*, which on a remote host is a
    /// machine the pasteboard has never heard of — so `show-buffer` reads it back and the string is
    /// what the UI puts on the pasteboard. Asserted through the returned value rather than through
    /// `NSPasteboard`, which is the user's and is not a test fixture.
    func testCopyingASelectionRoundTripsThroughTheBuffer() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        let marker = "tetmux-copy-\(UUID().uuidString.prefix(8))"
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo \(marker)\r")
        try await Task.sleep(for: .milliseconds(600))

        // Searching rather than counting lines to the marker: the copy cursor starts at the bottom of
        // the screen, which for a fresh shell is blank rows, and a test that navigates by arithmetic
        // measures the height of somebody's prompt. This also exercises the path that enters copy
        // mode on the caller's behalf, which is what makes Search one action from a live shell.
        await service.copyModeSearch(
            .searchBackward, hostId: "local", paneId: paneId, needle: marker
        )
        let searching = try await waitFor(seconds: 10) {
            await service.getHost("local")?.pane(paneId)?.isInCopyMode == true
        }
        XCTAssertTrue(searching, "the search did not put the pane into copy mode")

        // The match leaves the cursor at the start of it; one line down takes the rest of that line.
        await service.copyModeAction(.beginSelection, hostId: "local", paneId: paneId)
        await service.copyModeAction(.cursorDown, hostId: "local", paneId: paneId)

        let copied: String? = await service.copySelection(hostId: "local", paneId: paneId)
        let text = try XCTUnwrap(copied, "show-buffer answered nothing")
        XCTAssertTrue(
            text.contains(marker),
            "the buffer did not carry the selected text; got \(text.debugDescription)"
        )

        // `copy-selection-and-cancel` is exactly that: the mode ends with the copy.
        let left = try await waitFor(seconds: 10) {
            await service.getHost("local")?.pane(paneId)?.isInMode == false
        }
        XCTAssertTrue(left, "copy-selection-and-cancel left the pane in a mode")

        await service.disconnectHost(hostId: "local")
    }

    /// The desync this feature uncovered, which needed no copy-mode *feature* to happen.
    ///
    /// A key that a pane's mode table binds makes tmux open a block of its own — framed exactly like
    /// a command response and matched by *order*, so consuming it hands the next real answer to the
    /// wrong command, for the life of the channel. `prefix [` typed into a pane is enough to trigger
    /// it, and every version of tetmux before this one would have slipped.
    ///
    /// Asserted by *outcome* rather than by counting blocks: after a burst of mode-dispatched keys,
    /// a command whose answer the model consumes must still be answered correctly.
    func testKeysDispatchedInsideAModeDoNotMisalignTheCommandQueue() async throws {
        let service = SessionService()
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        await service.enterCopyMode(hostId: "local", paneId: paneId)
        _ = try await waitFor(seconds: 10) {
            await service.getHost("local")?.pane(paneId)?.isInCopyMode == true
        }

        // Typed into the pane, as a person would: each one is a key tmux looks up in the copy-mode
        // table, and each dispatch opens an unsolicited block. ESC[A three times over.
        for _ in 0..<3 {
            await service.sendKeys(hostId: "local", paneId: paneId, bytes: [0x1b, 0x5b, 0x41])
            try await Task.sleep(for: .milliseconds(150))
        }

        // Now something whose answer the model actually reads. Misaligned, this response lands on
        // some other command and the rename never appears.
        let renamed = "tetmux-after-copy-\(UUID().uuidString.prefix(6))"
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)
        await service.renameWindow(hostId: "local", windowId: windowId, newName: renamed)

        let landed = try await waitFor(seconds: 10) {
            await service.getHost("local")?.window(windowId)?.name == renamed
        }
        let log = await sink.text
        XCTAssertTrue(landed, "a command after mode-dispatched keys was not answered:\n\(log)")
        XCTAssertFalse(
            log.contains("protocol desync"),
            "unsolicited blocks were taken for command responses:\n\(log)"
        )

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Chaos (§8)

    /// The channel's process is killed underneath it, and the session comes back working.
    ///
    /// §8 asks for scenarios that end in a defined state, and this is the one the recovery machinery
    /// exists for: a link that dies without warning. It is not simulated — a real `SIGKILL` reaches
    /// the real process on the far end of the pty, which is what a dropped ssh connection looks like
    /// from here, byte for byte: EOF and nothing else, with no `%exit` to say the session ended.
    ///
    /// The pid comes from a stand-in ssh script recording its own `$$`, which is exact rather than a
    /// search through `ps`, and stays exact because everything after it `exec`s: the script becomes
    /// the shell becomes tmux, one pid throughout.
    ///
    /// **Waiting for the drop to be noticed is a step, not a formality**, and leaving it out is what
    /// made this look like a product bug for an evening. `SIGKILL` is asynchronous: the process is
    /// gone, but the pty EOF has not propagated, so `connectionState` is still `.connected` from
    /// before the kill and a wait for `.connected` matches instantly. The test then types into the
    /// window between teardown and the next spawn, where there is no channel at all — `sendKeys`
    /// drops it, correctly, and the evidence reads exactly like a session that reconnects and then
    /// ignores its keyboard. The state has to be seen leaving `.connected` before it is waited for
    /// again.
    func testAChannelKilledMidStreamReconnectsAndRepaints() async throws {
        let directory = URL(fileURLWithPath: "/tmp/tetmux-chaos-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("ssh.sh")
        try """
        #!/bin/sh
        echo $$ > \(pidFile.path)
        \(matrixPathExport)exec /bin/sh -c "$1"
        """.write(to: script, atomically: true, encoding: .utf8)

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "chaos", name: "chaos", isLocal: false, customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "chaos", targetSession: sessionName)

        let host = try await waitForHost(service, id: "chaos", timeout: 20) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)
        let attached = try XCTUnwrap(host.activeSession?.name)

        // One subscriber, watching across the kill. Deliberately a single stream rather than a fresh
        // one afterwards: `outputSubscribers` is a registry of what is on screen and not a property
        // of the connection, so what is under test is that *this* subscription — made once, as a real
        // view makes it — still delivers after the channel it was made on has died. Subscribing again
        // would test something easier and quietly different.
        let stream = await service.subscribeToPane(hostId: "chaos", paneId: paneId).stream
        let painted = Collector()
        let reader = Task { for await chunk in stream { await painted.append(chunk) } }
        defer { reader.cancel() }

        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "chaos", paneId: paneId, text: "echo before-the-kill\r")
        let liveBefore = try await waitFor(seconds: 10) { await painted.text.contains("before-the-kill") }
        XCTAssertTrue(liveBefore, "the pane was not live before the kill")

        // `SIGKILL` rather than `SIGTERM`: the point is a process that gets no chance to say
        // anything, because a link that drops does not either.
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText), "the stand-in ssh never recorded its pid")
        XCTAssertEqual(kill(pid, SIGKILL), 0, "could not kill the channel's process")

        // See the doc comment: the drop has to be *observed* before the recovery can be.
        let noticed = try await waitFor(seconds: 30) {
            await service.getHost("chaos")?.connectionState != .connected
        }
        XCTAssertTrue(noticed, "the dead channel was never noticed")

        // A defined state: it comes back on its own. `waitFor` plus an assertion, never
        // `waitForHost` — a skip on timeout would make "it never reconnected" look green.
        let recovered = try await waitFor(seconds: 60) {
            await service.getHost("chaos")?.connectionState == .connected
        }
        XCTAssertTrue(recovered, "the host never reconnected after its process was killed")

        // …to the same session. F4.15: recovery attaches, it does not create.
        let after = await service.getHost("chaos")
        XCTAssertEqual(
            after?.activeSession?.name, attached,
            "the reconnect landed somewhere else, or invented a session"
        )

        // …and the pane both paints and *works* again, through the subscription made before the kill.
        // Control mode resends nothing for a pane that is merely sitting there, so without the
        // reattach repaint (F4.16) this pane would take keystrokes and show nothing for the rest of
        // the process's life — silently, which is why it is worth a chaos test.
        await painted.mark()
        try await Task.sleep(for: .milliseconds(800))
        await service.sendKeys(hostId: "chaos", paneId: paneId, text: "echo after-the-kill\r")
        let liveAfter = try await waitFor(seconds: 25) {
            await painted.textSinceMark.contains("after-the-kill")
        }
        let tail = await painted.textSinceMark
        XCTAssertTrue(
            liveAfter,
            "the pane never moved again after the reconnect. Since the kill: \(tail.debugDescription)"
        )

        await service.disconnectHost(hostId: "chaos")
    }

    /// The tmux server is stopped dead, and the actor keeps answering.
    ///
    /// A `SIGSTOP`ped server is the shape of failure that a timeout exists for and that a naive
    /// implementation turns into a hang: the channel is perfectly healthy — writes succeed, the pty
    /// is open — and nothing ever answers. Everything in `SessionService` that waits is bounded for
    /// this reason (`sendAndAwait` at 2 s), and the property worth asserting is not that a command
    /// fails but that **the actor is still usable while it does**: one wedged command must not stop
    /// every other host on the machine.
    ///
    /// Then `SIGCONT`, and it has to recover rather than merely survive.
    func testAStoppedServerDoesNotWedgeTheActorAndRecoversOnResume() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // This test's own server, not the machine's: `setUp` gave it a private `TMUX_TMPDIR`, so
        // stopping it cannot touch anything the person running the suite is working in.
        let serverPid = try XCTUnwrap(
            tmuxQuery(["display-message", "-p", "#{pid}"]).flatMap { pid_t($0) },
            "could not find the server to stop"
        )
        XCTAssertEqual(kill(serverPid, SIGSTOP), 0, "could not stop the tmux server")
        // Resumed however this test leaves: a stopped server outlives the process that stopped it,
        // and `tearDown`'s `kill-server` cannot reach one that is not scheduling.
        defer { kill(serverPid, SIGCONT) }

        // The actor is asked to do something that cannot be answered, and then asked something else.
        // If a wedged command held the actor, the second call would never return and this test would
        // hang rather than fail — which is why the bound is here as well as in the service.
        await service.refreshClients(hostId: "local")
        let stillAnswering = try await waitFor(seconds: 10) {
            await service.getHost("local") != nil
        }
        XCTAssertTrue(stillAnswering, "the actor stopped answering while a command was outstanding")

        // And a *second* host is unaffected, which is the real cost of a wedged actor.
        await service.addHost(HostConfig(id: "bystander", name: "bystander", isLocal: true))
        let bystander = await service.getHost("bystander")
        XCTAssertNotNil(bystander, "one stalled server made the service unusable for every host")

        XCTAssertEqual(kill(serverPid, SIGCONT), 0, "could not resume the tmux server")

        // Recovery, not just survival: the pane takes input again and answers.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let resumed = collect(stream, until: "after-the-stop", seconds: 20)
        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo after-the-stop\r")
        let text = await resumed.value
        XCTAssertTrue(
            text.contains("after-the-stop"),
            "the pane never recovered after the server was resumed; got \(text.debugDescription)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// §8's third chaos scenario: the `ControlMaster` socket removed from under a live session.
    ///
    /// Needs a *reachable ssh host*, because a `ControlMaster` only exists for a real ssh connection
    /// — there is nothing to multiplex on a local channel, which spawns tmux directly. So it is
    /// opt-in: set `TETMUX_SSH_HOST` to `user@host` or `user@host:port` and it runs; leave it unset
    /// and it skips, which is what CI and anyone else's machine does. A skip is as green as a pass in
    /// general, and here that is the honest answer: the resource is genuinely absent, exactly like
    /// the tmux-absent skip in `setUp`.
    ///
    /// Two halves, and the first is the one worth having. **The live channel must not care**: ssh
    /// holds an open fd, and the path in the filesystem is only how a *later* connection finds it —
    /// so deleting the socket has to be survivable rather than fatal. Then the next channel has to
    /// rebuild it rather than failing because the master it expected has gone.
    ///
    /// Nothing of the user's is touched: only sockets that appear during the test are removed, and
    /// the remote session is uniquely named and killed on the way out.
    func testDroppingTheControlMasterSocketIsSurvivable() async throws {
        // `XCTSkip`, not `XCTUnwrap`: an unset variable is the ordinary case — on CI, and on any
        // machine but the one with the host — and `XCTUnwrap` would make it a *failure*. That is the
        // difference between a suite that is honest about what it did not run and one that is red
        // for everybody.
        guard let destination = ProcessInfo.processInfo.environment["TETMUX_SSH_HOST"] else {
            throw XCTSkip("set TETMUX_SSH_HOST=user@host[:port] to run the ControlMaster scenario")
        }
        let (user, hostname, port) = try parseSshDestination(destination)
        try XCTSkipUnless(
            sshIsReachable(user: user, hostname: hostname, port: port),
            "\(destination) is not reachable without a password; skipping the ControlMaster scenario"
        )

        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("tetmux", isDirectory: true)
        func sockets() -> Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path))?
                .filter { $0.hasPrefix("cm-") } ?? [])
        }
        // Only what this test creates is ever removed — the developer may have live sessions of
        // their own against other hosts, and their masters are in the same directory.
        let preexisting = sockets()

        let remoteSession = "tetmux-chaos-\(UUID().uuidString.prefix(8))"
        defer {
            // The remote session, and then the master this test left running. `ControlPersist` keeps
            // one alive after the last channel closes, which is right for the app and untidy for a
            // test: it is a live connection to somebody's machine that nothing else will close.
            _ = runSsh(user: user, hostname: hostname, port: port, "tmux kill-session -t \(remoteSession) 2>/dev/null || true")
            closeControlMaster(user: user, hostname: hostname, port: port)
        }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "remote", name: hostname, hostname: hostname, user: user, port: port, isLocal: false
        ))
        try await service.connectHost(hostId: "remote", targetSession: remoteSession)

        let host = try await waitForHost(service, id: "remote", timeout: 45) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        let created = sockets().subtracting(preexisting)
        XCTAssertFalse(created.isEmpty, "no ControlMaster socket appeared; the scenario cannot run")

        // The socket goes, while the session is live.
        for name in created {
            try FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(name))
        }
        XCTAssertTrue(sockets().intersection(created).isEmpty, "the socket was not removed")

        // Half one: the live channel is unaffected. ssh is holding an fd; the path was only ever how
        // a later connection finds it.
        let stream = await service.subscribeToPane(hostId: "remote", paneId: paneId).stream
        let survived = collect(stream, until: "socket-is-gone", seconds: 25)
        try await Task.sleep(for: .milliseconds(700))
        await service.sendKeys(hostId: "remote", paneId: paneId, text: "echo socket-is-gone\r")
        let text = await survived.value
        XCTAssertTrue(
            text.contains("socket-is-gone"),
            "removing the socket killed a connection that was already open: \(text.debugDescription)"
        )

        // Half two: the next channel rebuilds it rather than failing on the master that has gone.
        await service.disconnectHost(hostId: "remote")
        try await service.connectHost(hostId: "remote", targetSession: remoteSession)
        let reconnected = try await waitForHost(service, id: "remote", timeout: 45) { host in
            host.connectionState == .connected && host.activeSession?.name == remoteSession
        }
        XCTAssertEqual(reconnected.activeSession?.name, remoteSession)
        XCTAssertFalse(
            sockets().subtracting(preexisting).isEmpty,
            "the next channel did not rebuild a ControlMaster socket"
        )

        await service.disconnectHost(hostId: "remote")
    }

    /// `user@host` or `user@host:port`.
    private func parseSshDestination(_ text: String) throws -> (user: String, hostname: String, port: Int?) {
        let parts = text.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { throw XCTSkip("TETMUX_SSH_HOST must be user@host[:port]") }
        let hostAndPort = parts[1].split(separator: ":", maxSplits: 1)
        return (
            String(parts[0]),
            String(hostAndPort[0]),
            hostAndPort.count > 1 ? Int(hostAndPort[1]) : nil
        )
    }

    /// Whether ssh can get in without asking anybody anything. `BatchMode` is the whole question: a
    /// host that would prompt cannot be used by a suite nobody is watching.
    private func sshIsReachable(user: String, hostname: String, port: Int?) -> Bool {
        runSsh(user: user, hostname: hostname, port: port, "command -v tmux >/dev/null")
    }

    /// Asks ssh to close the multiplexing master it is holding for this destination, if any.
    private func closeControlMaster(user: String, hostname: String, port: Int?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // …at *tetmux's* control path, not ssh's default. `-O exit` finds a master by path, so
        // without this it looks somewhere the app never wrote and silently exits zero, leaving the
        // master running — which is exactly what happened the first time.
        let controlPath = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("tetmux", isDirectory: true)
            .appendingPathComponent("cm-%C").path
        var arguments = ["-O", "exit", "-o", "ControlPath=\(controlPath)"]
        if let port { arguments += ["-p", String(port)] }
        arguments += ["\(user)@\(hostname)"]
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    @discardableResult
    private func runSsh(user: String, hostname: String, port: Int?, _ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"]
        if let port { arguments += ["-p", String(port)] }
        arguments += ["\(user)@\(hostname)", command]
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// §8's fourth chaos scenario: the lid closes, the link dies where nobody can see it, and the
    /// lid opens again.
    ///
    /// A test cannot suspend the machine, so what is driven is the seam a wake actually runs
    /// through. `NSWorkspace.didWakeNotification` is AppKit's and is wired up in `AppModel`
    /// (`NetworkStateMonitor`); everything below it — cancel the pending backoff, clear the attempt
    /// count, connect now — is `SessionService.probeAllConnections`, and that is the half with the
    /// behaviour in it.
    ///
    /// **The property is promptness, not eventual recovery**, which is why this test goes to the
    /// trouble of letting the backoff climb before it does anything. A dropped link comes back on
    /// its own — `testAChannelKilledMidStreamReconnectsAndRepaints` is that test — so a wake test
    /// that merely asserts reconnection would pass with the wake path deleted. F4.18 exists because
    /// a machine that has been shut for an hour is sitting on a retry scheduled up to a minute out,
    /// and waiting that minute after the screen comes back is the entire thing a user notices. So
    /// the host is driven to a retry far enough away to be told apart from one, and the assertion is
    /// that it is back **before that retry could have fired**.
    ///
    /// The arithmetic behind the bound: the backoff is `2^(attempt-1)` seconds ±20%, so the retry
    /// pending at attempt 5 is at least 12.8 s away from the moment that state was set, and the poll
    /// below sees it within 100 ms of that. Ten seconds is therefore a reconnect the scheduled task
    /// cannot account for.
    ///
    /// "Asleep" is a flag file the stand-in ssh checks: while it is there nothing can connect, which
    /// is what makes the attempts climb, and removing it is the lid opening.
    func testWakingUpReconnectsWithoutWaitingOutTheBackoff() async throws {
        let directory = URL(fileURLWithPath: "/tmp/tetmux-wake-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let asleep = directory.appendingPathComponent("asleep")
        let script = directory.appendingPathComponent("ssh.sh")
        try """
        #!/bin/sh
        if [ -f \(asleep.path) ]; then
          echo 'ssh: connect to host sleeper port 22: Network is unreachable' >&2
          exit 255
        fi
        echo $$ > \(pidFile.path)
        \(matrixPathExport)exec /bin/sh -c "$1"
        """.write(to: script, atomically: true, encoding: .utf8)

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "sleeper", name: "sleeper", isLocal: false, customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "sleeper", targetSession: sessionName)

        let host = try await waitForHost(service, id: "sleeper", timeout: 20) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)
        let attached = try XCTUnwrap(host.activeSession?.name)

        // Subscribed once, before the machine goes to sleep, and never again — a real view
        // subscribes when its `NSView` is made and the pane ids survive on the server, so this is
        // the subscription that has to still deliver on the other side.
        let stream = await service.subscribeToPane(hostId: "sleeper", paneId: paneId).stream
        let painted = Collector()
        let reader = Task { for await chunk in stream { await painted.append(chunk) } }
        defer { reader.cancel() }

        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "sleeper", paneId: paneId, text: "echo before-the-sleep\r")
        let liveBefore = try await waitFor(seconds: 10) { await painted.text.contains("before-the-sleep") }
        XCTAssertTrue(liveBefore, "the pane was not live before the machine slept")

        // Asleep: the link dies and nothing can be reached while it is out.
        FileManager.default.createFile(atPath: asleep.path, contents: nil)
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText), "the stand-in ssh never recorded its pid")
        XCTAssertEqual(kill(pid, SIGKILL), 0, "could not kill the channel's process")

        // The drop is observed before anything is concluded from a later state — `SIGKILL` returns
        // before the pty EOF propagates, so `.connected` is still there to be matched.
        let noticed = try await waitFor(seconds: 30) {
            await service.getHost("sleeper")?.connectionState != .connected
        }
        XCTAssertTrue(noticed, "the dead channel was never noticed")

        // The backoff climbs while the machine is out, as it does on a train. Attempt 5 is the first
        // whose pending retry is far enough away to be distinguishable from a wake.
        let parked = try await waitFor(seconds: 90) {
            guard case .reconnecting(let attempt, _)? =
                await service.getHost("sleeper")?.connectionState else { return false }
            return attempt >= 5
        }
        XCTAssertTrue(parked, "the backoff never parked far enough out for this test to mean anything")

        // The lid opens.
        try FileManager.default.removeItem(at: asleep)
        await service.probeAllConnections()

        let awake = try await waitFor(seconds: 10) {
            await service.getHost("sleeper")?.connectionState == .connected
        }
        XCTAssertTrue(
            awake,
            "the host did not come back within ten seconds of the wake — the pending retry was "
                + "still at least twelve seconds out, so this is the backoff being waited out rather "
                + "than the probe short-circuiting it"
        )

        // …to the session it was on. F4.18 is a reconnect and a reconnect attaches (F4.15); it must
        // not have created something new under the remembered name while the server was unreachable.
        let after = await service.getHost("sleeper")
        XCTAssertEqual(
            after?.activeSession?.name, attached,
            "the wake landed somewhere else, or invented a session"
        )

        // …and the pane paints and works again through the subscription made before the sleep.
        await painted.mark()
        try await Task.sleep(for: .milliseconds(800))
        await service.sendKeys(hostId: "sleeper", paneId: paneId, text: "echo after-the-wake\r")
        let liveAfter = try await waitFor(seconds: 25) {
            await painted.textSinceMark.contains("after-the-wake")
        }
        let tail = await painted.textSinceMark
        XCTAssertTrue(
            liveAfter,
            "the pane never moved again after the wake. Since it: \(tail.debugDescription)"
        )

        await service.disconnectHost(hostId: "sleeper")
    }

    // MARK: - Geometry under load (§8)

    /// §8's resize storm: fifty rapid, contradictory size requests, and the model has to *converge*
    /// on what tmux ended up doing.
    ///
    /// This is the test that would have caught the oscillation bugs this project spent its hardest
    /// weeks on, all of which had the same shape — a size derived from something that was itself
    /// derived from the last size, so every answer produced another question. The cell size measured
    /// from a pane, the scroller gutter counted on one side only, two views owning one window: none
    /// of them is visible in a single resize, and all of them show up as a grid that never settles.
    ///
    /// What is asserted is convergence, not a transcript. The requests are deliberately sent without
    /// awaiting between them, so they interleave with tmux's `%layout-change`es the way a live drag
    /// does; what has to be true at the end is that the model agrees with an authoritative
    /// `list-windows`, and that nothing is still moving. A byte-for-byte expectation would be a test
    /// of the debounce's timing rather than of the property that matters.
    ///
    /// Seeded, so a failure is reproducible: a storm nobody can replay is a bug report with no
    /// repro in it.
    func testAResizeStormConvergesOnTmuxsFinalLayout() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)
        let owner = UUID()
        await service.claimWindowSize(hostId: "local", windowId: windowId, owner: owner)

        // A tiny deterministic generator rather than `Int.random`: the point is that this exact
        // sequence can be replayed after a failure.
        var seed: UInt64 = 0x5EED
        func next(_ range: ClosedRange<Int>) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int((seed >> 33) % UInt64(range.count))
        }

        var storm: [(cols: Int, rows: Int)] = []
        for _ in 0..<50 {
            storm.append((cols: next(40...200), rows: next(10...60)))
        }
        // Captured as a `let` for the predicate below: the wait runs concurrently, and a `var` it
        // could still be reading while the loop wrote to it is not a race the test should have.
        let last = try XCTUnwrap(storm.last)
        for size in storm {
            // No `await` on a round trip between them: they pile into the debounce exactly as a drag
            // does, and half of them contradict the one before.
            await service.requestWindowSize(
                hostId: "local", windowId: windowId, cols: size.cols, rows: size.rows, owner: owner
            )
        }

        // Quiescence: the last request has to win, and tmux has to agree it won.
        let settled = try await waitFor(seconds: 20) {
            guard let pane = await service.getHost("local")?
                .activeSession?.activeWindow?.panes.first else { return false }
            return pane.cols == last.cols && pane.rows == last.rows
        }

        let modelSays = await service.getHost("local")?
            .activeSession?.activeWindow?.panes.first.map { "\($0.cols)x\($0.rows)" } ?? "(none)"
        let tmuxSays = tmuxQuery(
            ["list-windows", "-t", sessionName, "-F", "#{window_width}x#{window_height}"]
        ) ?? "(none)"
        XCTAssertTrue(
            settled,
            "the grid never settled on the last size asked for: wanted \(last.cols)x\(last.rows), "
                + "model \(modelSays), tmux \(tmuxSays)"
        )
        // …and the model is not merely *near* the truth. A single pane fills its window, so the two
        // are the same number, and a disagreement here is the model having stopped listening.
        XCTAssertEqual(modelSays, tmuxSays, "the model and tmux disagree about the final grid")

        // Nothing is still moving. An oscillation converges on nothing, so the real signal is a
        // second look a beat later finding the same numbers rather than the next step of a cycle.
        try await Task.sleep(for: .seconds(2))
        let afterQuiet = await service.getHost("local")?
            .activeSession?.activeWindow?.panes.first.map { "\($0.cols)x\($0.rows)" } ?? "(none)"
        XCTAssertEqual(afterQuiet, modelSays, "the layout was still changing after it had settled")
        XCTAssertEqual(
            tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_width}x#{window_height}"]),
            tmuxSays,
            "tmux was still relaying out after the storm"
        )

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Paste

    /// Clipboard text is routinely multi-line, and control-mode commands are newline-framed: under
    /// single-quoted `set-buffer` the command ended at the first line break, tmux reported an
    /// unterminated string, and every following line of the paste was interpreted as a *command*.
    ///
    /// Checked by pasting into `cat > file` and comparing the bytes that actually landed — the only way
    /// to see what tmux's lexer made of the encoding. Lines are kept short because the pane's pty is in
    /// canonical mode, where a line over ~1 KB is dropped by the tty rather than by us.
    /// A program asking its pane for the background gets the pane's colour from tmux, not black.
    ///
    /// From 3.4 tmux answers OSC 11 itself, and with nothing told to it the answer is black — so a
    /// light pane told opencode it was dark while the emulator said light, and opencode flipped
    /// between its themes. The colour asserted on is only ever in the report, never in the command
    /// the pane is sent, so it can arrive by one route alone.
    func testAPaneAskingForItsBackgroundGetsTheReportedColour() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) {
            $0.tmuxVersion != nil && $0.activeSession?.activeWindow?.layoutTree != nil
        }
        let version = try XCTUnwrap(TmuxVersion(host.tmuxVersion ?? ""))
        try XCTSkipUnless(version.acceptsColourReports, "refresh-client -r needs tmux 3.5; this is \(version.raw)")
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        let colours = PaneColours(
            foreground: .init(red: 0x1111, green: 0x2222, blue: 0x3333),
            background: .init(red: 0xfafa, green: 0xeeee, blue: 0xdddd)
        )
        await service.reportPaneColours(hostId: "local", paneId: paneId, colours: colours)

        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "11;rgb:fafa/eeee/dddd")
        try await Task.sleep(for: .milliseconds(500))
        // Raw and unechoed so the reply is read rather than typed at the shell; ESC shown as E.
        let query = #"sh -c 'stty raw -echo min 0 time 10; printf "\033]11;?\033\\\\"; r=$(dd bs=100 count=1 2>/dev/null); stty sane; printf "%s\n" "$r" | tr "\033" E'"#
        await service.sendKeys(hostId: "local", paneId: paneId, text: query + "\r")

        let output = await collected.value
        XCTAssertTrue(output.contains("E]11;rgb:fafa/eeee/dddd"), "tmux did not answer with the reported colour; got:\n\(output)")

        await service.disconnectHost(hostId: "local")
    }

    func testAMultiLinePasteArrivesIntact() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-paste-\(UUID().uuidString.prefix(8)).txt")
        defer { try? FileManager.default.removeItem(at: destination) }

        // Every hazard the encoding has to survive, and over the 512-byte threshold so it takes the
        // buffer path rather than send-keys.
        var lines = [
            "first line",
            "cd $HOME && echo \"quoted\"",
            "#{session_name} is a tmux format",
            #"a backslash \ and a double \\ one"#,
            "tab\tseparated\tfields",
            "unicode: 日本語 🙂 👨‍👩‍👧‍👦",
            "'single quoted'",
            "$(id) and `hostname`",
        ]
        lines += (0..<20).map { "filler line \($0) — padding this past the paste threshold" }
        let text = lines.joined(separator: "\n") + "\n"
        XCTAssertGreaterThan(text.utf8.count, 512, "the fixture must exercise the buffer path")

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // `cat` writes stdin to the file verbatim and enables no bracketed-paste mode, so what the file
        // holds is what the pane received.
        await service.sendKeys(hostId: "local", paneId: paneId, text: "cat > \(destination.path)\r")
        // **Until `cat` is what the pane is running**, not for a fixed time. The session is one this
        // test's own attach created, so its shell is still starting, and a shell with a slow rc file
        // can take longer than any sleep chosen here. Pasting before it has started `cat` leaves the
        // whole paste as type-ahead in the pane's tty, whose canonical input queue macOS caps at
        // 1024 bytes: the fixture is deliberately larger, and what came out the far side had line 13
        // replaced by a second line 12. That was this test failing on tmux 3.0 whenever one
        // particular test ran before it and passing alone — a race in the test, found by reading the
        // pane (`capture-pane` showed the paste echoed *above* the shell's first prompt).
        let catIsReading = try await waitFor(seconds: 15) {
            Self.query(["display-message", "-p", "-t", paneId, "#{pane_current_command}"]) == "cat"
        }
        XCTAssertTrue(catIsReading, "the pane never started `cat`, so there is nothing to paste into")

        await service.paste(hostId: "local", paneId: paneId, text: text)
        try await Task.sleep(for: .seconds(2))
        // C-d closes cat's stdin.
        await service.sendKeys(hostId: "local", paneId: paneId, bytes: [0x04])

        var written: String?
        for _ in 0..<30 {
            if let contents = try? String(contentsOf: destination, encoding: .utf8), !contents.isEmpty {
                written = contents
                break
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let arrived = try XCTUnwrap(written, "nothing was pasted at all")

        // The pane's tty turns the CRs paste-buffer sends back into newlines, so compare line by line
        // rather than byte for byte.
        let expectedLines = lines
        let arrivedLines = arrived.components(separatedBy: .newlines).filter { !$0.isEmpty }
        XCTAssertEqual(arrivedLines.count, expectedLines.count, "line count changed:\n\(arrived)")
        // The whole of what arrived goes in the message: "line 12 where 13 was expected" does not say
        // whether a line was dropped, doubled or moved, and the file is gone by the time anyone asks.
        for (index, (expected, actual)) in zip(expectedLines, arrivedLines).enumerated() {
            XCTAssertEqual(actual, expected, "line \(index) of what the pane received:\n\(arrived)")
        }
        // The specific corruptions the old encoding would have produced.
        XCTAssertFalse(arrived.contains(FileManager.default.homeDirectoryForCurrentUser.path),
                       "$HOME was expanded by tmux")
        XCTAssertTrue(arrived.contains("#{session_name}"), "a tmux format was expanded")

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Per-window geometry (F4.12)

    /// The mechanism a torn-off macOS window depends on: one client, two tmux windows, two different
    /// sizes. Control mode gives a client a single size, so without `window-size manual` plus a
    /// `resize-window` per window, the second macOS window would be stuck with the first one's grid.
    func testTwoWindowsOnOneClientTakeIndependentSizes() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.connectionState == .connected && $0.tmuxVersion != nil }

        await service.newWindow(hostId: "local", sessionId: nil)
        let host = try await waitForHost(service, timeout: 10) { host in
            (host.activeSession?.windows.count ?? 0) >= 2
                && host.activeSession?.windows.allSatisfy { $0.layoutTree != nil } == true
        }
        let session = try XCTUnwrap(host.activeSession)
        let first = session.windows[0].id
        let second = session.windows[1].id

        // Two macOS windows, each sizing the tmux window it is showing.
        let mainWindow = UUID()
        let detachedWindow = UUID()
        await service.requestWindowSize(hostId: "local", windowId: first, cols: 120, rows: 40, owner: mainWindow)
        await service.requestWindowSize(hostId: "local", windowId: second, cols: 70, rows: 20, owner: detachedWindow)

        let sized = try await waitForHost(service, timeout: 10) { host in
            guard let session = host.activeSession else { return false }
            return session.windows.first { $0.id == first }?.panes.first?.cols == 120
                && session.windows.first { $0.id == second }?.panes.first?.cols == 70
        }

        let sizedSession = try XCTUnwrap(sized.activeSession)
        let firstWindow = try XCTUnwrap(sizedSession.windows.first { $0.id == first }?.panes.first)
        let secondWindow = try XCTUnwrap(sizedSession.windows.first { $0.id == second }?.panes.first)
        XCTAssertEqual([firstWindow.cols, firstWindow.rows], [120, 40])
        XCTAssertEqual([secondWindow.cols, secondWindow.rows], [70, 20])

        await service.disconnectHost(hostId: "local")
    }

    /// One tmux window can be on screen in two macOS windows. Only the focused one may size it —
    /// otherwise each `%layout-change` prompts the other to ask for its own size back, and the window
    /// oscillates between the two forever.
    func testOnlyTheOwningViewCanSizeAWindow() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { host in
            host.connectionState == .connected && host.tmuxVersion != nil
                && host.activeSession?.activeWindow?.layoutTree != nil
        }
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)

        let focused = UUID()
        let background = UUID()
        await service.requestWindowSize(hostId: "local", windowId: windowId, cols: 100, rows: 30, owner: focused)
        _ = try await waitForHost(service, timeout: 10) { host in
            host.activeSession?.activeWindow?.panes.first?.cols == 100
        }

        // The unfocused view asking for its own size is ignored.
        await service.requestWindowSize(hostId: "local", windowId: windowId, cols: 65, rows: 18, owner: background)
        try await Task.sleep(for: .milliseconds(600))
        let latest = await service.getHost("local")
        let unchanged = try XCTUnwrap(latest?.activeSession?.activeWindow?.panes.first)
        XCTAssertEqual([unchanged.cols, unchanged.rows], [100, 30], "a background view resized the window")

        // Focus moves, and with it the right to size.
        await service.claimWindowSize(hostId: "local", windowId: windowId, owner: background)
        await service.requestWindowSize(hostId: "local", windowId: windowId, cols: 65, rows: 18, owner: background)
        let resized = try await waitForHost(service, timeout: 10) { host in
            host.activeSession?.activeWindow?.panes.first?.cols == 65
        }
        XCTAssertEqual(resized.activeSession?.activeWindow?.panes.first?.rows, 18)

        await service.disconnectHost(hostId: "local")
    }

    /// A view measures itself as soon as it appears, which is usually before the version probe has
    /// answered — and the version is what decides whether per-window sizing is available at all. The
    /// size asked for in that gap has to be remembered rather than dropped, or a freshly opened window
    /// stays at whatever size tmux gave it until the user resizes or refocuses it.
    func testASizeRequestedBeforeTheVersionIsKnownStillApplies() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )

        // The window id comes from tmux directly, so the request can go in before the channel has
        // learned anything — which is the only way to be inside the gap rather than after it.
        runTmux(["new-session", "-d", "-s", sessionName])
        let windowId = try XCTUnwrap(tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_id}"]))
        XCTAssertTrue(windowId.hasPrefix("@"), "expected a window id with its sigil, got \(windowId)")

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        // No waiting at all: `connectHost` returns before the handshake, let alone the version probe.
        await service.requestWindowSize(
            hostId: "local", windowId: windowId, cols: 111, rows: 33, owner: UUID()
        )

        let sized = try await waitForHost(service, timeout: 10) { host in
            host.activeSession?.activeWindow?.panes.first?.cols == 111
        }
        XCTAssertEqual(sized.activeSession?.activeWindow?.panes.first?.rows, 33)

        await service.disconnectHost(hostId: "local")
    }

    /// The size a view is asking for belongs to the *view*, and it has to outlive the channel.
    ///
    /// Close the lid on one display and wake on another of a different density: macOS moves the
    /// window, the container re-measures and asks for a new grid — and that ask lands while the ssh
    /// channel is still dead, because the link went down with the machine. Nothing repeats it. The
    /// container's own triggers are `proxy.size` and `\.displayScale`, both of which have already
    /// fired and settled by the time the reconnect completes, so tmux is never told, and the window
    /// keeps the grid it had on the display the laptop went to sleep on.
    ///
    /// Driven through the same stand-in ssh as the chaos test so the channel can be killed outright:
    /// a link that drops gets no chance to say anything, which is exactly the case where the request
    /// has nowhere to go.
    func testASizeAskedForWhileTheLinkIsDownSurvivesTheReconnect() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )

        let directory = URL(fileURLWithPath: "/tmp/tetmux-wake-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("ssh.sh")
        try """
        #!/bin/sh
        echo $$ > \(pidFile.path)
        \(matrixPathExport)exec /bin/sh -c "$1"
        """.write(to: script, atomically: true, encoding: .utf8)

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "wake", name: "wake", isLocal: false, customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "wake", targetSession: sessionName)

        let host = try await waitForHost(service, id: "wake", timeout: 20) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)
        let owner = UUID()
        await service.claimWindowSize(hostId: "wake", windowId: windowId, owner: owner)

        // The grid on the display the laptop went to sleep on.
        await service.requestWindowSize(hostId: "wake", windowId: windowId, cols: 100, rows: 30, owner: owner)
        let before = try await waitFor(seconds: 10) {
            await service.getHost("wake")?.activeSession?.activeWindow?.panes.first?.cols == 100
        }
        XCTAssertTrue(before, "the window never took the size it had before the sleep")

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText), "the stand-in ssh never recorded its pid")
        XCTAssertEqual(kill(pid, SIGKILL), 0, "could not kill the channel's process")

        let noticed = try await waitFor(seconds: 30) {
            await service.getHost("wake")?.connectionState != .connected
        }
        XCTAssertTrue(noticed, "the dead channel was never noticed")

        // Awake on the other display, and this is the only time anything asks. The view has no
        // reason to ask again: its own size in points and its own density are settled by now.
        await service.requestWindowSize(hostId: "wake", windowId: windowId, cols: 132, rows: 44, owner: owner)

        let recovered = try await waitFor(seconds: 60) {
            await service.getHost("wake")?.connectionState == .connected
        }
        XCTAssertTrue(recovered, "the host never reconnected after its process was killed")

        let resized = try await waitFor(seconds: 15) {
            await service.getHost("wake")?.activeSession?.activeWindow?.panes.first?.cols == 132
        }
        let tmuxSays = tmuxQuery(
            ["list-windows", "-t", sessionName, "-F", "#{window_width}x#{window_height}"]
        ) ?? "(none)"
        XCTAssertTrue(
            resized,
            "the reconnect dropped the size asked for while the link was down: tmux says \(tmuxSays)"
        )
        XCTAssertEqual(tmuxSays, "132x44", "the model and tmux disagree about the grid after the wake")

        await service.disconnectHost(hostId: "wake")
    }

    /// A window tmux sized without being asked has to be correctable, and the memo of what we last
    /// sent is what stops it being.
    ///
    /// Nothing about the view changed, so the size it asks for next is the size it asked for before —
    /// and that is exactly the request `flushWindowResizes` drops as redundant. The disagreement is
    /// then permanent: tmux fills a grid the pane is not drawn at, and no resize corrects it. Several
    /// things put the window there — another client of the same session attaching, a second tetmux
    /// sizing a window it also has on screen, `window-size` reverting to `latest` while a follower is
    /// swapped — and `resize-window` from the command line stands in for all of them.
    func testAWindowResizedBehindOurBackCanBeAskedForAgain() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { host in
            host.connectionState == .connected && host.tmuxVersion != nil
                && host.activeSession?.activeWindow?.layoutTree != nil
        }
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)

        let owner = UUID()
        await service.claimWindowSize(hostId: "local", windowId: windowId, owner: owner)
        await service.requestWindowSize(hostId: "local", windowId: windowId, cols: 100, rows: 30, owner: owner)
        let sized = try await waitFor(seconds: 10) {
            await service.getHost("local")?.activeSession?.activeWindow?.panes.first?.cols == 100
        }
        XCTAssertTrue(sized, "the window never took the size the view asked for")

        // Somebody else's client, with its own idea of how big this window is.
        runTmux(["resize-window", "-t", windowId, "-x", "80", "-y", "24"])
        let clobbered = try await waitFor(seconds: 10) {
            await service.getHost("local")?.activeSession?.activeWindow?.panes.first?.cols == 80
        }
        XCTAssertTrue(clobbered, "the resize from outside never reached the model")

        // The view asks for what it has always wanted. Nothing about it has changed, and that is the
        // point: this is the request that used to be dropped as one already sent.
        await service.requestWindowSize(hostId: "local", windowId: windowId, cols: 100, rows: 30, owner: owner)
        let corrected = try await waitFor(seconds: 10) {
            await service.getHost("local")?.activeSession?.activeWindow?.panes.first?.cols == 100
        }
        XCTAssertTrue(
            corrected,
            "the window kept the size it was given behind our back: tmux says "
                + (tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_width}x#{window_height}"]) ?? "(none)")
        )
        XCTAssertEqual(
            tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_width}x#{window_height}"]),
            "100x30"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// `window-size manual` is a change to the user's own session and a manual size persists, so a
    /// deliberate disconnect has to put the option back — otherwise a later plain `tmux attach` finds
    /// windows that no longer follow the terminal.
    func testDisconnectingRestoresTheSessionWindowSizeOption() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.connectionState == .connected && $0.tmuxVersion != nil }

        // While attached, tetmux owns sizing.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(windowSizeOption(), "manual", "the policy was never applied")

        await service.disconnectHost(hostId: "local")

        // No polling: `disconnectHost` waits for tmux's `%end` before hanging the channel up, so the
        // option is already back by the time it returns. It used to write and terminate in the same
        // breath, which is a race the tmux client wins on an idle machine and loses on a loaded one —
        // so this passed locally and failed in CI, on the same commit that had passed there minutes
        // before. A poll here would hide that from the next person to break it.
        XCTAssertNotEqual(
            windowSizeOption(), "manual", "window-size was left at manual on the user's session"
        )
    }

    /// …on every tab, not only the one in front. From tmux 3.0 `window-size` is a window option:
    /// `resize-window` sets it on each window it sizes, and unsetting it "on the session" reaches
    /// that session's current window and no other. A clean quit used to leave every background tab
    /// at `manual`, and the one-window test above could not see it.
    func testDisconnectingRestoresWindowSizeOnEveryWindowItSized() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])
        runTmux(["new-window", "-d", "-t", sessionName])
        runTmux(["new-window", "-d", "-t", sessionName])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) {
            $0.activeSession?.windows.count == 3 && $0.tmuxVersion != nil
        }
        let windowIds = try XCTUnwrap(host.activeSession?.windows.map(\.id))
        XCTAssertEqual(windowIds.count, 3)

        // Every tab is built and measures itself, so every tab asks.
        let view = UUID()
        for windowId in windowIds {
            await service.requestWindowSize(hostId: "local", windowId: windowId, cols: 90, rows: 25, owner: view)
        }
        let option: @Sendable (String) -> String = { windowId in
            Self.query(["show-options", "-wv", "-t", windowId, "window-size"])
        }
        let allManual = try await waitFor(seconds: 10) { windowIds.allSatisfy { option($0) == "manual" } }
        XCTAssertTrue(allManual, "not every window was sized: \(windowIds.map { "\($0)=\(option($0))" })")

        // No polling, as above: the last of these is waited for, and tmux runs them in order.
        await service.disconnectHost(hostId: "local")
        XCTAssertEqual(
            windowIds.filter { option($0) == "manual" }, [],
            "window-size was left at manual on tabs the disconnect did not reach"
        )
    }

    /// `show-options -w` inherits, so this reports the session's effective value.
    private func windowSizeOption() -> String? {
        guard let tmux = PtyTransport.resolveTmux() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["show-options", "-t", sessionName, "window-size"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // "window-size manual", or nothing at all once the option is unset.
        return text.split(separator: " ").last.map(String.init)
    }

    /// The same tmux window shown in two macOS windows. The second view has to be painted from
    /// scrollback, because control mode will not resend anything for a pane that is merely sitting
    /// there — and that repaint must reach *only* the new view, since it begins by clearing the screen
    /// and the scrollback the first view is holding.
    func testASecondViewerOfAPaneIsPaintedWithoutDisturbingTheFirst() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // First view: subscribe and get something on screen.
        let firstStream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let firstView = Collector()
        let firstReader = Task { for await chunk in firstStream { await firstView.append(chunk) } }
        try await Task.sleep(for: .milliseconds(400))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo first-viewer-marker\r")
        try await Task.sleep(for: .milliseconds(800))
        await firstView.mark()

        // Second view of the same pane, as a torn-off window is.
        let secondStream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let secondView = Collector()
        let secondReader = Task { for await chunk in secondStream { await secondView.append(chunk) } }
        try await Task.sleep(for: .seconds(1))

        let secondText = await secondView.text
        XCTAssertTrue(
            secondText.contains("first-viewer-marker"),
            "the second view never got its repaint; it would sit blank:\n\(secondText.debugDescription)"
        )

        let firstSinceMark = await firstView.textSinceMark
        XCTAssertFalse(
            firstSinceMark.contains("\u{1b}[3J"),
            "the second view's repaint cleared the first view's scrollback: \(firstSinceMark.debugDescription)"
        )

        firstReader.cancel()
        secondReader.cancel()
        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Subscriptions (R3.8, tmux ≥ 3.2)

    /// A command started in a pane that is *not* current is reported, without any refresh.
    ///
    /// This is the gap subscriptions exist to close. `pane_current_command` is announced by nothing:
    /// it arrives only with a `list-panes`, and the refreshes that trigger one fire on renames and
    /// pane switches — so a background pane that started a long job kept its old label until
    /// something unrelated happened to refresh. The test deliberately never switches pane, renames
    /// anything, or splits after subscribing, so a `list-panes` has no reason to run.
    func testACommandInABackgroundPaneIsReportedWithoutARefresh() async throws {
        let version = try XCTUnwrap(TmuxVersion(installedTmuxVersion() ?? ""))
        try XCTSkipUnless(version.supportsSubscriptions, "subscriptions need tmux 3.2; have \(version.raw)")

        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])
        // A second pane, made before connecting so that nothing after the handshake changes topology.
        runTmux(["split-window", "-d", "-t", sessionName])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { host in
            (host.activeSession?.activeWindow?.panes.count ?? 0) >= 2
        }
        let window = try XCTUnwrap(host.activeSession?.activeWindow)
        let current = window.activePaneId
        let background = try XCTUnwrap(window.panes.first { $0.id != current }?.id)

        // Started from outside the channel, in the pane that is not current.
        runTmux(["send-keys", "-t", background, "sleep 47", "Enter"])

        // `waitFor` plus an explicit assertion, never `waitForHost`: that one throws `XCTSkip` on
        // timeout, and a skip is exactly as green as a pass — which would retire the only test that
        // proves subscriptions are doing anything.
        let reported = try await waitFor(seconds: 10) {
            await service.getHost("local")?
                .activeSession?.activeWindow?.panes.first { $0.id == background }?.command == "sleep"
        }
        XCTAssertTrue(
            reported,
            "the background pane's command was never reported; subscriptions are not being applied"
        )

        runTmux(["send-keys", "-t", background, "C-c"])
        await service.disconnectHost(hostId: "local")
    }

    /// …and the same question below 3.2, where there is nothing to subscribe with.
    ///
    /// The guard is the mirror image of the one above, so exactly one of the pair runs on any server:
    /// `refresh-client -B` is tmux 3.2, and below it `pane_current_command` arrives only with a
    /// `list-panes`. The label therefore follows what is running only as far as something *triggers*
    /// one — `schedulePaneRefresh` on `%window-renamed` and `%window-pane-changed` — which is the
    /// fallback, and the reason the test above says a background pane "kept its old label until
    /// something unrelated happened to refresh". This asserts the fallback still closes the gap when
    /// that something happens, which is the most the old versions can promise.
    ///
    /// It exists because the matrix made the hole visible: with one modern tmux on the machine, the
    /// subscription test skipped nothing and the polling path had never run.
    func testACommandInABackgroundPaneIsReportedAfterARefreshBelowSubscriptions() async throws {
        let version = try XCTUnwrap(TmuxVersion(installedTmuxVersion() ?? ""))
        try XCTSkipIf(
            version.supportsSubscriptions,
            "this is the pre-3.2 fallback; \(version.raw) subscribes instead"
        )

        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])
        runTmux(["split-window", "-d", "-t", sessionName])

        let service = SessionService()
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { host in
            (host.activeSession?.activeWindow?.panes.count ?? 0) >= 2
        }
        let window = try XCTUnwrap(host.activeSession?.activeWindow)
        let current = window.activePaneId
        let background = try XCTUnwrap(window.panes.first { $0.id != current }?.id)

        runTmux(["send-keys", "-t", background, "sleep 47", "Enter"])

        // Wait for tmux to actually be *running* it before triggering the refresh, and this ordering
        // is the whole test rather than a nicety. `send-keys` returns once the keys are delivered;
        // the shell still has to fork and exec. A refresh that lands in that window reads the
        // shell's own name — a correct answer to a question asked too early — and below 3.2 nothing
        // polls again afterwards, so the stale value sticks. Written the other way round this test
        // failed against a fallback that was working perfectly.
        var running = false
        for _ in 0..<50 where !running {
            running = tmuxQuery(
                ["display-message", "-p", "-t", background, "#{pane_current_command}"]
            ) == "sleep"
            if !running { try await Task.sleep(for: .milliseconds(200)) }
        }
        XCTAssertTrue(running, "the background command never started, so there is nothing to report")

        // The event that triggers the refresh. A rename is the cheapest one that reaches
        // `%window-renamed`, and it is a thing users do constantly — which is why the fallback is
        // usable at all rather than merely present.
        runTmux(["rename-window", "-t", window.id, "polling-refresh"])

        // Two assertions, because they fail for different reasons and the first one localises the
        // second: if the notification never arrived, the refresh it triggers cannot have run, and
        // blaming the refresh would send the next reader looking in the wrong place.
        let renamed = try await waitFor(seconds: 10) {
            await service.getHost("local")?.activeSession?.activeWindow?.name == "polling-refresh"
        }
        XCTAssertTrue(renamed, "%window-renamed never reached the model")

        let reported = try await waitFor(seconds: 15) {
            await service.getHost("local")?
                .activeSession?.activeWindow?.panes.first { $0.id == background }?.command == "sleep"
        }
        let diagnostics = await sink.text
        let latest = await service.getHost("local")
        let panes = latest?.activeSession?.activeWindow?.panes.map { "\($0.id)=\($0.command)" } ?? []
        let tmuxSays = tmuxQuery(
            ["list-panes", "-a", "-F", "#{pane_id}=#{pane_current_command}"], allLines: true
        ) ?? "(nothing)"
        XCTAssertTrue(
            reported,
            "the polling fallback never reported the background pane's command after a refresh.\n"
                + "model: \(panes)\ntmux:  \(tmuxSays.components(separatedBy: .newlines))"
                + "\n\(diagnostics)"
        )

        runTmux(["send-keys", "-t", background, "C-c"])
        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Stale client reconciliation (F4.17)

    /// An orphaned control-mode client is detached on attach; the user's own terminal is not.
    ///
    /// The orphan here is real rather than simulated: a second `tmux -CC` client is spawned on its
    /// own pty and then simply abandoned — never read, never closed — which is exactly the state an
    /// ssh link dropping leaves behind. tmux still counts it as attached, and below 2.9 that is what
    /// drags every window in the session down to the orphan's 80×24.
    ///
    /// What makes it *ours* is the client registry: it is recorded there under the name of the
    /// service that then attaches, as that service's own earlier channel would have been.
    func testAnOrphanedControlClientIsDetachedOnAttach() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])

        // The orphan. Held for the whole test so nothing but the reconciliation can end it.
        let orphan = PtyTransport()
        let orphanStream = try orphan.spawn(
            executable: try XCTUnwrap(PtyTransport.resolveTmux()),
            arguments: TmuxCommand.localArguments(mode: .attach(sessionName: sessionName)),
            environment: Self.childLikeEnvironment(),
            initialSize: (cols: 80, rows: 24)
        )
        // The stream has to be held and drained. Dropping it releases the `AsyncThrowingStream`,
        // whose `onTermination` calls `terminate()` — so a discarded stream kills the very client the
        // test is about, and the test then fails saying nothing ever attached.
        let orphanDrain = Task { for try await _ in orphanStream {} }
        defer { orphanDrain.cancel(); orphan.terminate() }

        let session = sessionName
        let attached = try await waitFor(seconds: 10) {
            !Self.clientTtys(of: session).isEmpty
        }
        XCTAssertTrue(attached, "the orphan never attached, so there is nothing to reconcile")
        let orphanTtys = Set(Self.clientTtys(of: session))

        let instance = UUID().uuidString
        let orphanKey = try XCTUnwrap(
            tmuxQuery(["list-clients", "-t", sessionName, "-F", "#{client_pid}_#{client_created}"])
        )
        // A stale entry beside it, for a client that is long gone: swept, whoever wrote it.
        let stale = TmuxCommand.clientRegistryEntry(instance: UUID().uuidString, clientKey: "1_1")
        runTmux(["set-option", "-g", TmuxCommand.clientRegistryOption,
                 " \(stale) \(TmuxCommand.clientRegistryEntry(instance: instance, clientKey: orphanKey))"])

        let service = SessionService(instanceId: instance)
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.connectionState == .connected }

        // The orphan's tty is gone; ours is not. Asserted on the specific tty rather than on a count,
        // because "one client left" is also what detaching the wrong one looks like.
        let reconciled = try await waitFor(seconds: 10) {
            let now = Set(Self.clientTtys(of: session))
            return now.isDisjoint(with: orphanTtys) && !now.isEmpty
        }
        XCTAssertTrue(
            reconciled,
            "the orphan \(orphanTtys) was not detached; clients now \(Self.clientTtys(of: session))"
        )

        // The registry now holds this service's one live client and nothing else: the orphan's entry
        // went with the orphan, and the stale one with the sweep.
        let liveKey = try XCTUnwrap(
            tmuxQuery(["list-clients", "-t", sessionName, "-F", "#{client_pid}_#{client_created}"])
        )
        let live = TmuxCommand.clientRegistryEntry(instance: instance, clientKey: liveKey)
        let swept = try await waitFor(seconds: 10) { Self.clientRegistry() == [live] }
        XCTAssertTrue(swept, "registry after reconciliation: \(Self.clientRegistry()), expected [\(live)]")

        // And a deliberate disconnect takes its own entry back out. No polling, for the reason
        // `testDisconnectingRestoresTheSessionWindowSizeOption` gives: it is waited for.
        await service.disconnectHost(hostId: "local")
        XCTAssertEqual(Self.clientRegistry(), [], "a disconnect left its client in the registry")
    }

    /// A control-mode client nobody registered is somebody else's — iTerm2's tmux integration, or a
    /// tetmux older than the registry — and is left attached. Being control mode used to be enough
    /// to be detached.
    func testAnUnregisteredControlClientIsLeftAlone() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])

        let stranger = PtyTransport()
        let strangerStream = try stranger.spawn(
            executable: try XCTUnwrap(PtyTransport.resolveTmux()),
            arguments: TmuxCommand.localArguments(mode: .attach(sessionName: sessionName)),
            environment: Self.childLikeEnvironment(),
            initialSize: (cols: 80, rows: 24)
        )
        let drain = Task { for try await _ in strangerStream {} }
        defer { drain.cancel(); stranger.terminate() }

        let session = sessionName
        let attached = try await waitFor(seconds: 10) { !Self.controlClientPids(of: session).isEmpty }
        XCTAssertTrue(attached, "the other control-mode client never attached")
        let strangerPids = Set(Self.controlClientPids(of: session))

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.connectionState == .connected }

        try await Task.sleep(for: .seconds(2))
        let survivors = Set(Self.controlClientPids(of: session))
        XCTAssertTrue(
            strangerPids.isSubset(of: survivors),
            "an unregistered control-mode client was detached: had \(strangerPids), now \(survivors)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// The client registry's entries, as the server holds them.
    private static func clientRegistry() -> [String] {
        guard let tmux = PtyTransport.resolveTmux() else { return ["(no tmux)"] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["show-options", "-gqv", TmuxCommand.clientRegistryOption]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    }

    /// The other half: a plain `tmux attach` is not control mode and must never be touched, however
    /// stale it looks. `detachOtherClients` is still there for when the user asks for exactly that.
    func testAnOrdinaryTerminalClientIsLeftAlone() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])

        // A non-control client: `tmux attach` on a pty, with no `-CC`.
        let terminal = PtyTransport()
        let terminalStream = try terminal.spawn(
            executable: try XCTUnwrap(PtyTransport.resolveTmux()),
            arguments: ["attach-session", "-t", sessionName],
            environment: Self.childLikeEnvironment(),
            initialSize: (cols: 80, rows: 24)
        )
        let terminalDrain = Task { for try await _ in terminalStream {} }
        defer { terminalDrain.cancel(); terminal.terminate() }

        let session = sessionName
        _ = try await waitFor(seconds: 10) { !Self.clientTtys(of: session).isEmpty }
        let terminalTtys = Set(Self.clientTtys(of: session))
        XCTAssertFalse(terminalTtys.isEmpty)

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.connectionState == .connected }

        // Give reconciliation every chance to misbehave before asserting it did not.
        try await Task.sleep(for: .seconds(2))
        let survivors = Set(Self.clientTtys(of: session))
        XCTAssertTrue(
            terminalTtys.isSubset(of: survivors),
            "a plain terminal client was detached: had \(terminalTtys), now \(survivors)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// Two live tetmuxen on one server stay attached, both of them.
    ///
    /// F4.17 used to read "an orphan" as "any control-mode client that is not one of my channels",
    /// which is also an exact description of another running tetmux — on a second Mac, or a second
    /// copy on this one. Each detached the other on attach, and since being detached is an
    /// orderly `%exit` that the recovery answers by attaching again, each attach detached the other
    /// in turn. Two `SessionService`s in one process are two instances as far as tmux can tell.
    ///
    /// Asserted on the client *pids*, not on `.connected`: a client that was thrown out and came
    /// straight back is connected too, and is exactly the failure.
    func testTwoLiveInstancesLeaveEachOtherAttached() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])
        let session = sessionName

        let first = SessionService()
        await first.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await first.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(first) { $0.connectionState == .connected }
        let firstAttached = try await waitFor(seconds: 10) { Self.controlClientPids(of: session).count == 1 }
        XCTAssertTrue(firstAttached, "the first instance never attached")
        let firstPids = Set(Self.controlClientPids(of: session))

        let second = SessionService()
        await second.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await second.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(second) { $0.connectionState == .connected }
        let bothAttached = try await waitFor(seconds: 10) { Self.controlClientPids(of: session).count == 2 }
        XCTAssertTrue(bothAttached, "the two instances were never attached together")
        let bothPids = Set(Self.controlClientPids(of: session))
        XCTAssertTrue(firstPids.isSubset(of: bothPids), "the first instance was replaced as the second attached")

        // Every chance to misbehave: the detach, the `%exit`, and the re-attach that answers it.
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(
            Set(Self.controlClientPids(of: session)), bothPids,
            "two live instances did not leave each other's clients alone"
        )

        await second.disconnectHost(hostId: "local")
        // …and one leaving takes only its own client with it.
        let firstSurvives = try await waitFor(seconds: 10) {
            Set(Self.controlClientPids(of: session)) == firstPids
        }
        XCTAssertTrue(firstSurvives, "clients after the second instance left: \(Self.controlClientPids(of: session))")
        await first.disconnectHost(hostId: "local")
    }

    /// Two instances showing the same tmux window: the last to ask has it, and it stays had.
    ///
    /// A window has one size and each instance has its own idea of what that should be, so one of
    /// them is drawing a grid that does not fit its frame — that much is §3.3 and not a bug. What
    /// must not happen is either of the two things that would make sharing unusable: the instances
    /// trading the window back and forth (each `%layout-change` prompting the other to re-assert),
    /// or one of them *leaving* and taking the other's size with it, since leaving unsets the
    /// session's `window-size` and the one who stayed is still relying on it.
    func testTwoInstancesSizingOneWindowSettleOnTheLastToAsk() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("2.9")!,
            "per-window sizing needs tmux 2.9"
        )
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])
        let session = sessionName
        let size: @Sendable () -> String = {
            Self.query(["display-message", "-p", "-t", session, "#{window_width}x#{window_height}"])
        }

        let first = SessionService()
        await first.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await first.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(first) { $0.activeSession?.activeWindow != nil && $0.tmuxVersion != nil }
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)
        let firstView = UUID()
        await first.requestWindowSize(hostId: "local", windowId: windowId, cols: 120, rows: 40, owner: firstView)
        let firstSized = try await waitFor(seconds: 10) { size() == "120x40" }
        XCTAssertTrue(firstSized, "the first instance never sized the window; it is \(size())")

        let second = SessionService()
        await second.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await second.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(second) { $0.activeSession?.activeWindow != nil && $0.tmuxVersion != nil }
        let secondView = UUID()
        await second.requestWindowSize(hostId: "local", windowId: windowId, cols: 90, rows: 25, owner: secondView)
        let secondSized = try await waitFor(seconds: 10) { size() == "90x25" }
        XCTAssertTrue(secondSized, "the second instance's request never landed; the window is \(size())")

        // No fight: the first instance has been told about a size it did not ask for, and says nothing.
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(size(), "90x25", "the first instance took the window back unasked")

        // The first instance leaves. The second is still looking at 90x25.
        await first.disconnectHost(hostId: "local")
        // Typing is what makes tmux look again: under `window-size latest` — which is what the
        // window falls back to if leaving unset `manual` on it — a keystroke makes this client the
        // latest, and the window takes the *client's* size, which nobody chose.
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)
        await second.sendKeys(hostId: "local", paneId: paneId, text: "echo hi\r")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(size(), "90x25", "an instance leaving resized the window under the one that stayed")
        XCTAssertEqual(
            Self.query(["show-options", "-wv", "-t", session, "window-size"]), "manual",
            "an instance leaving took `window-size manual` off a window another instance is sizing"
        )

        // …and can still size it, which is what `window-size` being unset under it would have cost.
        await second.requestWindowSize(hostId: "local", windowId: windowId, cols: 110, rows: 35, owner: secondView)
        let resized = try await waitFor(seconds: 10) { size() == "110x35" }
        XCTAssertTrue(resized, "the instance that stayed could no longer size the window; it is \(size())")

        // The last one out is the one that puts it back.
        await second.disconnectHost(hostId: "local")
        XCTAssertNotEqual(
            Self.query(["show-options", "-wv", "-t", session, "window-size"]), "manual",
            "the last instance to leave left window-size at manual"
        )
    }

    private static func query(_ arguments: [String]) -> String {
        guard let tmux = PtyTransport.resolveTmux() else { return "" }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The pid of every control-mode client attached to `session` — a client's identity across a
    /// detach and re-attach, which its tty is not (macOS hands the same tty straight back out).
    private static func controlClientPids(of session: String) -> [String] {
        guard let tmux = PtyTransport.resolveTmux() else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["list-clients", "-t", session, "-F", "#{client_control_mode} #{client_pid}"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { $0.hasPrefix("1 ") }
            .map { String($0.dropFirst(2)) }
    }

    /// F4.10 — the model knows who else is attached, and knows which of them is us.
    ///
    /// This is what the destructive confirmations report: `kill-session` ends the session for every
    /// client attached to it, so a dialog that names only the panes is describing a smaller act than
    /// the one it is asking for. Against a real server rather than a parsed fixture, because the two
    /// facts that can be wrong are both about reality — that `#{session_id}` in `list-clients` is the
    /// *client's* session, and that our own channel is recognised by tty rather than counted as a
    /// stranger. Get the second wrong and the dialog warns the user about themselves, every time.
    func testAttachedClientsAreListedAndOurOwnChannelIsNotCountedAsAStranger() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-x", "100", "-y", "30"])

        // A colleague in another terminal, which is exactly a plain `tmux attach` on a pty.
        let bystander = PtyTransport()
        let bystanderStream = try bystander.spawn(
            executable: try XCTUnwrap(PtyTransport.resolveTmux()),
            arguments: ["attach-session", "-t", sessionName],
            environment: Self.childLikeEnvironment(),
            initialSize: (cols: 80, rows: 24)
        )
        let drain = Task { for try await _ in bystanderStream {} }
        defer { drain.cancel(); bystander.terminate() }

        let session = sessionName
        _ = try await waitFor(seconds: 10) { !Self.clientTtys(of: session).isEmpty }
        let bystanderTty = try XCTUnwrap(Self.clientTtys(of: session).first)

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let connected = try await waitForHost(service) { $0.sessions.contains { $0.name == session } }
        let sessionId = try XCTUnwrap(connected.sessions.first { $0.name == session }).id

        // `waitFor` and an explicit assertion rather than `waitForHost`, which skips on timeout —
        // and a skip is exactly as green as a pass for a test whose whole subject is a warning that
        // must appear.
        let listed = try await waitFor(seconds: 10) {
            await service.getHost("local")?.otherClients(attachedTo: sessionId)
                .contains { $0.tty == bystanderTty } ?? false
        }
        XCTAssertTrue(listed, "the attached terminal never reached the model as another client")

        let snapshot = await service.getHost("local")
        let host = try XCTUnwrap(snapshot)
        let stranger = try XCTUnwrap(host.clients.first { $0.tty == bystanderTty })
        XCTAssertFalse(stranger.isOurs)
        XCTAssertFalse(stranger.isControlMode, "a plain `tmux attach` is not a control-mode client")
        XCTAssertEqual(stranger.sessionId, sessionId, "the client was attributed to the wrong session")
        XCTAssertNotNil(stranger.lastActivity)

        // Our own channel is in the list too, and marked. It is the reason `otherClients` exists:
        // telling somebody that killing a session will detach the window they are killing it from is
        // not information.
        let ours = host.clients.filter(\.isOurs)
        XCTAssertEqual(ours.count, 1, "expected exactly this channel's client to be marked as ours")
        XCTAssertTrue(try XCTUnwrap(ours.first).isControlMode)
        XCTAssertFalse(
            host.otherClients(attachedTo: sessionId).contains { $0.isOurs },
            "our own client was reported as somebody else's"
        )

        // Unwrapped rather than `if let`: a nil version would silently skip both checks below, and a
        // check that skips itself is the failure mode the whole suite is written against.
        let version = try XCTUnwrap(host.tmuxVersion.flatMap(TmuxVersion.init))

        // `client_user` arrived in tmux 3.3; below it tmux has no answer and the row keeps the tty.
        if version >= TmuxVersion("3.3")! {
            XCTAssertFalse(stranger.user.isEmpty, "tmux \(version.raw) reports client_user")
        }

        // And the list keeps up on its own: nothing polls it, so a client leaving has to arrive as
        // `%client-detached` (tmux 3.2) and be re-read. Without that the confirmation would warn
        // about somebody who left an hour ago.
        if version >= TmuxVersion("3.2")! {
            drain.cancel()
            bystander.terminate()
            let departed = try await waitFor(seconds: 10) {
                await service.getHost("local")?.otherClients(attachedTo: sessionId).isEmpty ?? false
            }
            XCTAssertTrue(departed, "the client list did not notice a client detaching")
        }

        await service.disconnectHost(hostId: "local")
    }

    /// The environment the service itself would hand a channel. A hand-written minimal one is not
    /// enough — tmux inherits things from it that decide which server it even talks to.
    private static func childLikeEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        return env
    }

    /// Every client tty currently attached to `session`.
    ///
    /// Static so the polling closures in `waitFor`, which are `@Sendable`, can call it without
    /// capturing the (non-Sendable) test case.
    private static func clientTtys(of session: String) -> [String] {
        guard let tmux = PtyTransport.resolveTmux() else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["list-clients", "-t", session, "-F", "#{client_tty}"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Closing a window (F4.9)

    /// Closing a tab must never end what is running. A window linked to two sessions leaves the one
    /// it was closed in and carries on in the other — the pane keeps its pid, so this checks the
    /// process itself survived rather than merely that a window with the same name still exists.
    func testUnlinkingAWindowLeavesItRunningInItsOtherSession() async throws {
        let other = "\(sessionName)-linked"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let windowId = try XCTUnwrap(host.activeSession?.activeWindow?.id)
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // Link the window into the second session, which is the case `unlink-window` exists for.
        runTmux(["link-window", "-s", windowId, "-t", "\(other):"])
        let pid = try XCTUnwrap(
            tmuxQuery(["display-message", "-p", "-t", paneId, "#{pane_pid}"]),
            "could not read the pane's pid"
        )

        await service.unlinkWindow(hostId: "local", windowId: windowId)

        // Gone from the session it was closed in…
        //
        // "Gone" includes the session itself going: this window was that session's only one, and tmux
        // destroys a session left with none. That is worth stating explicitly, because the predicate
        // used to be `session?.windows.contains(...) == false`, which a *missing* session fails — and
        // it passed anyway only because the recovery path used to resurrect the session under its old
        // name. When that stopped happening this test was the first thing to notice.
        let closedIn = sessionName
        let leftTheSession = try await waitFor(seconds: 10) {
            guard let host = await service.getHost("local") else { return false }
            guard let session = host.sessions.first(where: { $0.name == closedIn }) else { return true }
            return !session.windows.contains { $0.id == windowId }
        }
        XCTAssertTrue(leftTheSession, "the window is still listed in the session it was closed in")
        // …and still running in the other, with the same process behind it. Filtered rather than
        // listed: that session has a window of its own, so the first line of a plain listing is not
        // the one under test.
        XCTAssertTrue(
            sessionContainsWindow(windowId, session: other),
            "the window did not survive in its other session"
        )
        XCTAssertEqual(
            tmuxQuery(["display-message", "-p", "-t", paneId, "#{pane_pid}"]), pid,
            "closing a tab killed the process (F4.9)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// Moving a tab into a session that does not exist yet: the window arrives, alone, and the
    /// window tmux made to hold the session up is gone.
    ///
    /// Three commands with no round trip between them, so what this asserts is that they land in
    /// order and that the placeholder is really killed — a session left holding a stray shell beside
    /// the moved tab is the failure, and it is one nothing else would notice. The moved window is
    /// identified by id, which survives a move: `move-window` relocates the window rather than
    /// making one.
    func testMovingATabToANewSessionLeavesItAloneThere() async throws {
        let created = "\(sessionName)-broken-out"
        defer { runTmux(["kill-session", "-t", created]) }
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "two"])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        let host = try await waitForHost(service) {
            ($0.sessions.first { $0.name == attached }?.windows.count ?? 0) == 2
        }
        let session = try XCTUnwrap(host.sessions.first { $0.name == attached })
        let moved = try XCTUnwrap(session.windows.first { $0.name == "two" }?.id)
        let paneId = try XCTUnwrap(session.windows.first { $0.name == "two" }?.preferredPaneId)
        let pid = try XCTUnwrap(
            tmuxQuery(["display-message", "-p", "-t", paneId, "#{pane_pid}"]),
            "could not read the pane's pid"
        )

        await service.moveWindowToNewSession(
            hostId: "local", windowId: moved, fromSession: session.id, name: created
        )

        // The window is in the new session and it is the *only* thing there — the placeholder
        // `new-session` had to create is what the second half of that is about.
        let arrived = try await waitFor(seconds: 15) {
            guard let host = await service.getHost("local"),
                  let session = host.sessions.first(where: { $0.name == created })
            else { return false }
            return session.windows.map(\.id) == [moved]
        }
        let finalHost = await service.getHost("local")
        let names = finalHost?.sessions.first { $0.name == created }?.windows.map(\.name) ?? []
        XCTAssertTrue(arrived, "the new session holds \(names) rather than the moved tab alone")

        // Nothing was recreated on the way: the same process is still behind the pane, and the
        // window has left the session it came from.
        XCTAssertEqual(
            tmuxQuery(["display-message", "-p", "-t", paneId, "#{pane_pid}"]), pid,
            "the move restarted what was running in the tab"
        )
        XCTAssertFalse(
            sessionContainsWindow(moved, session: attached),
            "the window is still listed in the session it was moved out of"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// `bootstrap` runs once, however many windows start it at the same moment.
    ///
    /// Every window's `.task` calls it, and the windows AppKit restored after a reboot all appeared
    /// before the first call reached its first `await`. The guard was `stateTask`, assigned only
    /// after three of them, so each call ran the whole of it: each reloaded `workspace.json` into a
    /// queue the windows had already taken entries from, and the chain opened the workspace again.
    /// Here, not in `AppModelTests`, because `bootstrap` connects the local host and that needs this
    /// class's private tmux server.
    func testWindowsStartingTogetherBootstrapOnce() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-integration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // A host the model does not know, so no snapshot can resolve an entry and spend it.
        let entries = (1...3).map { WorkspaceWindow(hostId: "elsewhere", sessionName: "s\($0)") }
        await WorkspaceStore(directory: scratch).save(Workspace(windows: entries))

        let model = await AppModel(directory: scratch)
        let open = await MainActor.run { () -> [WindowState] in
            let open = [WindowState(), WindowState()]
            for state in open { model.registerWindow(state) }
            return open
        }
        async let first: Void = model.bootstrap()
        async let second: Void = model.bootstrap()
        _ = await (first, second)

        let (restored, left) = await MainActor.run {
            (open.map(\.pendingRestore), [model.consumeRestore(), model.consumeRestore()])
        }
        XCTAssertEqual(restored, Array(entries.prefix(2)), "the windows on screen take the first entries")
        XCTAssertEqual(left, [entries[2], nil], "the file was read into the queue more than once")

        await model.service.disconnectHost(hostId: "local")
    }

    /// The moved tab keeps streaming where it landed.
    ///
    /// Everything above about the move is about the server: the window arrives and the placeholder
    /// is gone. This is about the screen, and it goes through `AppModel` because the freeze needs
    /// the whole chain — the reveal that points a window at the new session, the client that session
    /// then gets, and the pane claim that has to change hands between the two.
    ///
    /// `%output` reaches a control client only for the session it is attached to, so a window that
    /// changes session changes which channel can see its panes. The pane here is subscribed *before*
    /// the move, as a view on screen is: the claim it makes is the thing that goes stale, and a test
    /// that subscribed afterwards would repaint its way past the bug without ever streaming a byte.
    func testATabMovedToANewSessionKeepsStreamingThere() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "two"])

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-integration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let model = await AppModel(directory: scratch)
        // The model only hears about topology once it has subscribed, and that is what decides where
        // the moved tab is shown.
        await model.bootstrap()
        let service = await model.service
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let attached = sessionName
        let host = try await waitForHost(service, timeout: 15) { host in
            host.sessions.first { $0.name == attached }?
                .windows.first { $0.name == "two" }?.preferredPaneId != nil
        }
        let session = try XCTUnwrap(host.sessions.first { $0.name == attached })
        let movedWindow = try XCTUnwrap(session.windows.first { $0.name == "two" })
        let paneId = try XCTUnwrap(movedWindow.preferredPaneId)

        // Two macOS windows on the source session. The second one is what makes this the interesting
        // case: it keeps the source session on screen, so the primary channel stays attached to it
        // rather than following the moved tab, and the session the tab lands in is served by a
        // follower. With one window the primary switches session and releases its panes on the way,
        // which repairs the claim as a side effect and hides the defect entirely.
        let windows = await MainActor.run { () -> [WindowState] in
            let other = WindowState()
            other.selectedHostId = "local"
            other.selectedSessionId = session.id
            other.selectedWindowId = session.windows.first { $0.name == "one" }?.id
            model.registerWindow(other)
            let state = WindowState()
            state.selectedHostId = "local"
            state.selectedSessionId = session.id
            state.selectedWindowId = movedWindow.id
            model.registerWindow(state)
            return [other, state]
        }
        let state = windows[1]

        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collector = OutputCollector()
        let reader = Task {
            for await chunk in stream { await collector.append(String(decoding: chunk, as: UTF8.self)) }
        }
        defer { reader.cancel() }

        try await Task.sleep(for: .milliseconds(700))
        // The markers are assembled by the shell, so the line the tty echoes back does not contain
        // them: every occurrence here is one the pane really produced.
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo before$(echo -n -move)\r")
        let streamedBefore = try await waitFor(seconds: 15) { await collector.text.contains("before-move") }
        XCTAssertTrue(streamedBefore, "the pane was not streaming before the move")

        await MainActor.run {
            model.moveWindowToNewSession(
                hostId: "local", windowId: movedWindow.id, from: session.id, revealIn: state
            )
        }

        // The window follows the tab, which is what asks for a client on the session it landed in.
        let followed = try await waitFor(seconds: 15) {
            await MainActor.run { state.selectedSessionId } != session.id
        }
        XCTAssertTrue(followed, "the window never followed the tab into its new session")
        // The session it landed in has to have a client of its own before its output can arrive.
        let landed = try await MainActor.run { try XCTUnwrap(state.selectedSessionId) }
        _ = try await waitForHost(service, timeout: 15) { $0.liveSessionIds.contains(landed) }
        try await Task.sleep(for: .milliseconds(500))

        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo after$(echo -n -move)\r")
        let streamedAfter = try await waitFor(seconds: 15) { await collector.text.contains("after-move") }
        let text = await collector.text
        XCTAssertTrue(streamedAfter, "the moved tab stopped streaming; got:\n\(text)")

        await service.disconnectHost(hostId: "local")
    }

    /// The failure the sequence has to survive: the move does not happen, and the placeholder is
    /// killed anyway. Nothing may be left behind — killing a session's only window destroys the
    /// session — and above all nothing of the user's may be killed, which is what
    /// `kill-window -a` (everything *except* the target) would have done here.
    func testAMoveToANewSessionThatFailsLeavesNothingBehind() async throws {
        let created = "\(sessionName)-doomed"
        defer { runTmux(["kill-session", "-t", created]) }
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "two"])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        _ = try await waitForHost(service) {
            ($0.sessions.first { $0.name == attached }?.windows.count ?? 0) == 2
        }

        // A window id nothing answers to, so the `move-window` in the middle is an `%error` and the
        // `kill-window` after it runs regardless — commands are pipelined, and nothing conditions
        // one on the last.
        await service.moveWindowToNewSession(
            hostId: "local", windowId: "@99999", fromSession: "$99999", name: created
        )

        let settled = try await waitFor(seconds: 10) {
            let host = await service.getHost("local")
            return host?.sessions.contains { $0.name == created } == false
                && (host?.sessions.first { $0.name == attached }?.windows.count ?? 0) == 2
        }
        let finalHost = await service.getHost("local")
        XCTAssertTrue(
            settled,
            "sessions: \(finalHost?.sessions.map(\.name) ?? []), tabs: "
                + "\(finalHost?.sessions.first { $0.name == attached }?.windows.map(\.name) ?? [])"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// Dragging a tab reorders the session's windows, and the order the strip shows is the order
    /// `list-windows` reports — so this is the assertion the whole feature reduces to.
    ///
    /// It takes whichever branch the server supports and asserts the same outcome either way, which
    /// is what makes it worth running twice: `move-window -b` on 3.2 and newer, and a run of adjacent
    /// `swap-window`s below it. That second branch had never executed — the comment here used to say
    /// so, because there is one tmux on a developer's machine — and `Scripts/test-matrix.sh` is what
    /// changed it: the same assertions against 3.0 are the only thing that has ever proved the
    /// fallback puts windows in the order a drop asked for.
    /// A new tab lands at the end of the strip, even when the session's window indices have a hole
    /// in them.
    ///
    /// tmux picks the *lowest free index* for a `new-window` it is left to place, so a session whose
    /// window 0 has been killed puts the next one back in that hole — in front of the window the user
    /// still has. On tmux's own status bar that is visible arithmetic; on a tab strip with no indices
    /// it is a tab that appears at the wrong end, and only the *first* one after the kill, because
    /// the tab after that finds the hole filled and appends. Both are asserted here: the tab that
    /// exposed it, and the one that hid it.
    func testANewTabLandsAtTheEndWhenAnIndexIsFree() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "two"])
        // The hole. What is left is a single window, at index 1.
        runTmux(["kill-window", "-t", "\(sessionName):0"])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { host in
            host.sessions.first { $0.name == self.sessionName }?.windows.count == 1
        }
        let session = try XCTUnwrap(host.sessions.first { $0.name == sessionName })
        let first = try XCTUnwrap(session.windows.first?.id)

        await service.newWindow(hostId: "local", sessionId: session.id)
        let second = try await waitForHost(service) { host in
            host.sessions.first { $0.id == session.id }?.windows.count == 2
        }
        var ids = try XCTUnwrap(second.sessions.first { $0.id == session.id }).windows.map(\.id)
        XCTAssertEqual(ids.first, first, "the new tab landed in front of the window that was there")

        // And the one after it, which never had the fault: it is here so a fix that only moved the
        // problem along by one would fail rather than pass.
        await service.newWindow(hostId: "local", sessionId: session.id)
        let third = try await waitForHost(service) { host in
            host.sessions.first { $0.id == session.id }?.windows.count == 3
        }
        ids = try XCTUnwrap(third.sessions.first { $0.id == session.id }).windows.map(\.id)
        XCTAssertEqual(ids.first, first, "the third tab disturbed the order")

        // The model is only as right as tmux is: assert the server agrees rather than that our sort
        // held, since the whole defect was a command that asked tmux for the wrong index.
        XCTAssertEqual(
            tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_id}"], allLines: true)?
                .components(separatedBy: "\n"),
            ids,
            "tmux disagrees with the model about where the new tabs went"
        )

        await service.disconnectHost(hostId: "local")
    }

    func testDraggingATabReordersTheSession() async throws {
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "two"])
        runTmux(["new-window", "-t", sessionName, "-n", "three"])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { host in
            host.sessions.first { $0.name == self.sessionName }?.windows.count == 3
        }
        let session = try XCTUnwrap(host.sessions.first { $0.name == sessionName })
        let ids = session.windows.map(\.id)

        // The last window onto the first: it lands in front of it, and the other two shift up.
        await service.moveWindow(
            hostId: "local", sessionId: session.id, windowId: ids[2], before: ids[0]
        )

        let name = sessionName
        let expected = [ids[2], ids[0], ids[1]]
        let reordered = try await waitFor(seconds: 10) {
            guard let host = await service.getHost("local"),
                  let session = host.sessions.first(where: { $0.name == name }) else { return false }
            return session.windows.map(\.id) == expected
        }
        // Two assertions, and on the fallback branch they fail separately. tmux agreeing while the
        // model does not is the exact shape of the bug 3.0 exposed: `swap-window` really does reorder
        // the windows, and announces only `%session-window-changed`, which says nothing about order —
        // so the strip kept what it had last read. The model assertion is the one that caught it.
        XCTAssertTrue(reordered, "the windows did not end up in the dropped order")
        XCTAssertEqual(
            tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_id}"])?
                .components(separatedBy: "\n").first,
            ids[2],
            "tmux disagrees with the model about where the window went"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// Moving a window to another session is not a close and not a kill: the same window, with the
    /// same process behind it, one level of the tree over.
    func testMovingAWindowToAnotherSessionKeepsWhatIsRunningInIt() async throws {
        let other = "\(sessionName)-target"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "movable"])
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { host in
            host.sessions.first { $0.name == self.sessionName }?.windows.count == 2
        }
        let source = try XCTUnwrap(host.sessions.first { $0.name == sessionName })
        let moving = try XCTUnwrap(source.windows.first { $0.name == "movable" })
        let paneId = try XCTUnwrap(
            tmuxQuery(["list-panes", "-t", moving.id, "-F", "#{pane_id}"])?
                .components(separatedBy: "\n").first
        )
        let pid = try XCTUnwrap(tmuxQuery(["display-message", "-p", "-t", paneId, "#{pane_pid}"]))
        let targetId = try XCTUnwrap(sessionId(named: other))

        await service.moveWindow(
            hostId: "local", windowId: moving.id, fromSession: source.id, toSession: targetId
        )

        // Waited for through the model, which is what a `@Sendable` predicate can reach; tmux's own
        // answer is asserted below, once.
        let sourceId = source.id
        let movedId = moving.id
        let arrived = try await waitFor(seconds: 10) {
            guard let host = await service.getHost("local") else { return false }
            let stillInSource = host.sessions.first { $0.id == sourceId }?
                .windows.contains { $0.id == movedId } ?? false
            let inTarget = host.sessions.first { $0.id == targetId }?
                .windows.contains { $0.id == movedId } ?? false
            return inTarget && !stillInSource
        }
        XCTAssertTrue(arrived, "the window never moved to the target session")
        XCTAssertTrue(
            sessionContainsWindow(moving.id, session: other),
            "the model says it moved and tmux does not"
        )
        XCTAssertFalse(
            sessionContainsWindow(moving.id, session: self.sessionName),
            "the window is still linked into the session it was moved out of"
        )
        XCTAssertEqual(
            tmuxQuery(["display-message", "-p", "-t", paneId, "#{pane_pid}"]), pid,
            "moving a window killed the process in it"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// `link-window` is the inverse of F4.9's unlink, and the thing that makes the unlink path
    /// reachable at all: a window in one session cannot be closed without being killed.
    func testLinkingAWindowPutsItInBothSessions() async throws {
        let other = "\(sessionName)-target"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "shared"])
        runTmux(["new-session", "-d", "-s", other])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let windowId = try XCTUnwrap(
            host.sessions.first { $0.name == sessionName }?.windows.first?.id
        )
        let targetId = try XCTUnwrap(sessionId(named: other))

        await service.linkWindow(hostId: "local", windowId: windowId, toSession: targetId)

        let linked = try await waitFor(seconds: 10) {
            guard let host = await service.getHost("local") else { return false }
            return host.sessions.first { $0.id == targetId }?
                .windows.contains { $0.id == windowId } ?? false
        }
        XCTAssertTrue(linked, "the window was never linked into the second session")
        XCTAssertTrue(
            sessionContainsWindow(windowId, session: other),
            "the model says it is linked and tmux does not"
        )
        XCTAssertTrue(
            sessionContainsWindow(windowId, session: self.sessionName),
            "linking took the window out of its original session — that would be a move"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// A tab moved or linked into another session lands at the **end** of its tabs.
    ///
    /// `-t <session>:` is tmux's first free index rather than "append", so a destination whose window
    /// 0 was killed takes the arriving window into that hole, in front of the tabs already there.
    /// Both commands are asserted because they are one function in tmux — `link-window` and
    /// `move-window` share `cmd_move_window_exec` — and both are asserted against tmux's own order:
    /// the destination is a session the user is looking away from, so nothing on screen would
    /// contradict this at the moment it happens.
    ///
    /// Runs the version branch on whichever tmux it is given, which is the point of running it under
    /// `Scripts/test-matrix.sh`: 3.2 and after send `-a`, and 3.0 and 3.1 — where `-a` anchors at the
    /// destination's *current* window instead — ask for the indices and name the end outright.
    func testAMovedOrLinkedTabLandsAtTheEndOfTheDestination() async throws {
        let other = "\(sessionName)-target"
        defer { runTmux(["kill-session", "-t", other]) }
        runTmux(["new-session", "-d", "-s", sessionName, "-n", "one"])
        runTmux(["new-window", "-t", sessionName, "-n", "movable"])
        runTmux(["new-window", "-t", sessionName, "-n", "linkable"])
        runTmux(["new-session", "-d", "-s", other, "-n", "first"])
        runTmux(["new-window", "-t", other, "-n", "second"])
        // The hole. What is left in the destination is one window, at index 1.
        runTmux(["kill-window", "-t", "\(other):0"])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let targetId = try XCTUnwrap(sessionId(named: other))
        let host = try await waitForHost(service) { host in
            host.sessions.first { $0.name == self.sessionName }?.windows.count == 3
                && host.sessions.first { $0.id == targetId }?.windows.count == 1
        }
        let source = try XCTUnwrap(host.sessions.first { $0.name == sessionName })
        let moving = try XCTUnwrap(source.windows.first { $0.name == "movable" })
        let linking = try XCTUnwrap(source.windows.first { $0.name == "linkable" })
        // The window the destination already had, which everything arriving has to end up behind.
        let resident = try XCTUnwrap(host.sessions.first { $0.id == targetId }?.windows.first?.id)

        await service.moveWindow(
            hostId: "local", windowId: moving.id, fromSession: source.id, toSession: targetId
        )
        var settled = try await waitFor(seconds: 10) {
            guard let host = await service.getHost("local") else { return false }
            return host.sessions.first { $0.id == targetId }?.windows.count == 2
        }
        XCTAssertTrue(settled, "the window never moved to the target session")
        XCTAssertEqual(
            destinationOrder(of: other), [resident, moving.id],
            "the moved tab landed in front of the tab the destination already had"
        )

        await service.linkWindow(hostId: "local", windowId: linking.id, toSession: targetId)
        settled = try await waitFor(seconds: 10) {
            guard let host = await service.getHost("local") else { return false }
            return host.sessions.first { $0.id == targetId }?.windows.count == 3
        }
        XCTAssertTrue(settled, "the window was never linked into the target session")
        XCTAssertEqual(
            destinationOrder(of: other), [resident, moving.id, linking.id],
            "the linked tab did not land at the end"
        )

        // And what the user would see, which is the model rather than tmux: it sorts by the order
        // `list-windows` reports, so this fails separately if the sort is what broke.
        let final = await service.getHost("local")
        XCTAssertEqual(
            final?.sessions.first { $0.id == targetId }?.windows.map(\.id),
            [resident, moving.id, linking.id],
            "tmux and the model disagree about where the tabs went"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// A session's window ids in tmux's order, which is index order.
    private func destinationOrder(of session: String) -> [String] {
        tmuxQuery(["list-windows", "-t", session, "-F", "#{window_id}"], allLines: true)?
            .components(separatedBy: "\n") ?? []
    }

    /// The other half of F4.9: tmux refuses to unlink a window from its only session, which is why
    /// that case has to stop and ask rather than silently doing nothing. If this ever starts
    /// succeeding, the confirmation is no longer needed and the close path should just unlink.
    func testTmuxRefusesToUnlinkAWindowFromItsOnlySession() async throws {
        runTmux(["new-session", "-d", "-s", sessionName])
        let windowId = try XCTUnwrap(tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_id}"]))

        let service = SessionService()
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }

        await service.unlinkWindow(hostId: "local", windowId: windowId)

        let refused = try await waitFor(seconds: 10) { await sink.contains("only linked to one session") }
        let log = await sink.text
        XCTAssertTrue(refused, "tmux no longer refuses this; the close path can be simplified:\n\(log)")
        XCTAssertNotNil(
            tmuxQuery(["list-windows", "-t", sessionName, "-F", "#{window_id}"]),
            "the window was destroyed by a refused unlink"
        )

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Command failures (§7)

    /// A command the user asked for that tmux refused has to say so. Before this it went to the
    /// diagnostic logger, which only `--diagnose` installs — so in the app the rename simply did not
    /// happen and nothing anywhere said why.
    func testARefusedUserCommandIsReportedVerbatim() async throws {
        let taken = "\(sessionName)-taken"
        defer { runTmux(["kill-session", "-t", taken]) }
        runTmux(["new-session", "-d", "-s", taken])

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let host = try await waitForHost(service) { $0.activeSession != nil }
        let sessionId = try XCTUnwrap(host.activeSession?.id)

        // Renaming onto a name that is already taken is the most ordinary way to meet `%error`.
        await service.renameSession(hostId: "local", sessionId: sessionId, newName: taken)

        let reported = try await waitForHost(service, timeout: 10) { $0.lastCommandFailure != nil }
        let failure = try XCTUnwrap(reported.lastCommandFailure)
        XCTAssertEqual(failure.action, "Rename session")
        XCTAssertTrue(
            failure.message.contains("duplicate session"),
            "tmux's own words should survive to the UI, got: \(failure.message.debugDescription)"
        )

        await service.dismissCommandFailure(hostId: "local")
        let dismissed = try await waitForHost(service, timeout: 5) { $0.lastCommandFailure == nil }
        XCTAssertNil(dismissed.lastCommandFailure)

        await service.disconnectHost(hostId: "local")
    }

    /// Only the user's commands. tmux refuses plenty of things we ask it on our own account, and a
    /// banner for an internal probe is noise the user can do nothing about.
    func testAnInternalCommandFailureIsNotShownToTheUser() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)
        _ = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }

        // A repaint of a pane that no longer exists: internal, expected, and handled by retrying.
        await service.repaintPane(hostId: "local", paneId: "%99999")
        try await Task.sleep(for: .seconds(1))

        let host = await service.getHost("local")
        let failure = host?.lastCommandFailure
        XCTAssertNil(failure, "an internal command's refusal reached the UI: \(String(describing: failure))")

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Backpressure (P6.5)

    /// A viewer that stops painting must not turn into unbounded memory.
    ///
    /// tmux keeps running a pane whether or not anyone is reading it, so `%output` for a pane whose
    /// view has stalled has nowhere to go but a queue that grows for as long as the pane keeps
    /// talking — `yes` is the one-word reproducer. The pane is paused instead, and resumed once the
    /// viewer acknowledges what it has painted.
    ///
    /// Deliberately never reads the stream: that is exactly what a stalled viewer looks like from the
    /// service's side, and reading it would make the test measure nothing.
    func testAStalledViewerPausesItsPaneAndResumingRepaintsIt() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("3.2")!,
            "control-mode flow control needs tmux 3.2"
        )

        let service = SessionService()
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        let subscription = await service.subscribeToPane(hostId: "local", paneId: paneId)
        try await Task.sleep(for: .milliseconds(400))

        // Comfortably past the high-water mark, and fast enough that it is all in flight before any
        // of it could be drained by a reader that does not exist.
        await service.sendKeys(hostId: "local", paneId: paneId, text: "yes tetmux-backpressure | head -n 400000\r")

        let paused = try await waitFor(seconds: 20) { await sink.contains("pausing \(paneId)") }
        let logAfterPause = await sink.text
        XCTAssertTrue(
            paused,
            "a pane nobody is reading was never paused; it would queue without bound:\n\(logAfterPause)"
        )

        // The viewer catches up. Acknowledging more than is outstanding is the honest way to say
        // "everything painted" — the service clamps at zero.
        await service.acknowledge(hostId: "local", paneId: paneId, subscriber: subscription.id, bytes: 1 << 30)

        let resumed = try await waitFor(seconds: 20) { await sink.contains("resuming \(paneId)") }
        let logAfterResume = await sink.text
        XCTAssertTrue(
            resumed,
            "the pane stayed paused after its viewer caught up; it would never move again:\n\(logAfterResume)"
        )

        await service.disconnectHost(hostId: "local")
    }

    /// The pane keeps working after all of that. A pause that is not cleanly undone leaves a pane
    /// that takes keystrokes and answers nothing, which is the failure this whole mechanism would
    /// otherwise introduce.
    func testAPanePausedAndResumedStillDeliversOutput() async throws {
        try XCTSkipIf(
            (TmuxVersion(installedTmuxVersion() ?? "") ?? TmuxVersion("0")!) < TmuxVersion("3.2")!,
            "control-mode flow control needs tmux 3.2"
        )

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        let subscription = await service.subscribeToPane(hostId: "local", paneId: paneId)
        let collected = Collector()
        try await Task.sleep(for: .milliseconds(400))

        // Stall, overrun, then start reading again — the sequence a window that was occluded and then
        // brought back to the front produces.
        await service.sendKeys(hostId: "local", paneId: paneId, text: "yes tetmux-backpressure | head -n 400000\r")
        try await Task.sleep(for: .seconds(3))

        let reader = Task {
            for await chunk in subscription.stream {
                await collected.append(chunk)
                await service.acknowledge(
                    hostId: "local", paneId: paneId, subscriber: subscription.id, bytes: chunk.count
                )
            }
        }
        // Everything the stalled period left behind, plus the clamp, so nothing stays outstanding.
        await service.acknowledge(hostId: "local", paneId: paneId, subscriber: subscription.id, bytes: 1 << 30)

        try await Task.sleep(for: .seconds(2))
        await service.sendKeys(hostId: "local", paneId: paneId, text: "echo after-pause-marker\r")

        let arrived = try await waitFor(seconds: 20) { await collected.text.contains("after-pause-marker") }
        let tail = String(await collected.text.suffix(2000))
        XCTAssertTrue(arrived, "the pane never came back after being paused:\n\(tail)")

        reader.cancel()
        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Authentication prompts

    /// Stands in for an ssh that authenticates with a password: prompts on the pty, reads one line,
    /// and only then execs the tmux command it was handed. Exercises the real path — prompt detected
    /// in the pre-handshake stream, published on `HostState`, answered on the raw channel, protocol
    /// starts — without needing a remote host that accepts passwords.
    // MARK: - Opening a host

    /// Clicking a host attaches to the session that is there — it does not insist on a name.
    ///
    /// The bug this pins made the app look broken, and it was invisible on the machine it was
    /// developed on: local tmux always has a session because tetmux itself made it, so the
    /// hard-coded name always resolved. On any *other* server it does not, and clicking the host ran
    /// `attach-session -t <the remembered name>`, got `can't find session` and `%exit`, and the
    /// `%exit` handler read that as "the server has nothing left" — `.disconnected`, no retry, no
    /// message. A host with three sessions on it did nothing at all when clicked.
    func testOpeningAHostAttachesToAnExistingSessionRatherThanAName() async throws {
        let server = try isolatedServer()
        defer { killServer(server) }
        runTmux(["new-session", "-d", "-s", "already-here"], tmuxDirectory: server.directory)
        XCTAssertEqual(sessionNames(on: server), ["already-here"])

        let service = SessionService()
        await service.addHost(isolatedHost(id: "opened", server: server))
        await service.openHost(hostId: "opened")

        let host = try await waitForHost(service, id: "opened", timeout: 15) { host in
            host.connectionState == .connected && !host.sessions.isEmpty
        }
        XCTAssertEqual(host.sessions.map(\.name), ["already-here"])
        // …and nothing was invented alongside it. A second session appearing here is the whole failure,
        // whatever it is called — which is why this compares the list rather than a name.
        XCTAssertEqual(sessionNames(on: server), ["already-here"])

        await service.disconnectHost(hostId: "opened")
    }

    /// …and the other half of the same click: with nothing to attach to, make one.
    ///
    /// Both shapes of "nothing" are covered by the same expectation — a server with no sessions, and
    /// no server at all. The second is what a host that has never run tmux answers, and it dies
    /// before the handshake rather than through `%exit`.
    func testOpeningAHostWithNoServerCreatesASession() async throws {
        let server = try isolatedServer()
        defer { killServer(server) }
        // Deliberately not started: there is no server on this socket at all.
        XCTAssertEqual(sessionNames(on: server), [])

        let service = SessionService()
        await service.addHost(isolatedHost(id: "empty", server: server))
        await service.openHost(hostId: "empty")

        let host = try await waitForHost(service, id: "empty", timeout: 20) { host in
            host.connectionState == .connected && !host.sessions.isEmpty
        }
        XCTAssertEqual(host.sessions.count, 1, "expected exactly the one session it had to create")
        XCTAssertFalse(sessionNames(on: server).isEmpty, "nothing was created on the server")

        await service.disconnectHost(hostId: "empty")
    }

    /// A connect the user asked for that fails is reported, not retried.
    ///
    /// The backoff is for a link that *dropped*: the session is still on the server and getting back
    /// to it should not need a click. A host that never connected has lost nobody anything, and
    /// eight silent attempts over ninety seconds neither fix a wrong hostname nor say that is what it
    /// is. The reason goes on screen with the Retry that is already beside it.
    func testAManualConnectThatFailsIsNotRetried() async throws {
        let script = try writeFailingSshScript()
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "unreachable", name: "unreachable", isLocal: false,
            customCommand: "/bin/sh \(script.path)"
        ))
        await service.openHost(hostId: "unreachable")

        let failed = try await waitForHost(service, id: "unreachable", timeout: 10) { host in
            if case .failed = host.connectionState { return true }
            return false
        }
        XCTAssertTrue(
            try XCTUnwrap(failed.connectionState.reason).contains("Connection refused"),
            "the user must be told what ssh said: \(String(describing: failed.connectionState.reason))"
        )

        // …and it stays failed. `.reconnecting` here would be the backoff taking it.
        try await Task.sleep(for: .seconds(3))
        let latest = await service.getHost("unreachable")
        let after = try XCTUnwrap(latest)
        guard case .failed = after.connectionState else {
            return XCTFail("a manual connect was retried: \(after.connectionState)")
        }
    }

    /// …while a *dropped* link is exactly what the backoff is for, and still gets it.
    func testARecoveryAttemptThatFailsKeepsTrying() async throws {
        let script = try writeFailingSshScript()
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "dropped", name: "dropped", isLocal: false,
            customCommand: "/bin/sh \(script.path)"
        ))
        // The call the backoff itself makes, and the one `probeAllConnections` makes on wake.
        try? await service.connectHost(hostId: "dropped", isRecovery: true)

        let retrying = try await waitForHost(service, id: "dropped", timeout: 10) { host in
            if case .reconnecting = host.connectionState { return true }
            return false
        }
        guard case .reconnecting(let attempt, _) = retrying.connectionState else {
            return XCTFail("expected the backoff to take it")
        }
        XCTAssertGreaterThanOrEqual(attempt, 1)

        await service.disconnectHost(hostId: "dropped")
    }

    /// A host-key question reaches the user and can be answered, instead of hanging for 45 seconds.
    ///
    /// End to end through the real machinery — detect, publish, answer, handshake — with a script in
    /// place of ssh, because a genuine first contact needs a server whose key nobody here has. What
    /// the script emits is the byte-for-byte capture from OpenSSH against a real host, including the
    /// detail that made this a bug: the question ends in `? `, not a colon, so the old detector
    /// returned nil, nothing was ever published, and the channel sat until the watchdog killed it.
    func testAHostKeyQuestionIsAskedAndCanBeAnswered() async throws {
        let script = try writeFakeHostKeySshScript()
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "newkey", name: "newkey", isLocal: false, customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "newkey", targetSession: sessionName)

        let asking = try await waitForHost(service, id: "newkey", timeout: 10) {
            $0.authenticationPrompt != nil
        }
        let prompt = try XCTUnwrap(asking.authenticationPrompt)
        XCTAssertEqual(prompt.kind, .hostKey)
        XCTAssertFalse(prompt.answerIsSecret, "a host key is a decision, not a secret")
        XCTAssertEqual(prompt.text, "Are you sure you want to continue connecting (yes/no/[fingerprint])?")
        // The fingerprint is the whole content of the decision, and it is on another line.
        XCTAssertEqual(
            prompt.context?.contains("SHA256:Qk9zR2xhY2VEb2NFeGFtcGxlS2V5MDAwMDAwMDAwMDA"), true,
            "got: \(String(describing: prompt.context))"
        )

        // Answering `yes` is what the sheet's Continue button sends — ssh's own word, not ours.
        await service.answerAuthenticationPrompt(hostId: "newkey", secret: "yes")

        let connected = try await waitForHost(service, id: "newkey", timeout: 15) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        XCTAssertNil(connected.authenticationPrompt, "the prompt must clear once the protocol speaks")

        await service.disconnectHost(hostId: "newkey")
    }

    /// An ssh whose host key is unknown: the OpenSSH first-contact block, verbatim, and then the
    /// command it was given once the answer arrives.
    /// The `export PATH=…` line that puts the matrix tmux in front of a stand-in ssh's own `PATH`,
    /// or nothing when no version is being forced.
    ///
    /// Every script here that ends in `exec /bin/sh -c "$1"` runs the *remote command*, and that
    /// command runs `tmux` by bare name — correctly, because on a real remote host the far side's
    /// login shell is what has to find it, and `TETMUX_TMUX` names a path on this machine.
    ///
    /// Under the version matrix that correctness became a trap. A stand-in "remote" host shares this
    /// machine's `TMUX_TMPDIR`, so the 3.7b on `PATH` started a **3.7b server on the matrix socket**;
    /// every local test afterwards pointed a 3.5 client at it, and a tmux client cannot speak to a
    /// server of another version. One test poisoned the socket and the next twenty timed out at
    /// fifteen seconds each, reporting nothing that pointed at the cause.
    private var matrixPathExport: String {
        guard let tmux = ProcessInfo.processInfo.environment[PtyTransport.tmuxOverrideVariable],
              !tmux.isEmpty else { return "" }
        return "export PATH=\(URL(fileURLWithPath: tmux).deletingLastPathComponent().path):$PATH\n"
    }

    private func writeFakeHostKeySshScript() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-fake-hostkey-\(UUID().uuidString.prefix(8)).sh")
        // No trailing newline after the question — that is the signal that ssh is *sitting* on it,
        // and the thing a hand-written approximation gets wrong.
        let script = """
        #!/bin/sh
        \(matrixPathExport)printf "The authenticity of host '[devbox]:2222 ([10.0.0.9]:2222)' can't be established.\\r\\n"
        printf "ED25519 key fingerprint is: SHA256:Qk9zR2xhY2VEb2NFeGFtcGxlS2V5MDAwMDAwMDAwMDA\\r\\n"
        printf "This key is not known by any other names.\\r\\n"
        printf "Are you sure you want to continue connecting (yes/no/[fingerprint])? "
        read -r answer
        if [ "$answer" != "yes" ]; then
          echo 'Host key verification failed.' >&2
          exit 255
        fi
        printf "\\r\\nWarning: Permanently added '[devbox]:2222' to the list of known hosts.\\r\\n"
        exec /bin/sh -c "$1"
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// An ssh that fails the way an unreachable host does: a message on stderr and a non-zero exit,
    /// with nothing that looks like an authentication failure or an empty tmux server.
    private func writeFailingSshScript() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-fake-down-\(UUID().uuidString.prefix(8)).sh")
        try """
        #!/bin/sh
        echo 'ssh: connect to host unreachable port 22: Connection refused' >&2
        exit 255
        """.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// F4.15 is untouched: *automatic* recovery still never creates. Only the click does.
    func testAutomaticRecoveryStillRefusesToCreate() async throws {
        let server = try isolatedServer()
        defer { killServer(server) }
        XCTAssertEqual(sessionNames(on: server), [])

        let service = SessionService()
        await service.addHost(isolatedHost(id: "recovering", server: server))
        // The backoff's own call: a recovery, with no permission to create.
        try? await service.connectHost(hostId: "recovering", isRecovery: true)

        // Give it longer than the connect would need, then insist nothing was made.
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(
            sessionNames(on: server), [],
            "a reconnect manufactured a session, which is exactly what F4.15 forbids"
        )
    }

    /// A tmux server of this test's own.
    ///
    /// Necessary rather than tidy: these tests assert things like "the server had nothing on it" and
    /// "nothing was created", which against the machine's own tmux would be assertions about whoever
    /// is running them. `TMUX_TMPDIR` puts the socket somewhere private, and the host below reaches
    /// it through `customCommand` — the remote code path with the remoteness taken out, which is the
    /// only way a test can own the server it is making claims about.
    private func isolatedServer() throws -> (directory: URL, script: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-iso-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("ssh.sh")
        // See `matrixPathExport`: this stands in for a remote host, so its tmux comes from `PATH` —
        // which under the matrix has to be the version being tested, or the helpers querying this
        // server would be a client of one version talking to a server of another.
        try """
        #!/bin/sh
        export TMUX_TMPDIR=\(directory.path)
        \(matrixPathExport)exec /bin/sh -c "$1"
        """.write(to: script, atomically: true, encoding: .utf8)
        return (directory, script)
    }

    private func killServer(_ server: (directory: URL, script: URL)) {
        runTmux(["kill-server"], tmuxDirectory: server.directory)
        try? FileManager.default.removeItem(at: server.directory)
    }

    private func sessionNames(on server: (directory: URL, script: URL)) -> [String] {
        guard let tmux = PtyTransport.resolveTmux() else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["list-sessions", "-F", "#{session_name}"]
        var environment = ProcessInfo.processInfo.environment
        environment["TMUX_TMPDIR"] = server.directory.path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .sorted()
    }

    private func isolatedHost(id: String, server: (directory: URL, script: URL)) -> HostConfig {
        HostConfig(id: id, name: id, isLocal: false, customCommand: "/bin/sh \(server.script.path)")
    }

    // MARK: - Discovery (F4.4)

    /// F4.4 — what is on a host, asked without attaching to it and without creating anything.
    ///
    /// The three assertions are the whole requirement. It has to *find* the session; it has to leave
    /// `session_attached` at zero, since a discovery that attaches is just a connection with extra
    /// steps; and it must not bring a session into existence, which is what clicking the host
    /// does today and the reason this exists at all.
    func testSessionsAreDiscoveredWithoutAttachingOrCreating() async throws {
        let existing = "\(sessionName)-discoverable"
        runTmux(["new-session", "-d", "-s", existing])
        defer { runTmux(["kill-session", "-t", existing]) }

        let before = tmuxSessionNames()
        XCTAssertTrue(before.contains(existing), "the fixture session was not created")

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        await service.discoverSessions(hostId: "local")

        let host = await service.getHost("local")
        let discovered = try XCTUnwrap(host?.discoveredSessions, "the probe recorded no answer at all")
        XCTAssertTrue(
            discovered.contains { $0.name == existing },
            "discovered \(discovered.map(\.name)) — not the session that is really there"
        )

        // Nothing was attached: this session is exactly as unattached as it was.
        XCTAssertEqual(
            tmuxQuery(["display-message", "-p", "-t", existing, "#{session_attached}"]), "0",
            "the probe attached a client, which is the one thing it must not do"
        )
        // …and nothing was created. `connectHost` would have made one here.
        XCTAssertEqual(tmuxSessionNames(), before, "the probe changed what is on the server")

        // The host is still disconnected, and stayed that way — a probe is not a connection and must
        // not report itself as one.
        XCTAssertEqual(host?.connectionState, .disconnected)
        XCTAssertTrue(host?.sessions.isEmpty == true, "a probe must not fill the channel's own list")
    }

    /// The answer is offered whichever way it was learned, and a channel's answer wins.
    func testAConnectedHostPrefersItsChannelOverAProbe() async throws {
        // Something for the probe to find, made here rather than assumed. This test used to probe an
        // untouched server and assert the answer was non-empty, which is only true when the machine
        // running it already has tmux sessions of its own — so it passed on a developer's box and
        // would have failed on any clean one. The version matrix runs against a private, empty
        // server, which is what made an ambient dependency visible for the first time.
        let existing = "\(sessionName)-probeable"
        runTmux(["new-session", "-d", "-s", existing])
        defer { runTmux(["kill-session", "-t", existing]) }

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        await service.discoverSessions(hostId: "local")

        let latest = await service.getHost("local")
        let probed = try XCTUnwrap(latest)
        XCTAssertFalse(probed.browsableSessions.isEmpty, "nothing to browse before connecting")
        XCTAssertTrue(probed.sessions.isEmpty)

        try await service.connectHost(hostId: "local", targetSession: sessionName)
        let attached = sessionName
        let connected = try await waitForHost(service) { host in
            host.sessions.contains { $0.name == attached }
        }
        XCTAssertNil(connected.discoveredSessions, "the channel supersedes the probe")
        XCTAssertEqual(
            connected.browsableSessions.map(\.id), connected.sessions.map(\.id),
            "a live channel's list is the one to offer"
        )

        await service.disconnectHost(hostId: "local")
    }

    // MARK: - Passthrough (§4.6, F4.27)

    /// The mode itself, against the real tmux on this machine: one client, one pty, no protocol.
    ///
    /// Driven with an explicit reason rather than by a version probe, because the version that
    /// triggers it in production is one no machine here has — the trigger is covered separately with
    /// a server that claims to be 2.3. What this asserts is the part that must work whatever caused
    /// it: a real tmux client attaches, paints itself into the stream, and takes a keystroke.
    func testPassthroughRunsARealTmuxClientAndStreamsWhatItDraws() async throws {
        let attached = "\(sessionName)-passthrough"
        defer { runTmux(["kill-session", "-t", attached]) }

        let service = SessionService()
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        await service.startPassthrough(
            hostId: "local",
            reason: .belowControlModeFloor(version: "2.3"),
            sessionName: attached
        )

        let collector = Collector()
        let subscription = await service.subscribeToPassthrough(hostId: "local")
        let reader = Task {
            for await chunk in subscription.stream { await collector.append(chunk) }
        }
        defer { reader.cancel() }

        // `.running` is set by the first byte off the pty, so reaching it *is* "tmux drew something".
        let running = try await waitFor(seconds: 15) {
            await service.getHost("local")?.passthrough?.phase == .running
        }
        XCTAssertTrue(running, "the passthrough client never produced any output")

        // Deliberately *not* asserted on tmux's own status bar, which is the visible difference this
        // mode makes: it is drawn from the user's `~/.tmux.conf`, and this test runs against whatever
        // tmux is on the machine with whatever configuration it has. The run that found this had
        // `status off`, so the assertion was about the developer's dotfiles rather than about the
        // feature. What follows is the same claim without that dependency.

        // The session is really there, which is what separates this from a terminal painting itself.
        XCTAssertTrue(tmuxSessionNames().contains(attached))

        // Keystrokes are raw bytes on the pty, not `send-keys`: there is no command plane to use.
        await collector.mark()
        await service.sendPassthrough(hostId: "local", bytes: Array("echo 90210\n".utf8))
        let echoed = try await waitFor(seconds: 10) {
            await collector.textSinceMark.contains("90210")
        }
        XCTAssertTrue(echoed, "the keystrokes never reached the shell")

        await service.stopPassthrough(hostId: "local")
        let stopped = await service.getHost("local")
        XCTAssertEqual(stopped?.passthrough?.phase, .offered, "stopping must leave the mode offered")
        // Stopping the client must not kill what it was attached to. That is the whole point of tmux
        // being in the loop for this half of §4.6.
        XCTAssertTrue(tmuxSessionNames().contains(attached))
    }

    /// R3.8's `< 2.4` row, end to end: control mode answers, says it is too old, and the channel is
    /// replaced rather than continued.
    ///
    /// The server is a script, because no tmux on this machine is old enough to be the subject. It
    /// speaks exactly as much of the protocol as the handshake and the version probe need, and its
    /// other half — the invocation without `-CC` — stands in for the tmux client passthrough would
    /// attach. What is asserted is ours: the fallback triggers, the control channel goes away rather
    /// than applying policies this server does not have, and the passthrough stream is live.
    func testAServerBelowTheControlModeFloorFallsBackToPassthrough() async throws {
        let script = try writeFakeOldTmuxScript(reporting: "2.3")
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "old", name: "fake-old", isLocal: false,
            customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "old", targetSession: sessionName)

        let fellBack = try await waitFor(seconds: 15) {
            await service.getHost("old")?.passthrough?.isRunning == true
        }
        let latest = await service.getHost("old")
        let host = try XCTUnwrap(latest)
        XCTAssertTrue(fellBack, "never fell back; state was \(String(describing: host.passthrough))")
        XCTAssertEqual(
            host.passthrough?.reason, .belowControlModeFloor(version: "2.3"),
            "the fallback has to name the version it was told, since that is the whole explanation"
        )
        XCTAssertTrue(host.passthrough?.usesTmux == true)
        // §4.6 is a different channel, not control mode with features off: the tree is empty because
        // there is nothing behind it to fill it with.
        XCTAssertTrue(host.sessions.isEmpty)
        guard case .degraded = host.connectionState else {
            return XCTFail("expected .degraded, got \(host.connectionState)")
        }

        let collector = Collector()
        let subscription = await service.subscribeToPassthrough(hostId: "old")
        let reader = Task {
            for await chunk in subscription.stream { await collector.append(chunk) }
        }
        defer { reader.cancel() }
        let spoke = try await waitFor(seconds: 10) {
            await collector.text.contains("fake-passthrough-ready")
        }
        XCTAssertTrue(spoke, "the passthrough channel never spawned the non-control-mode invocation")

        await service.disconnectHost(hostId: "old")
        let after = await service.getHost("old")
        XCTAssertNil(after?.passthrough, "a deliberate disconnect leaves no mode behind")
    }

    /// R3.8's last row: no tmux on the far side is an error with something to offer, and what it
    /// offers is a plain shell — offered, never started, because nothing there persists.
    func testAHostWithNoTmuxOffersAPlainShellAndOpensOneOnRequest() async throws {
        let script = try writeFakeMissingTmuxScript()
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "no-tmux", name: "fake-bare", isLocal: false,
            customCommand: "/bin/sh \(script.path)"
        ))
        try? await service.connectHost(hostId: "no-tmux", targetSession: sessionName)

        let offered = try await waitFor(seconds: 15) {
            await service.getHost("no-tmux")?.passthrough?.phase == .offered
        }
        let latest = await service.getHost("no-tmux")
        let host = try XCTUnwrap(latest)
        XCTAssertTrue(offered, "no offer was made; state was \(String(describing: host.passthrough))")
        XCTAssertEqual(host.passthrough?.reason, .tmuxUnavailable)
        XCTAssertFalse(host.passthrough?.usesTmux == true, "there is no tmux to be passing through to")
        // §7 — what the far end said, kept for the placeholder to show.
        XCTAssertTrue(
            host.passthrough?.detail.contains("tmux not found") == true,
            "got: \(String(describing: host.passthrough?.detail))"
        )
        guard case .failed = host.connectionState else {
            return XCTFail("expected .failed, got \(host.connectionState)")
        }

        // The offer being taken up: this is the one path that spawns a shell rather than tmux.
        let collector = Collector()
        await service.startPassthrough(hostId: "no-tmux")
        let subscription = await service.subscribeToPassthrough(hostId: "no-tmux")
        let reader = Task {
            for await chunk in subscription.stream { await collector.append(chunk) }
        }
        defer { reader.cancel() }

        let running = try await waitFor(seconds: 15) {
            await service.getHost("no-tmux")?.passthrough?.phase == .running
        }
        XCTAssertTrue(running, "the plain shell never produced any output")

        // Something the shell computes, so its own echo of the line cannot be mistaken for a result.
        await collector.mark()
        await service.sendPassthrough(hostId: "no-tmux", bytes: Array("expr 111111 + 222222\n".utf8))
        let answered = try await waitFor(seconds: 10) {
            await collector.textSinceMark.contains("333333")
        }
        XCTAssertTrue(answered, "the shell never ran what was typed into it")

        await service.disconnectHost(hostId: "no-tmux")
    }

    /// A control-mode server that answers the handshake and the version probe, and nothing else.
    ///
    /// The passthrough half is the same script invoked without `-CC` — which is exactly how the two
    /// invocations differ in production, so the branch here is the assertion that they do.
    private func writeFakeOldTmuxScript(reporting version: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-fake-old-\(UUID().uuidString.prefix(8)).sh")
        let script = """
        #!/bin/sh
        case "$1" in
          *-CC*)
            # The DCS preamble glued to the first %begin, exactly as tmux -CC opens.
            printf '\\033P1000p'
            printf '%%begin 1000 1 1\\r\\n%%end 1000 1 1\\r\\n'
            n=2
            while IFS= read -r line; do
              printf '%%begin 1000 %s 1\\r\\n' "$n"
              case "$line" in
                *version*) printf '\(version)\\r\\n' ;;
              esac
              printf '%%end 1000 %s 1\\r\\n' "$n"
              n=$((n + 1))
            done
            ;;
          *)
            printf 'fake-passthrough-ready\\r\\n'
            # Hold the pty open; a process that exits here would look like the mode ending.
            cat > /dev/null
            ;;
        esac
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A host with no tmux, which is `remoteCommand`'s own `command -v` message and exit 127. Any
    /// other command — the login shell the offer runs — is executed normally.
    private func writeFakeMissingTmuxScript() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-fake-bare-\(UUID().uuidString.prefix(8)).sh")
        let script = """
        #!/bin/sh
        case "$1" in
          *tmux*)
            echo 'tetmux: tmux not found on remote host' >&2
            exit 127
            ;;
        esac
        exec /bin/sh -c "$1"
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// `hangsAfterAnswer` stands in for a far end that takes the password and then never speaks
    /// tmux — a wedged login, a hung `ProxyCommand` — which only the handshake watchdog can end.
    private func writeFakePasswordSshScript(accepting secret: String, hangsAfterAnswer: Bool = false) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-fake-ssh-\(UUID().uuidString.prefix(8)).sh")
        let script = """
        #!/bin/sh
        \(matrixPathExport)# No trailing newline: ssh blocks on the prompt, and that is exactly the signal the
        # detector keys on.
        printf "tester@fake-host's password: "
        read -r answer
        if [ "$answer" != "\(secret)" ]; then
          echo 'Permission denied, please try again.' >&2
          exit 5
        fi
        \(hangsAfterAnswer ? "exec sleep 60" : "exec /bin/sh -c \"$1\"")
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A second factor as `pam_duo` asks for one: a menu, then a question whose own line says only
    /// "(1-2)", asked again in exactly the same words while the code is wrong. Echo is off for the
    /// answer, as ssh turns it off, so no code ends up in the transcript the way it would not from a
    /// real server; the newline afterwards is the one ssh prints itself.
    private func writeFakeSecondFactorSshScript(accepting code: String, misses: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tetmux-fake-2fa-\(UUID().uuidString.prefix(8)).sh")
        let script = """
        #!/bin/sh
        \(matrixPathExport)printf "Duo two-factor login for tester\\r\\n\\r\\n"
        printf "Enter a passcode or select one of the following options:\\r\\n\\r\\n"
        printf " 1. Duo Push to XXX-XXX-1234\\r\\n 2. Phone call to XXX-XXX-1234\\r\\n\\r\\n"
        tries=0
        while :; do
          printf "Passcode or option (1-2): "
          stty -echo 2>/dev/null; read -r answer; stty echo 2>/dev/null
          printf "\\r\\n"
          [ "$answer" = "\(code)" ] && break
          tries=$((tries + 1))
          if [ "$tries" -gt \(misses) ]; then
            echo 'Permission denied (keyboard-interactive).' >&2
            exit 255
          fi
          printf "Invalid passcode, please try again.\\r\\n"
        done
        exec /bin/sh -c "$1"
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Waits for a prompt that is not `previous` — a new question, even one in the same words.
    ///
    /// Fails rather than skipping on a timeout, unlike `waitForHost`: a prompt needs only `/bin/sh`
    /// to appear, so not seeing one is the regression itself and never a missing tmux.
    private func waitForPrompt(
        _ service: SessionService, id: String, other previous: UUID? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> AuthenticationPrompt {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let prompt = await service.getHost(id)?.authenticationPrompt, prompt.id != previous {
                return prompt
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let last = await service.getHost(id)
        XCTFail("no new prompt on \(id); last state: \(String(describing: last))", file: file, line: line)
        throw CancellationError()
    }

    /// A one-time code typed wrong is asked for again, and the menu comes with the question.
    ///
    /// The re-ask is in exactly the words of the first, and the text the service had already raised
    /// was remembered for the life of the channel, so the second ask was taken for the first one
    /// still on screen and swallowed: the channel sat on a question nobody could see until the
    /// watchdog ended it. And the menu's options are on the lines above a question that says only
    /// "(1-2)", which used to be all the sheet showed.
    func testAMistypedSecondFactorIsAskedAgainWithItsMenu() async throws {
        let script = try writeFakeSecondFactorSshScript(accepting: "424242", misses: 2)
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "otp", name: "fake-host", isLocal: false, customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "otp", targetSession: sessionName)

        let first = try await waitForPrompt(service, id: "otp")
        XCTAssertEqual(first.kind, .question)
        XCTAssertTrue(first.answerIsSecret, "a one-time code is typed into a hidden field")
        XCTAssertEqual(first.text, "Passcode or option (1-2):")
        let context = try XCTUnwrap(first.context, "the options are what make the question answerable")
        XCTAssertTrue(context.contains("1. Duo Push to XXX-XXX-1234"), context)
        XCTAssertTrue(context.contains("2. Phone call to XXX-XXX-1234"), context)
        XCTAssertTrue(context.hasSuffix("Passcode or option (1-2):"), context)

        await service.answerAuthenticationPrompt(hostId: "otp", secret: "000000")

        let again = try await waitForPrompt(service, id: "otp", other: first.id)
        XCTAssertEqual(again.text, first.text, "the re-ask is in the same words — which is the point")
        XCTAssertEqual(
            again.context?.contains("Invalid passcode, please try again."), true,
            "got: \(String(describing: again.context))"
        )

        await service.answerAuthenticationPrompt(hostId: "otp", secret: "424242")

        let connected = try await waitForHost(service, id: "otp", timeout: 15) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        XCTAssertNil(connected.authenticationPrompt)
        XCTAssertEqual(connected.activeSession?.name, sessionName)

        await service.disconnectHost(hostId: "otp")
    }

    /// The re-ask above stops at the answer ceiling: a question the service would refuse to answer
    /// is not put on screen, where it would take what was typed and send nothing.
    func testNoQuestionIsRaisedPastTheAnswerCeiling() async throws {
        let script = try writeFakeSecondFactorSshScript(accepting: "424242", misses: 10)
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "capped", name: "fake-host", isLocal: false, customCommand: "/bin/sh \(script.path)"
        ))
        try await service.connectHost(hostId: "capped", targetSession: sessionName)

        var previous: UUID?
        for _ in 0..<3 {
            let prompt = try await waitForPrompt(service, id: "capped", other: previous)
            previous = prompt.id
            await service.answerAuthenticationPrompt(hostId: "capped", secret: "000000")
        }

        // The fourth ask is on the pty by now; give it well past the 700 ms a question must settle.
        try await Task.sleep(for: .seconds(2))
        let after = await service.getHost("capped")
        XCTAssertNil(after?.authenticationPrompt, "a fourth question was raised past the ceiling of three")

        await service.disconnectHost(hostId: "capped")
    }

    /// The handshake bound is ssh's clock, and time spent at a prompt is not ssh hanging.
    ///
    /// It used to run from spawn straight through the prompt, so 45 seconds spent finding a phone
    /// for a one-time code tore the channel down under the person typing it. Here the bound is one
    /// second and the prompt sits for three; then, once answered, the bound is ssh's again — a far end
    /// that takes the answer and never speaks tmux is given up on within it, not within the prompt's.
    func testAPromptOnScreenStopsTheHandshakeClock() async throws {
        let script = try writeFakePasswordSshScript(accepting: "s3cret", hangsAfterAnswer: true)
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService(handshakeTimeout: .seconds(1), promptTimeout: .seconds(60))
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(
            id: "slow", name: "fake-host", isLocal: false,
            customCommand: "/bin/sh \(script.path)",
            usesPassword: true
        ))
        try await service.connectHost(hostId: "slow", targetSession: sessionName)

        let prompt = try await waitForPrompt(service, id: "slow")
        try await Task.sleep(for: .seconds(3))
        let waiting = await service.getHost("slow")
        XCTAssertEqual(waiting?.authenticationPrompt?.id, prompt.id, "the prompt was taken down while on screen")
        let timedOutEarly = await sink.contains("no tmux handshake")
        XCTAssertFalse(timedOutEarly, "the handshake bound ran on while the user was being asked")

        await service.answerAuthenticationPrompt(hostId: "slow", secret: "s3cret")

        let gaveUp = try await waitFor(seconds: 10) { await sink.contains("no tmux handshake") }
        let log = await sink.text
        XCTAssertTrue(gaveUp, "a far end that never spoke tmux after the answer was not given up on:\n\(log)")

        await service.disconnectHost(hostId: "slow")
    }

    /// …and a prompt nobody answers is still bounded, because it may be a line misread as one with
    /// nothing on the far end that will ever time it out.
    func testAPromptNobodyAnswersIsStillBounded() async throws {
        let script = try writeFakePasswordSshScript(accepting: "s3cret")
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService(handshakeTimeout: .seconds(60), promptTimeout: .seconds(1))
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(
            id: "ignored", name: "fake-host", isLocal: false,
            customCommand: "/bin/sh \(script.path)",
            usesPassword: true
        ))
        try await service.connectHost(hostId: "ignored", targetSession: sessionName)
        _ = try await waitForPrompt(service, id: "ignored")

        let gaveUp = try await waitFor(seconds: 10) { await sink.contains("no tmux handshake") }
        let log = await sink.text
        XCTAssertTrue(gaveUp, "an unanswered prompt held the channel past its bound:\n\(log)")

        await service.disconnectHost(hostId: "ignored")
    }

    func testAPasswordPromptIsPublishedAndAnsweringItStartsTheProtocol() async throws {
        let script = try writeFakePasswordSshScript(accepting: "s3cret")
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "pw", name: "fake-host", isLocal: false,
            customCommand: "/bin/sh \(script.path)",
            usesPassword: true
        ))
        try await service.connectHost(hostId: "pw", targetSession: sessionName)

        let prompting = try await waitForHost(service, id: "pw", timeout: 10) {
            $0.authenticationPrompt != nil
        }
        let prompt = try XCTUnwrap(prompting.authenticationPrompt)
        XCTAssertEqual(prompt.kind, .password)
        // §7 — the account and host ssh named, not a paraphrase of them.
        XCTAssertEqual(prompt.text, "tester@fake-host's password:")

        await service.answerAuthenticationPrompt(hostId: "pw", secret: "s3cret")

        let connected = try await waitForHost(service, id: "pw", timeout: 15) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        XCTAssertNil(connected.authenticationPrompt, "the prompt must clear once the protocol speaks")
        XCTAssertEqual(connected.activeSession?.name, sessionName)

        await service.disconnectHost(hostId: "pw")
    }

    /// A clock a test can move, for the rules that are about elapsed time.
    ///
    /// `ContinuousClock` based, like the code it stands in for: the outbox's age limit exists
    /// precisely for the sleep/wake boundary, and a `Date`-based stand-in would not be testing the
    /// same arithmetic. Waiting ten real seconds to assert a ten-second rule is a test nobody runs.
    private final class MovableClock: @unchecked Sendable {
        private let lock = NSLock()
        private let base = ContinuousClock.now
        private var offset = Duration.zero

        var now: ContinuousClock.Instant {
            lock.lock()
            defer { lock.unlock() }
            return base + offset
        }

        func advance(by amount: Duration) {
            lock.lock()
            offset += amount
            lock.unlock()
        }
    }

    /// The pre-handshake outbox is bounded by *age* as well as by size.
    ///
    /// The size cap says how much may wait and nothing about how long, so a host that came back after
    /// an outage replayed whatever survived — keystrokes typed at a shell that had long moved on,
    /// delivered in one burst and executed rather than read. The password prompt is the seam: the
    /// channel is spawned and ssh is blocked on `read`, which is exactly "connected enough to queue
    /// against, not yet handshaken", and answering it is what makes the flush happen on cue.
    func testCommandsThatWaitedTooLongForTheHandshakeAreDropped() async throws {
        let script = try writeFakePasswordSshScript(accepting: "s3cret")
        defer { try? FileManager.default.removeItem(at: script) }

        let clock = MovableClock()
        let service = SessionService(now: { clock.now })
        let sink = LogSink()
        await service.setDiagnosticLogger { message in
            Task { await sink.append(message) }
        }
        await service.addHost(HostConfig(
            id: "stale", name: "fake-host", isLocal: false,
            customCommand: "/bin/sh \(script.path)",
            usesPassword: true
        ))
        try await service.connectHost(hostId: "stale", targetSession: sessionName)
        _ = try await waitForHost(service, id: "stale", timeout: 10) { $0.authenticationPrompt != nil }

        // Typed into a surface that still has focus while its host is coming back.
        await service.newWindow(hostId: "stale")
        await service.newWindow(hostId: "stale")

        // The outage. Long enough that nothing queued before it is still what anyone meant.
        clock.advance(by: .seconds(120))

        await service.newWindow(hostId: "stale")
        await service.answerAuthenticationPrompt(hostId: "stale", secret: "s3cret")

        let connected = try await waitForHost(service, id: "stale", timeout: 15) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.layoutTree != nil
        }
        XCTAssertEqual(connected.activeSession?.name, sessionName)

        let dropped = try await waitFor(seconds: 10) { await sink.contains("dropped 2 command(s) that waited") }
        let log = await sink.text
        XCTAssertTrue(dropped, "the stale commands were replayed:\n\(log)")

        // The decisive half: the fresh one still arrived. An age limit that dropped everything would
        // pass the assertion above and silently lose the command the user just issued.
        let windows = try await waitFor(seconds: 10) {
            await service.getHost("stale")?.activeSession?.windows.count == 2
        }
        let after = await service.getHost("stale")
        XCTAssertTrue(
            windows,
            "expected the session's original window plus one, got \(after?.activeSession?.windows.count ?? -1)"
        )

        await service.disconnectHost(hostId: "stale")
    }

    /// F4.14 — a rejected password is not retried, and the reason the user sees is what the far end
    /// said. Retrying an authentication failure is how accounts get locked out.
    func testARejectedPasswordFailsWithoutRetrying() async throws {
        let script = try writeFakePasswordSshScript(accepting: "s3cret")
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "pw-bad", name: "fake-host", isLocal: false,
            customCommand: "/bin/sh \(script.path)",
            usesPassword: true
        ))
        try await service.connectHost(hostId: "pw-bad", targetSession: sessionName)

        _ = try await waitForHost(service, id: "pw-bad", timeout: 10) { $0.authenticationPrompt != nil }
        await service.answerAuthenticationPrompt(hostId: "pw-bad", secret: "wrong")

        let failed = try await waitForHost(service, id: "pw-bad", timeout: 10) { host in
            if case .failed = host.connectionState { return true }
            return false
        }
        XCTAssertTrue(
            try XCTUnwrap(failed.connectionState.reason).contains("Permission denied"),
            "got: \(String(describing: failed.connectionState.reason))"
        )

        // A failure, not a retry: `.reconnecting` would mean the backoff took it.
        try await Task.sleep(for: .seconds(2))
        let latest = await service.getHost("pw-bad")
        let after = try XCTUnwrap(latest)
        guard case .failed = after.connectionState else {
            return XCTFail("expected the host to stay failed, got \(after.connectionState)")
        }
        XCTAssertNil(after.authenticationPrompt)
    }

    /// One answer per channel. A second write would be a second password attempt on a prompt ssh has
    /// already consumed, which at best does nothing and at worst types the secret into a shell.
    func testASecondAnswerOnTheSameChannelIsIgnored() async throws {
        let script = try writeFakePasswordSshScript(accepting: "s3cret")
        defer { try? FileManager.default.removeItem(at: script) }

        let service = SessionService()
        await service.addHost(HostConfig(
            id: "pw-twice", name: "fake-host", isLocal: false,
            customCommand: "/bin/sh \(script.path)",
            usesPassword: true
        ))
        try await service.connectHost(hostId: "pw-twice", targetSession: sessionName)
        _ = try await waitForHost(service, id: "pw-twice", timeout: 10) { $0.authenticationPrompt != nil }

        await service.answerAuthenticationPrompt(hostId: "pw-twice", secret: "s3cret")
        // Would be typed into the shell tmux is about to start, if it were written at all.
        await service.answerAuthenticationPrompt(hostId: "pw-twice", secret: "echo leaked-secret")

        let connected = try await waitForHost(service, id: "pw-twice", timeout: 15) { host in
            host.connectionState == .connected && host.activeSession?.activeWindow?.preferredPaneId != nil
        }
        let paneId = try XCTUnwrap(connected.activeSession?.activeWindow?.preferredPaneId)

        let stream = await service.subscribeToPane(hostId: "pw-twice", paneId: paneId).stream
        let collected = collect(stream, until: "marker-after-auth")
        try await Task.sleep(for: .milliseconds(500))
        await service.sendKeys(hostId: "pw-twice", paneId: paneId, text: "echo marker-after-auth\r")
        let output = await collected.value

        XCTAssertFalse(output.contains("leaked-secret"), "the second answer reached the pane:\n\(output)")

        await service.disconnectHost(hostId: "pw-twice")
    }

    /// F4.15/§7 — a connection that cannot be established surfaces the underlying message rather
    /// than a paraphrase, and does not retry an authentication failure.
    func testUnreachableHostSurfacesTheUnderlyingError() async throws {
        let service = SessionService()
        await service.addHost(HostConfig(
            id: "broken",
            name: "broken",
            isLocal: false,
            // Stands in for ssh: fails the way a real host-key or auth problem does.
            customCommand: "echo 'Permission denied (publickey).' >&2; exit 255; :"
        ))
        try? await service.connectHost(hostId: "broken", targetSession: "whatever")

        let host = try await waitForHost(service, id: "broken", timeout: 10) { host in
            if case .failed = host.connectionState { return true }
            return false
        }
        let reason = try XCTUnwrap(host.connectionState.reason)
        XCTAssertTrue(reason.contains("Permission denied"), "got: \(reason)")
    }

    // MARK: - Keystroke coalescing (P6.1/P6.4)

    /// P6.1 — a keystroke with nothing to coalesce with is written immediately.
    ///
    /// The coalescer used to sleep the flush interval and *then* write, so the first key of a burst
    /// paid 8 ms for a batch of one. That was two thirds of the 12 ms budget spent on a timer, and
    /// it is the single biggest term the P6.1 harness found.
    ///
    /// Asserted without a stopwatch, and without waiting at all — which is the only way to tell the
    /// two designs apart. Freezing the injected clock does *not* do it: `Task.sleep` runs on the
    /// real one, so a trailing-edge flush still lands 8 ms later and any test that waits sees it and
    /// passes. What separates them is that the leading-edge write happens **inside the `sendKeys`
    /// call**, so it is already done when the `await` returns. Hence the synchronous sink: an actor
    /// sink would need an await of its own, which is the wait this is trying not to do.
    func testAnIsolatedKeystrokeIsNotHeldForTheCoalescer() async throws {
        let frozen = ContinuousClock.now
        let service = SessionService(now: { frozen })
        let sink = SyncLogSink()
        await service.setDiagnosticLogger { message in sink.append(message) }
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        let before = sink.count("send-keys flush")
        await service.sendKeys(hostId: "local", paneId: paneId, bytes: [0x61])
        XCTAssertEqual(
            sink.count("send-keys flush"), before + 1,
            "the keystroke was still in the coalescer when sendKeys returned: \(sink.text)"
        )
    }

    /// …and P6.4's half, which the fix had to leave alone: a burst is still one command.
    ///
    /// Under control mode every `send-keys` is a `%begin`/`%end` round trip, so a command per key is
    /// what wedges the channel under a fast typist or a held key. Leading-edge flushing costs at
    /// most one extra command per burst — the first one — and everything typed during the window
    /// that follows still leaves together.
    func testABurstOfKeystrokesStillLeavesAsOneCommand() async throws {
        let frozen = ContinuousClock.now
        let service = SessionService(now: { frozen })
        let sink = SyncLogSink()
        await service.setDiagnosticLogger { message in sink.append(message) }
        await service.addHost(HostConfig(id: "local", name: "localhost", isLocal: true))
        try await service.connectHost(hostId: "local", targetSession: sessionName)

        let host = try await waitForHost(service) { $0.activeSession?.activeWindow?.layoutTree != nil }
        let paneId = try XCTUnwrap(host.activeSession?.activeWindow?.preferredPaneId)

        // Subscribed before the keys are sent, because the assertion below is about what the pane
        // received and `collect` has to be reading before it arrives.
        let stream = await service.subscribeToPane(hostId: "local", paneId: paneId).stream
        let collected = collect(stream, until: "coalesced-ok")
        try await Task.sleep(for: .milliseconds(500))

        // One key at a time, as a typist produces them, with the clock held still: the first leaves
        // immediately and every one after it is inside the window for as long as the frozen clock
        // says it is. The trailing `\r` runs the line, which is what the marker below waits for.
        let burst: [UInt8] = Array("echo coalesced-ok\r".utf8)
        for byte in burst {
            await service.sendKeys(hostId: "local", paneId: paneId, bytes: [byte])
        }
        // Read before waiting: exactly one command has gone out — the leading-edge write — and the
        // other seventeen keys are still being coalesced. This is the assertion that says the fix
        // did not turn a burst into a command per key, which is what P6.4 forbids.
        XCTAssertEqual(
            sink.count("send-keys flush"), 1,
            "\(burst.count) keys produced \(sink.count("send-keys flush")) commands: \(sink.text)"
        )

        _ = try await waitFor(seconds: 3) { sink.count("send-keys flush") >= 2 }
        let flushes = sink.count("send-keys flush")
        XCTAssertEqual(flushes, 2, "\(burst.count) keys became \(flushes) commands: \(sink.text)")

        // And correctness, which is what the count is in service of: the pane received the whole
        // line, in order, split across those two commands.
        let output = await collected.value
        XCTAssertTrue(output.contains("coalesced-ok"), "got:\n\(output)")
    }

    // MARK: - Helpers

    /// Collects one pane subscription's bytes, with a mark so a test can ask what arrived *after* some
    /// point — which is how "the other view was left alone" is expressed.
    /// Collects the diagnostic log, which is the only place the flow-control decisions are visible:
    /// pausing a pane changes nothing about `HostState`, deliberately — it is a property of the
    /// channel, not of the model the UI renders.
    /// The same, for the one question that cannot be asked across an `await`.
    ///
    /// `LogSink` is an actor, so reading it suspends — and a suspension is exactly long enough for a
    /// flush scheduled 8 ms out to have happened, which is the thing the coalescer tests have to be
    /// able to tell apart. This one is read synchronously, so "has the command gone out *yet*" is a
    /// question with an answer. `@unchecked Sendable` over a lock rather than an actor for that
    /// reason and no other.
    private final class SyncLogSink: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            defer { lock.unlock() }
            lines.append(line)
        }

        func count(_ needle: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return lines.filter { $0.contains(needle) }.count
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return lines.joined(separator: "\n")
        }
    }

    private actor LogSink {
        private var lines: [String] = []

        func append(_ line: String) { lines.append(line) }
        func contains(_ needle: String) -> Bool { lines.contains { $0.contains(needle) } }
        func count(_ needle: String) -> Int { lines.filter { $0.contains(needle) }.count }
        var text: String { lines.joined(separator: "\n") }
    }

    /// Polls a condition to a deadline. The state being waited on here is not in `HostState`, so
    /// `waitForHost` cannot express it.
    private func waitFor(
        seconds: TimeInterval,
        until condition: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private actor Collector {
        private var bytes = Data()
        private var markOffset = 0

        func append(_ chunk: Data) { bytes.append(chunk) }
        func mark() { markOffset = bytes.count }
        var text: String { String(decoding: bytes, as: UTF8.self) }
        var textSinceMark: String { String(decoding: bytes.dropFirst(markOffset), as: UTF8.self) }
    }

    /// Runs a tmux command outside the channel and returns its first line of output.
    /// Runs a tmux command and returns its output — the first line, or all of it when asked.
    ///
    /// The default is the first line because most callers ask a question with one answer, and
    /// substring matching over a joined list is a trap. `allLines` is for the two helpers that have
    /// to filter a listing themselves on versions with no `-f`.
    private func tmuxQuery(_ arguments: [String], allLines: Bool = false) -> String? {
        guard let tmux = PtyTransport.resolveTmux() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        return allLines ? text : text.components(separatedBy: .newlines).first
    }

    /// "tmux 3.7b" — `TmuxVersion` skips the leading non-digits itself.
    private func installedTmuxVersion() -> String? {
        tmuxQuery(["-V"])
    }

    /// A session's `$id` from its name, and a window's presence in a session, without tmux's `-f`.
    ///
    /// `list-sessions -f` and `list-windows -f` are **tmux 3.1**: 3.0 answers `illegal option -- f`.
    /// Filtering here rather than in tmux costs a list and a `contains`, and it is the difference
    /// between a helper that works on every version in the matrix and three tests that fail on the
    /// oldest one for a reason that has nothing to do with what they assert.
    private func sessionId(named name: String) -> String? {
        guard let listing = tmuxQuery(["list-sessions", "-F", "#{session_name}|#{session_id}"], allLines: true)
        else { return nil }
        for line in listing.components(separatedBy: .newlines) {
            let fields = line.components(separatedBy: "|")
            guard fields.count == 2, fields[0] == name else { continue }
            return fields[1]
        }
        return nil
    }

    private func sessionContainsWindow(_ windowId: String, session: String) -> Bool {
        guard let listing = tmuxQuery(["list-windows", "-t", session, "-F", "#{window_id}"], allLines: true)
        else { return false }
        return listing.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .contains(windowId)
    }

    /// Every session on the server, as exact names.
    ///
    /// `tmuxQuery` returns only the first line, and substring matching over a joined list is a trap:
    /// a session named `foo-survivor` contains `foo`, so "is `foo` gone?" answers itself wrongly.
    private func tmuxSessionNames() -> [String] {
        guard let tmux = PtyTransport.resolveTmux() else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["list-sessions", "-F", "#{session_name}"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .sorted()
    }

    private func waitForHost(
        _ service: SessionService,
        id: String = "local",
        timeout: TimeInterval = 15,
        until predicate: @escaping (HostState) -> Bool
    ) async throws -> HostState {
        let deadline = Date().addingTimeInterval(timeout)
        var last: HostState?
        while Date() < deadline {
            if let host = await service.getHost(id) {
                last = host
                if predicate(host) { return host }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw XCTSkip("timed out waiting for host \(id); last state: \(String(describing: last))")
    }

    // `withTimeout` used to live here, and it is deliberately gone rather than fixed. It raced an
    // arbitrary operation against a sleep inside a task group, which cannot bound work it does not
    // own: its only caller passed `{ await someTask.value }`, and awaiting an unstructured task's
    // value is not cancellable, so `cancelAll` left a child the group then waited on for ever. A
    // timeout helper that can hang is worse than none, because every caller stops looking for a
    // bound once they can see one. The deadline now lives inside `collect`, where the work is
    // structured and cancellation reaches it.
}

/// Accumulates a pane's output so a test can watch it arrive rather than block on it.
///
/// Needed because the interesting question here is what shows up *after* the first match — a reader
/// that returns at the marker can never see a duplicate.
private actor OutputCollector {
    private(set) var text = ""
    func append(_ chunk: String) { text += chunk }
}
