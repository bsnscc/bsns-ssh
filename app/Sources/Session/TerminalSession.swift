import Foundation
import Observation
import BsnsSSHCore

/// Owns the live `SSHShell` for one terminal and survives it: tracks connection
/// status, forwards I/O, and can rebuild the shell from a stored spec for
/// one-tap reconnect. The terminal view talks to the session, not the shell, so
/// a reconnect swaps the underlying shell without the view knowing.
@Observable
final class TerminalSession: Identifiable, @unchecked Sendable {
    let id: UUID

    enum Status: Equatable {
        case connecting
        case connected
        case disconnected(reason: String?)   // nil = clean / user-initiated
    }

    /// Everything needed to re-establish the connection.
    struct Spec {
        let host: String
        let port: UInt16
        let user: String
        let agent: Agent
        var knownHosts: KnownHosts
        var useMosh: Bool = false
        var jump: SSHShell.JumpHop? = nil
        /// The chosen key's public-key blob — auth offers only this identity (so a
        /// reconnect keeps using the same key the user picked). nil = offer all.
        var keyBlob: Data? = nil
        /// Optional tmux session name (mosh): the bootstrap launches
        /// `tmux new-session -A -s <name>` so reconnects re-attach the same session.
        var tmuxSession: String? = nil
        /// Where that tmux session starts if connecting creates it (a
        /// workspace's project directory). An existing session is left as is.
        var tmuxDirectory: String? = nil
        var workspace: Workspace? = nil
        // Note: no password is retained. Reconnect uses the agent (keys); a
        // password-only session must be re-established from the Connect screen.
    }

    private(set) var status: Status = .connecting
    /// mosh-only: the server has gone silent past the liveness threshold. The
    /// status stays `.connected` (mosh may still recover by roaming), but the UI
    /// surfaces staleness so a dead session isn't shown as a reassuring green.
    private(set) var isStale = false
    /// Transient status for an in-flight image drop/paste upload (nil = hidden).
    /// The terminal screen shows it as a small overlay banner. Always mutated on
    /// the main queue (it drives UI), same discipline as `status` / `isStale`.
    private(set) var transferStatus: String?
    /// SF Symbol shown alongside `transferStatus` — the banner carries more than
    /// image transfers now, so the icon travels with the message.
    private(set) var transferSymbol = TerminalSession.transferDefaultSymbol
    static let transferDefaultSymbol = "photo.on.rectangle.angled"
    let spec: Spec
    /// Shown on the tab. Fixed for a connection; a local shell keeps it current
    /// with where the shell is and what it is running.
    var title: String

    /// Set by the terminal coordinator; receives shell output (called off-main —
    /// the coordinator hops to main itself, matching SSHShell's existing contract).
    ///
    /// Output produced before the surface attaches is buffered and flushed the
    /// moment this is set. This matters for mosh: its bootstrap runs the whole SSH
    /// exchange before `open()`, so the server has already painted and the first
    /// full-repaint frame arrives almost immediately — before the lazily-created
    /// surface wires this up. Delivered to a nil closure it would be dropped, after
    /// which `mosh_client_drain_ansi` only emits diffs and an idle shell never
    /// repaints, leaving a blank screen. (SSH is slower to first byte and dodges
    /// the race, but buffering makes both transports correct.)
    var onOutput: (@Sendable (ArraySlice<UInt8>) -> Void)? {
        didSet {
            lock.lock()
            guard onOutput != nil, !outputBuffer.isEmpty else { lock.unlock(); return }
            let buffered = outputBuffer
            outputBuffer.removeAll(keepingCapacity: false)
            let out = onOutput
            lock.unlock()
            out?(buffered[...])
        }
    }
    @ObservationIgnored private var outputBuffer: [UInt8] = []

    private let lock = NSLock()
    /// A configured local (-L) forward. Survives reconnect (re-applied to the
    /// new shell). `error` is non-nil if the local bind failed.
    struct Forward: Identifiable, Equatable {
        let id: UUID
        let listenPort: UInt16
        let destHost: String
        let destPort: UInt16
        var error: String?
    }
    private(set) var forwards: [Forward] = []

    // Everything below is bookkeeping guarded by `lock` and touched from the
    // transport threads — deliberately NOT observable. An observed property
    // notifies SwiftUI from inside its setter; doing that off the main thread
    // while holding `lock` deadlocks against a view update that is waiting on
    // `lock` (the terminal view reads the transport as it is being created).
    // Only the UI-facing state above is observed, and it is set on the main queue.
    @ObservationIgnored private var transport: TerminalTransport?
    /// The SSH login used to start mosh stays open for file transfers. A phone
    /// key then needs approval once per mosh connection, not once per upload.
    @ObservationIgnored private var transferClient: SFTPClient?
    @ObservationIgnored private var cols: Int32 = 80
    @ObservationIgnored private var rows: Int32 = 24
    @ObservationIgnored private var closed = false

    /// Mosh has no in-session forwarding, so forwards only apply to an SSH shell.
    private var sshShell: SSHShell? { currentTransport as? SSHShell }

    /// For a mosh session: a second, otherwise idle SSH connection opened the
    /// first time a forward is asked for, purely to carry forwards (mosh is UDP
    /// and has no channel to multiplex them onto). Closed again when the last
    /// forward goes. Guarded by `lock`.
    @ObservationIgnored private var forwardCarrier: SSHShell?

    /// A snapshot sufficient to re-create and reconnect this session after the app
    /// is killed — set by the creator for sessions that should survive a relaunch
    /// (mosh / direct SSH; nil for jump sessions, which aren't auto-restored). The
    /// session store persists it on add and forgets it on close.
    var restorable: RestorableSession?

    /// Set for a session that isn't a connection — a shell on this machine: how
    /// to start its transport (again), at the given size. Such a session has no
    /// host to reach, so the SSH-only features don't apply to it.
    @ObservationIgnored var relaunchLocal: ((_ cols: Int32, _ rows: Int32) -> TerminalTransport)?
    var isLocal: Bool { relaunchLocal != nil }

    init(id: UUID = UUID(), spec: Spec, title: String) {
        self.id = id
        self.spec = spec
        self.title = title
    }

    /// Connect a freshly-created session (e.g. one restored at launch) from its
    /// spec — same path as a reconnect, so mosh re-bootstraps (re-attaching its
    /// tmux session) and SSH rebuilds its shell.
    func start() { performReconnect(reason: "launch restore") }

    func removeForward(_ id: UUID) {
        let carrier = lock.withLock { forwardCarrier }
        (sshShell ?? carrier)?.removeLocalForward(id: id)
        forwards.removeAll { $0.id == id }
        // The carrier exists only for its forwards; don't leave an idle login
        // shell on the host once they're gone.
        if forwards.isEmpty, let carrier {
            lock.withLock { forwardCarrier = nil }
            carrier.onClosed = nil
            carrier.disconnect()
        }
    }

    /// The shell that carries this session's forwards: its own SSH connection,
    /// or (mosh) the carrier, opened on first use.
    private func forwardShell() async throws -> SSHShell {
        if let shell = sshShell { return shell }
        if let carrier = lock.withLock({ forwardCarrier }) { return carrier }
        let shell = SSHShell()
        shell.onClosed = { [weak self, weak shell] _ in
            DispatchQueue.main.async { self?.carrierClosed(shell) }
        }
        try await shell.connect(host: spec.host, port: spec.port, user: spec.user, agent: spec.agent,
                                knownHosts: spec.knownHosts, jump: spec.jump, keyBlob: spec.keyBlob)
        // Two requests can race to open one; keep whichever landed first.
        let (winner, discard): (SSHShell, SSHShell?) = lock.withLock {
            if closed { return (shell, shell) }
            if let existing = forwardCarrier { return (existing, shell) }
            forwardCarrier = shell
            return (shell, nil)
        }
        if let discard {
            discard.onClosed = nil
            discard.disconnect()
            if discard === winner { throw SSHShellError.connectFailed }
        }
        return winner
    }

    private func carrierClosed(_ shell: SSHShell?) {
        let wasCurrent: Bool = lock.withLock {
            guard let shell, forwardCarrier === shell else { return false }
            forwardCarrier = nil
            return true
        }
        guard wasCurrent else { return }
        for i in forwards.indices where forwards[i].error == nil {
            forwards[i].error = "the forwarding connection closed"
        }
    }

    /// Add a local forward, opening the carrier connection first if this is a
    /// mosh session. Returns nil on success or a message to show.
    @MainActor
    func addForwardConnecting(listenPort: UInt16, destHost: String, destPort: UInt16) async -> String? {
        do {
            let shell = try await forwardShell()
            let id = UUID()
            let err = shell.addLocalForward(id: id, bindAddress: "127.0.0.1",
                                            listenPort: listenPort, destHost: destHost, destPort: destPort)
            forwards.append(Forward(id: id, listenPort: listenPort, destHost: destHost, destPort: destPort, error: err))
            return err
        } catch {
            return Self.describe(error)
        }
    }

    /// Make a URL that points at the SERVER's loopback reachable from this
    /// device: forward a local port to it (reusing a forward that already goes
    /// there) and return the address to open here.
    @MainActor
    func forwardLoopback(_ target: LoopbackURL) async -> Result<URL, ForwardFailure> {
        if let existing = forwards.first(where: {
            $0.error == nil && $0.destHost == target.remoteHost && $0.destPort == target.remotePort
        }), let url = target.localURL(port: existing.listenPort) {
            return .success(url)
        }
        let shell: SSHShell
        do { shell = try await forwardShell() } catch { return .failure(ForwardFailure(message: Self.describe(error))) }
        for port in target.localPortCandidates {
            let id = UUID()
            guard shell.addLocalForward(id: id, bindAddress: "127.0.0.1", listenPort: port,
                                        destHost: target.remoteHost, destPort: target.remotePort) == nil,
                  let url = target.localURL(port: port) else { continue }
            forwards.append(Forward(id: id, listenPort: port, destHost: target.remoteHost, destPort: target.remotePort))
            return .success(url)
        }
        return .failure(ForwardFailure(message: "No free local port near \(target.remotePort)."))
    }

    struct ForwardFailure: Error { let message: String }

    // MARK: side channel

    /// Which tmux client is this terminal, for commands run beside it.
    var tmuxTarget: TmuxCommand.Target {
        TmuxCommand.Target(session: spec.tmuxSession,
                           moshServerPID: (currentTransport as? MoshSession)?.serverPID)
    }

    enum SideChannelError: LocalizedError {
        case jumpHost
        var errorDescription: String? { "This isn't available through a jump host yet." }
    }

    /// Open a second SSH connection to the same host, for commands that run
    /// beside the terminal rather than in it (reading tmux's history, switching
    /// its window). Authenticates through the agent with the session's own key;
    /// the caller closes it.
    func openSideChannel() async throws -> SSHExecSession {
        guard spec.jump == nil else { throw SideChannelError.jumpHost }
        let channel = SSHExecSession()
        try await channel.connect(host: spec.host, port: spec.port, user: spec.user, agent: spec.agent,
                                  knownHosts: spec.knownHosts, keyBlob: spec.keyBlob)
        return channel
    }

    /// Re-establish all configured forwards on the current shell (after reconnect).
    private func reapplyForwards() {
        guard let shell = sshShell else { return }
        for i in forwards.indices {
            let f = forwards[i]
            forwards[i].error = shell.addLocalForward(id: f.id, bindAddress: "127.0.0.1",
                                                      listenPort: f.listenPort, destHost: f.destHost, destPort: f.destPort)
        }
    }

    /// Adopt an already-connected transport — the initial connect (and its TOFU
    /// prompt) is handled by ConnectView before the terminal appears.
    func adopt(_ transport: TerminalTransport, transfer: SFTPClient? = nil) {
        wire(transport)
        lock.lock(); self.transport = transport; self.transferClient = transfer; lock.unlock()
        DispatchQueue.main.async { self.isStale = false }
        setStatus(.connected)
    }

    func write(_ bytes: ArraySlice<UInt8>) {
        trackInput(bytes)
        currentTransport?.write(bytes)
    }

    /// Send a snippet / history command into the session, with a trailing newline
    /// so the last line executes. Multi-line commands run as a sequence.
    func runCommand(_ command: String) {
        guard case .connected = status else { return }
        let text = command.hasSuffix("\n") ? command : command + "\n"
        write(Array(text.utf8)[...])
    }

    /// A macro is raw terminal input, not a shell command. Do not append a
    /// newline or run it without an active connection and a matching host.
    func runMacro(_ macro: TerminalMacro) {
        guard status == .connected, macro.applies(to: spec.host) else { return }
        let bytes = macro.bytes
        guard !bytes.isEmpty else { return }
        write(bytes[...])
    }

    /// Upload an image dropped or pasted onto the terminal to the configured
    /// remote drop directory (over a fresh SFTP connection built from this
    /// session's spec — so it works even when the live session is mosh, which has
    /// no file channel), then inject the absolute remote path at the cursor so the
    /// user can reference it in a prompt. Status surfaces via `transferStatus`.
    func uploadImage(_ data: Data, ext: String) {
        let spec = self.spec
        let retained = lock.withLock { transferClient }
        setTransfer("Uploading image…")
        Task { @Sendable in
            let client = retained ?? SFTPClient()
            do {
                if retained == nil {
                    try await client.connect(host: spec.host, port: spec.port, user: spec.user,
                                             agent: spec.agent, knownHosts: spec.knownHosts, keyBlob: spec.keyBlob)
                } else {
                    try await client.ensureSFTP()
                }

                // Resolve the drop dir. Absolute stays as-is; "~"-relative expands
                // against the SFTP session's home (realpath of "."); anything else is
                // treated as relative to home too.
                let dir = try await Self.remoteDropDirectory(client: client)
                try await client.mkdir(dir)

                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyyMMdd-HHmmss"
                let stamp = fmt.string(from: Date())
                let suffix = String(UInt32.random(in: 0..<0x10000), radix: 16)
                let safeExt = ext.isEmpty ? "png" : ext
                let name = "shot-\(stamp)-\(suffix).\(safeExt)"
                let path = dir + "/" + name

                try await client.upload(data, to: path)
                if retained == nil { client.disconnect() }

                await MainActor.run {
                    self.write(Array((Self.shellQuoted(path) + " ").utf8)[...])
                    self.setTransfer("Uploaded → \(name)")
                }
            } catch {
                client.disconnect()
                if retained != nil { self.lock.withLock { if self.transferClient === client { self.transferClient = nil } } }
                self.setTransfer("Upload failed: \(Self.describe(error))")
            }
        }
    }

    /// Stream Finder files without loading them into memory. A single SFTP
    /// connection keeps paths in the same order as the files were dropped.
    func uploadFiles(_ files: [URL]) {
        let spec = self.spec
        let retained = lock.withLock { transferClient }
        setTransfer("Uploading \(files.count) file\(files.count == 1 ? "" : "s")…")
        Task { @Sendable in
            let client = retained ?? SFTPClient()
            do {
                if retained == nil {
                    try await client.connect(host: spec.host, port: spec.port, user: spec.user,
                                             agent: spec.agent, knownHosts: spec.knownHosts, keyBlob: spec.keyBlob)
                } else {
                    try await client.ensureSFTP()
                }
                let dir = try await Self.remoteDropDirectory(client: client)
                try await client.mkdir(dir)
                for file in files {
                    // Keep the original extension and a recognizable name while
                    // avoiding path separators and shell control characters.
                    let safeName = String(file.lastPathComponent.prefix(160)).map {
                        $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) ? $0 : "_"
                    }
                    let name = "drop-\(UUID().uuidString.lowercased())-\(String(safeName))"
                    let path = dir + "/" + name
                    try await client.upload(fromFile: file, to: path)
                    await MainActor.run {
                        self.write(Array((Self.shellQuoted(path) + " ").utf8)[...])
                        self.setTransfer("Uploaded → \(name)")
                    }
                }
                if retained == nil { client.disconnect() }
            } catch {
                client.disconnect()
                if retained != nil { self.lock.withLock { if self.transferClient === client { self.transferClient = nil } } }
                self.setTransfer("Upload failed: \(Self.describe(error))")
            }
        }
    }

    private static func remoteDropDirectory(client: SFTPClient) async throws -> String {
        let configured = (UserDefaults.standard.string(forKey: SettingsKey.uploadDir) ?? "~/.bsns-ssh-drops")
            .trimmingCharacters(in: .whitespaces)
        let raw = configured.isEmpty ? "~/.bsns-ssh-drops" : configured
        if raw.hasPrefix("/") { return raw }
        let home = try await client.realpath(".")
        let rel = raw.hasPrefix("~") ? String(raw.dropFirst()).drop(while: { $0 == "/" }) : raw[...]
        return rel.isEmpty ? home : home + "/" + rel
    }

    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Show a transient message in the terminal's overlay banner. Used for events
    /// the user didn't directly trigger (an OSC 52 clipboard write, say), so they
    /// are never silent.
    func flash(_ text: String, symbol: String = "info.circle") { setTransfer(text, symbol: symbol) }

    /// Set the transient transfer banner and auto-clear it after ~4s (the clear
    /// only fires if no newer status replaced it in the meantime).
    private func setTransfer(_ text: String?, symbol: String = TerminalSession.transferDefaultSymbol) {
        DispatchQueue.main.async {
            self.transferStatus = text
            self.transferSymbol = symbol
            guard text != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if self.transferStatus == text { self.transferStatus = nil }
            }
        }
    }

    // Local command history: watch the keystroke byte-stream, accumulate a line
    // buffer, and record it on Enter. Best-effort (skips escape sequences); feeds
    // the on-device history only, never leaves the device.
    @ObservationIgnored private var lineBuf = ""
    /// Where the keystroke tap is inside an escape sequence, so none of it lands
    /// in `lineBuf`. A CSI sequence (`ESC [` … final byte) carries parameters —
    /// an arrow key is three bytes, a mouse report a dozen — and every one of
    /// them is printable ASCII that would otherwise be recorded as typed text.
    private enum InputEscape { case none, escape, csi, ss3 }
    @ObservationIgnored private var inputEscape = InputEscape.none
    /// Armed when recent OUTPUT looks like a password / passphrase prompt. The
    /// next submitted line is then NOT recorded — at such a prompt the remote
    /// reads with echo OFF, but the keystrokes still flow through this tap, so
    /// without this guard a typed password would land in history.
    @ObservationIgnored private var awaitingSecret = false
    /// Rolling tail of recent printable output, for prompt detection across chunks.
    @ObservationIgnored private var outTail = ""

    /// Output-side cues (lowercased) that a secret is being prompted for. Liberal
    /// on purpose: a false positive only drops one command from history, while a
    /// miss would record a password — so we bias hard toward suppression.
    private static let secretPromptCues = [
        "password:", "password for", "'s password", "passphrase",
        "[sudo] password", "verification code", "one-time password",
        "enter pin", "pin:", "otp",
    ]

    /// Inspect transport output (lock held) and arm secret-suppression when a
    /// password/passphrase prompt appears.
    private func noteOutputForSecretPrompt(_ bytes: ArraySlice<UInt8>) {
        for b in bytes where (0x20...0x7e).contains(b) || b == 0x0a {
            outTail.append(Character(UnicodeScalar(b)))
        }
        if outTail.count > 256 { outTail = String(outTail.suffix(256)) }
        let hay = outTail.lowercased()
        if Self.secretPromptCues.contains(where: { hay.contains($0) }) {
            awaitingSecret = true
            outTail = ""   // consume so we don't re-arm on the same stale text
        }
    }

    private func trackInput(_ bytes: ArraySlice<UInt8>) {
        lock.lock()
        for b in bytes {
            switch inputEscape {
            case .escape:
                // `ESC [` opens a CSI sequence, `ESC O` an SS3 one (one more byte);
                // anything else is a two-byte escape (Meta-key) that ends here.
                inputEscape = b == 0x5b ? .csi : (b == 0x4f ? .ss3 : .none)
                continue
            case .csi:
                if (0x40...0x7e).contains(b) { inputEscape = .none }
                continue
            case .ss3:
                inputEscape = .none
                continue
            case .none:
                break
            }
            switch b {
            case 0x1b: inputEscape = .escape
            case 0x0d, 0x0a:
                let raw = lineBuf
                lineBuf = ""
                // A line submitted right after a password prompt is a secret — never
                // record it (and disarm; one wrong-password retry re-arms on the
                // next prompt).
                let secret = awaitingSecret
                awaitingSecret = false
                // Honor the shell `ignorespace` convention + the user's history
                // toggle: a line typed with a leading space is never recorded
                // (use it for secrets), and history can be turned off entirely.
                let line = raw.trimmingCharacters(in: .whitespaces)
                if !secret, !line.isEmpty, !raw.hasPrefix(" "),
                   UserDefaults.standard.bool(forKey: SettingsKey.commandHistory) {
                    CommandHistory.shared.record(line)
                }
            case 0x03, 0x15: lineBuf = ""                          // Ctrl-C / Ctrl-U
            case 0x7f, 0x08: if !lineBuf.isEmpty { lineBuf.removeLast() }
            case 0x20...0x7e: lineBuf.append(Character(UnicodeScalar(b)))
            default: break
            }
        }
        lock.unlock()
    }

    func resize(cols: Int32, rows: Int32) {
        lock.lock(); self.cols = cols; self.rows = rows; let t = transport; lock.unlock()
        t?.resize(cols: cols, rows: rows)
    }

    func refreshDisplay() { currentTransport?.requestDisplayRefresh() }

    /// Close the session for good (the tab is going away). A reconnect still in
    /// flight sees `closed` and tears its fresh transport down instead of
    /// installing it, so closing mid-reconnect can't leave a live connection —
    /// or a mosh-server — that nothing owns.
    func disconnect() {
        lock.lock(); closed = true; let t = transport; let carrier = forwardCarrier; let transfer = transferClient
        forwardCarrier = nil; transferClient = nil; lock.unlock()
        t?.disconnect()
        carrier?.onClosed = nil
        carrier?.disconnect()
        transfer?.disconnect()
    }

    var isDisconnected: Bool { if case .disconnected = status { return true } else { return false } }

    /// Rebuild the transport and reconnect with the stored spec + last known size.
    /// SSH rebuilds the shell directly; mosh re-runs the SSH bootstrap (a fresh
    /// `mosh-server`), since a hard drop means the old UDP session is gone.
    func reconnect() {
        guard isDisconnected else { return }
        performReconnect(reason: nil)
    }

    /// Shared connect/reconnect path. `start()` uses it for restored sessions;
    /// `reconnect()` uses it after an explicit disconnect. The old transport is
    /// torn down with its callbacks detached first, so its teardown can't flip
    /// status back to disconnected and race the new connection.
    private func performReconnect(reason: String?) {
        let oldTransfer = lock.withLock { () -> SFTPClient? in
            let old = transferClient
            transferClient = nil
            return old
        }
        oldTransfer?.disconnect()
        if let old = currentTransport {
            old.onOutput = nil
            old.onClosed = nil
            if let oldMosh = old as? MoshSession {
                oldMosh.onLiveness = nil
                oldMosh.onRoamFailed = nil
            }
            old.disconnect()
        }
        // The old transport is only finishing its shutdown now. Stop routing to
        // it: the "Reconnecting…" banner re-lays-out the terminal, and a resize
        // (or a keystroke) handed to a mosh transport mid-shutdown used to abort
        // the app. Sizes reported meanwhile are remembered and applied to the
        // new transport instead.
        lock.withLock { transport = nil }
        DispatchQueue.main.async { self.isStale = false }
        setStatus(.connecting)
        if let relaunchLocal {
            let (cols, rows) = lock.withLock { (self.cols, self.rows) }
            let fresh = relaunchLocal(cols, rows)
            wire(fresh)
            guard install(fresh, openedCols: cols, openedRows: rows) else { return }
            setStatus(.connected)
            return
        }
        let spec = self.spec
        Task {
            do {
                if spec.useMosh {
                    // Bootstrapping again means this session's previous mosh-server
                    // can never be reached again (a new client can't resume it), so
                    // the bootstrap reaps it along the way — see MoshBootstrap.
                    let connect = try await MoshBootstrap.connect(spec: spec, sessionID: self.id)
                    let mosh = MoshSession()
                    mosh.serverPID = connect.pid
                    self.wire(mosh)
                    // Read the size now, not before the bootstrap — the terminal
                    // may have been re-laid-out while it ran.
                    let (cols, rows) = self.lock.withLock { (self.cols, self.rows) }
                    if let err = mosh.open(host: RouteBook.shared.address(for: spec.host), port: connect.port, key: connect.key, cols: cols, rows: rows) {
                        // The server is up but we never reached it — reap it next time
                        // rather than leaving it to sit out its idle timeout.
                        if let pid = connect.pid {
                            MoshServerRegistry.shared.abandon(pid: pid, hostKey: Self.moshHostKey(spec))
                        }
                        connect.transfer.disconnect()
                        throw MoshBootstrap.Failure.noConnectLine(err)
                    }
                    guard self.install(mosh, openedCols: cols, openedRows: rows) else {
                        connect.transfer.disconnect()
                        return
                    }
                    let keepTransfer = self.lock.withLock { () -> Bool in
                        guard !self.closed else { return false }
                        self.transferClient = connect.transfer
                        return true
                    }
                    if !keepTransfer { connect.transfer.disconnect(); return }
                } else {
                    let shell = SSHShell()
                    self.wire(shell)
                    let (cols, rows) = self.lock.withLock { (self.cols, self.rows) }
                    guard self.install(shell, openedCols: cols, openedRows: rows) else { return }
                    try await shell.connect(host: spec.host, port: spec.port, user: spec.user,
                                            agent: spec.agent, cols: cols, rows: rows,
                                            knownHosts: spec.knownHosts, password: nil, jump: spec.jump,
                                            keyBlob: spec.keyBlob)
                    self.attachTmuxIfConfigured(shell)
                    DispatchQueue.main.async { self.reapplyForwards() }
                }
                self.setStatus(.connected)
            } catch {
                self.setStatus(.disconnected(reason: Self.describe(error)))
            }
        }
    }

    // MARK: internals

    private var currentTransport: TerminalTransport? { lock.lock(); defer { lock.unlock() }; return transport }

    /// Make a freshly connected transport the live one. Returns false (after
    /// tearing it down) if the session was closed while it was connecting. A size
    /// that changed between opening the transport and installing it is forwarded,
    /// since `resize` had no transport to deliver it to in between.
    private func install(_ new: TerminalTransport, openedCols: Int32, openedRows: Int32) -> Bool {
        lock.lock()
        if closed {
            lock.unlock()
            new.onOutput = nil
            new.onClosed = nil
            new.disconnect()
            return false
        }
        transport = new
        let cols = self.cols, rows = self.rows
        lock.unlock()
        if cols != openedCols || rows != openedRows { new.resize(cols: cols, rows: rows) }
        return true
    }

    private func wire(_ transport: TerminalTransport) {
        transport.onOutput = { [weak self] bytes in self?.deliver(bytes) }
        transport.onClosed = { [weak self] reason in
            self?.setStatus(.disconnected(reason: reason))
        }
        if let mosh = transport as? MoshSession {
            mosh.onLiveness = { [weak self] stale in
                DispatchQueue.main.async { self?.isStale = stale }
            }
            mosh.onRoamFailed = { [weak self] in
                DispatchQueue.main.async { self?.handleMoshRoamFailed() }
            }
            // The transport is gone: either the server acknowledged our shutdown
            // (it's exiting, nothing to clean up) or it's still running on the
            // host with nobody able to reach it — record that so the next connect
            // reaps it instead of leaving it holding a PTY.
            let hostKey = Self.moshHostKey(spec)
            mosh.onFinished = { [weak mosh] acknowledged in
                guard let pid = mosh?.serverPID else { return }
                if acknowledged { MoshServerRegistry.shared.forget(pid: pid, hostKey: hostKey) }
                else { MoshServerRegistry.shared.abandon(pid: pid, hostKey: hostKey) }
            }
        }
    }

    #if DEBUG
    /// Dev hook: reconnect exactly as a failed mosh resume does.
    func devForceReconnect() { performReconnect(reason: "dev") }
    #endif

    /// With a tmux session configured, a plain SSH connection attaches to it as
    /// soon as the shell is up — the SSH counterpart of what the mosh bootstrap
    /// does on the server — so a reconnect lands back in the same work instead
    /// of a fresh shell. `exec` replaces the login shell, so leaving tmux ends
    /// the connection as it would under mosh; if tmux is missing the shell stays.
    func attachTmuxIfConfigured(_ shell: SSHShell) {
        guard !spec.useMosh, let name = MoshServerCommand.sanitizedTmuxName(spec.tmuxSession) else { return }
        let attach = MoshServerCommand.attachCommand(name, directory: spec.tmuxDirectory)
        let prepare = spec.workspace.flatMap { WorkspaceCommand.prepare($0, host: spec.host) }.map { $0 + " && " } ?? ""
        shell.write(Array("\(prepare)command -v tmux >/dev/null 2>&1 && exec \(attach)\n".utf8)[...])
    }

    /// The registry key for the host this session's mosh-servers run on.
    private static func moshHostKey(_ spec: Spec) -> String {
        MoshServerRegistry.hostKey(host: spec.host, port: spec.port, user: spec.user)
    }

    /// A resumed mosh transport is still accepting local input, but fresh remote
    /// state never came back. Re-bootstrap mosh so the user gets a visible session
    /// again instead of typing into a frozen terminal.
    private func handleMoshRoamFailed() {
        if case .connecting = status { return }
        if isDisconnected { return }
        DiagLog.log("session", "mosh roam failed; reconnecting \(title)")
        performReconnect(reason: "stalled after resume")
    }

    /// Forward transport output to the surface, or buffer it until the surface
    /// attaches and `onOutput` is set (see that property's note).
    private func deliver(_ bytes: ArraySlice<UInt8>) {
        lock.lock()
        noteOutputForSecretPrompt(bytes)
        if onOutput == nil {
            outputBuffer.append(contentsOf: bytes)
            lock.unlock()
            return
        }
        let out = onOutput
        lock.unlock()
        out?(bytes)
    }

    private func setStatus(_ s: Status) {
        DispatchQueue.main.async { self.status = s }
    }

    /// The single place that turns an error into user-facing text — used by both
    /// the reconnect banner and the Connect screen so messages stay consistent
    /// and never leak a raw `Error` description.
    static func describe(_ error: Error) -> String {
        switch error {
        case SSHShellError.connectFailed:
            return "Couldn't reach the server. Check the host, port, and your network."
        case SSHShellError.handshakeFailed:
            return "SSH handshake failed — the server may not speak SSH, or uses unsupported algorithms."
        case SSHShellError.authFailed(let m):
            return "Authentication failed: \(m)"
        case SSHShellError.hostKeyMismatch:
            return "⚠️ The host key changed — possible interception. Connection refused."
        case SSHShellError.unknownHostKey:
            return "The server's host key isn't trusted yet."
        case SSHShellError.unknownJumpHostKey:
            return "The jump host's key isn't trusted yet — connect from the Connect screen to verify it."
        case SSHShellError.jumpHostKeyMismatch:
            return "⚠️ The jump host's key changed — possible interception. Connection refused."
        case SSHShellError.noIdentities:
            return "No key available — add or generate a key first."
        case SSHShellError.noHostKey:
            return "The server didn't present a host key."
        case SSHShellError.channelOpenFailed, SSHShellError.ptyFailed, SSHShellError.shellFailed:
            return "Couldn't open a session on the server."
        case SSHShellError.execFailed(let m):
            return "Couldn't run the command on the server: \(m)"
        case SSHShellError.libssh2Init, SSHShellError.sessionInit:
            return "Couldn't start the SSH session."
        case SSHShellError.algorithmPolicyFailed:
            return "Couldn't enforce the secure algorithm policy — connection refused."
        case let e as LocalizedError where e.errorDescription != nil:
            return e.errorDescription!
        default:
            return "Something went wrong. Please try again."
        }
    }
}
