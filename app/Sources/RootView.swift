import SwiftUI
import UIKit
import UserNotifications
import BsnsSSHCore

struct RootView: View {
    @Environment(AgentStore.self) private var store
    @Environment(SessionStore.self) private var sessions
    @Environment(HostStore.self) private var hosts
    @Environment(KnownHostsStore.self) private var knownHosts
    @Environment(SyncStore.self) private var sync
    @Environment(SnippetStore.self) private var snippets
    @Environment(SessionRestoreStore.self) private var sessionRestore
    @Environment(SessionHandoffStore.self) private var handoff
    @State private var linkProblem: String?
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(MachineBoard.self) private var machines
    @Environment(\.scenePhase) private var scenePhase
    @State private var homeTab = ProcessInfo.processInfo.environment["BSNS_DEV_TAB"] ?? "connect"
    @State private var didStartRestore = false
    @State private var didRestore = false

    var body: some View {
        Group {
            if hSize == .regular {
                // A wide screen: sessions and everything that needs attention
                // down the side, the work beside it.
                PadRootView(place: $homeTab)
            } else if let active = sessions.active {
                // LiveTerminalScreen renders its own control row (tabs + actions), so
                // no separate nav bar / tab row here.
                NavigationStack {
                    LiveTerminalScreen(session: active)
                        .id(active.id)
                }
            } else {
                TabView(selection: $homeTab) {
                    NavigationStack { ConnectView(homeTab: $homeTab) }
                        .tabItem { Label("Connect", systemImage: "network") }.tag("connect")
                    NavigationStack { KeysView() }
                        .tabItem { Label("Keys", systemImage: "key.fill") }.tag("keys")
                    NavigationStack { SettingsView() }
                        .tabItem { Label("Settings", systemImage: "gearshape") }.tag("settings")
                }
            }
        }
        .tint(Brand.accent)   // brand accent on every control, link, and selection
        .task {
            PhoneKeyServer.shared.configure(agent: store.agent)
            PhoneInbox.shared.resume()
            // Machines: nothing runs on this device itself, so only saved hosts.
            machines.onAttention = { machine, window in AttentionNotifier.shared.announce(window, on: machine) }
            machines.sync(hosts: hosts.hosts, localName: nil)
            await maybeDevAutoConnect()
        }
        .task { await restoreWhenAvailable() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            Task { await restoreWhenAvailable() }
        }
        // A bsns-ssh:// link opens a saved host or a workspace.
        .onOpenURL { url in
            Task {
                do {
                    try await loadLocalConfig()
                    linkProblem = SessionOpener.follow(url, hosts: hosts, sessions: sessions, store: store, knownHosts: knownHosts)
                } catch { linkProblem = error.localizedDescription }
            }
        }
        .alert("Couldn't open that link", isPresented: Binding(get: { linkProblem != nil }, set: { if !$0 { linkProblem = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(linkProblem ?? "")
        }
        .onChange(of: hosts.hosts) { _, saved in machines.sync(hosts: saved, localName: nil) }
        .onChange(of: sessionRestore.sessions) { _, open in
            handoff.publish(open, sync: sync)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await restoreWhenAvailable()
                    await PhoneInbox.shared.refresh()
                }
                // Picking the phone up is when a session left open elsewhere matters.
                handoff.publish(sessionRestore.sessions, sync: sync)
                Task { await handoff.refresh(sync: sync) }
            }
            DiagLog.log("app", "scenePhase=\(String(describing: phase)) activeSessions=\(sessions.sessions.count)")
            if phase == .background, didRestore, UIApplication.shared.isProtectedDataAvailable {
                DiagLog.log("sync", "autoPush requested on background")
                ConfigSync.autoPush(sync: sync, hosts: hosts, knownHosts: knownHosts, agent: store, snippets: snippets)
            }
        }
    }

    private func loadLocalConfig() async throws {
        try hosts.loadIfNeeded()
        try knownHosts.loadIfNeeded()
        try await store.loadIfNeeded()
    }

    /// A notification can launch us while the phone is locked. In that case
    /// wait for protected data before loading config, syncing, or reconnecting.
    private func restoreWhenAvailable() async {
        guard !didStartRestore, UIApplication.shared.isProtectedDataAvailable else { return }
        do { try await loadLocalConfig() }
        catch {
            DiagLog.log("storage", "startup load deferred: \(error.localizedDescription)")
            return
        }
        guard !didStartRestore, UIApplication.shared.isProtectedDataAvailable else { return }
        didStartRestore = true
        sessions.restore = sessionRestore
        // Shortcuts can now use the local hosts and keys, even before sync.
        let context = AppContext.shared
        context.store = store; context.hosts = hosts; context.knownHosts = knownHosts; context.sessions = sessions
        await ConfigSync.autoPull(sync: sync, hosts: hosts, knownHosts: knownHosts, agent: store, snippets: snippets)
        restoreSessions()
        handoff.publish(sessionRestore.sessions, sync: sync)
        await handoff.refresh(sync: sync)
    }

    /// Re-create and reconnect the sessions that were open when the app was last
    /// killed (iOS terminates backgrounded apps within minutes). The live `Spec` is
    /// rebuilt from the persisted snapshot + the agent / known-hosts stores; mosh
    /// re-bootstraps and, with a tmux session set, re-attaches the same server-side
    /// session — so you land back where you were instead of a fresh shell. Runs once.
    private func restoreSessions() {
        guard !didRestore else { return }
        didRestore = true
        let snapshot = sessionRestore.snapshotForRestore()
        guard !snapshot.isEmpty else { return }
        DiagLog.log("app", "restoring \(snapshot.count) session(s)")
        let existing = Set(sessions.sessions.map(\.id))
        for r in snapshot where !existing.contains(r.id) {
            let spec = TerminalSession.Spec(host: r.host, port: r.port, user: r.user,
                                            agent: store.agent, knownHosts: knownHosts.knownHosts,
                                            useMosh: r.useMosh, keyBlob: r.keyBlob,
                                            tmuxSession: r.tmuxSession, tmuxDirectory: r.tmuxDirectory, workspace: r.workspace)
            let s = TerminalSession(id: r.id, spec: spec, title: r.title)
            s.restorable = r
            sessions.add(s)
            s.start()
        }
    }

    /// Headless integration hook: BSNS_DEV_AUTOCONNECT=1 + a base64 Ed25519 key
    /// + host/user in the environment connects straight to a live shell
    /// (auto-trusting the host key). Used to verify the SSH path in the
    /// simulator without UI automation. No effect in normal use.
    private func maybeDevAutoConnect() async {
        #if DEBUG
        // Headless integration hooks (env-triggered) — compiled into DEBUG only, so
        // none of this auto-trust / auto-connect code exists in a release build.
        let env = ProcessInfo.processInfo.environment
        // Dev hook: BSNS_DEV_LINK=1 serves this device's keys to a computer and
        // accepts a pairing without the confirmation step; =all also offers
        // software keys (the simulator has no hardware-backed ones). The key in
        // BSNS_DEV_KEY is added to the agent for the run.
        if let mode = env["BSNS_DEV_LINK"], !mode.isEmpty {
            if let seed = env["BSNS_DEV_KEY"].flatMap({ Data(base64Encoded: $0) }),
               let key = try? FileKey.from(algorithm: .ed25519, privateKeyMaterial: seed, comment: "phone dev key") {
                await store.agent.add(key)
            }
            let server = PhoneKeyServer.shared
            server.devAutoConfirm = true
            server.devOfferAllKeys = mode == "all"
            server.acceptsPairing = true
            server.refresh()
            print("dev link: serving as \(LinkStore.shared.identity.deviceID)")
            return
        }
        // Dev hook: BSNS_DEV_ENCLAVE=1 generates a Secure Enclave key so its
        // creation, storage, and public-key format can be verified in the sim.
        if env["BSNS_DEV_ENCLAVE"] == "1" {
            try? await store.generateEnclaveKey()   // device-only; no-op in the sim
            return
        }
        // Dev hook: BSNS_DEV_SFTP=1 runs an SFTP round-trip self-test (list,
        // upload, download-and-compare, delete) against the same env as autoconnect.
        if env["BSNS_DEV_SFTP"] == "1",
           let keyB64 = env["BSNS_DEV_KEY"], let material = Data(base64Encoded: keyB64),
           let host = env["BSNS_DEV_HOST"], let user = env["BSNS_DEV_USER"],
           let key = try? FileKey.from(algorithm: .ed25519, privateKeyMaterial: material) {
            let port = UInt16(env["BSNS_DEV_PORT"] ?? "22") ?? 22
            await store.agent.add(key)
            var known = KnownHosts()
            let client = SFTPClient()
            do {
                do {
                    try await client.connect(host: host, port: port, user: user, agent: store.agent, knownHosts: known)
                } catch SSHShellError.unknownHostKey(let hk) {
                    known.trust(host: host, port: port, key: hk)
                    try await client.connect(host: host, port: port, user: user, agent: store.agent, knownHosts: known)
                }
                let listing = try await client.list(".")
                let payload = Data("bsns-sftp-test-\(listing.count)".utf8)
                try await client.upload(payload, to: "bsns-sftp-test.txt")
                let back = try await client.download("bsns-sftp-test.txt")
                // Leave a result file on the server so the outcome is inspectable
                // even when sim stdout isn't captured.
                let result = "roundtrip_ok=\(back == payload) bytes=\(back.count) list_count=\(listing.count)"
                try await client.remove("bsns-sftp-test.txt", isDirectory: false)   // also exercises unlink
                // Streaming round-trip (multi-chunk, via temp files) — verifies the
                // bounded-memory download(toFile:)/upload(fromFile:) path.
                let up = FileManager.default.temporaryDirectory.appendingPathComponent("bsns-up.bin")
                let down = FileManager.default.temporaryDirectory.appendingPathComponent("bsns-down.bin")
                let big = Data((0 ..< 200_000).map { UInt8($0 % 251) })
                try big.write(to: up)
                try await client.upload(fromFile: up, to: "bsns-sftp-stream.bin")
                try await client.download("bsns-sftp-stream.bin", toFile: down)
                let streamOK = (try? Data(contentsOf: down)) == big
                try await client.remove("bsns-sftp-stream.bin", isDirectory: false)
                print("SFTP-DEV \(result) stream_ok=\(streamOK) — PASS")
            } catch {
                print("SFTP-DEV FAIL: \(error)")
            }
            client.disconnect()
            return
        }
        // BSNS_DEV_KEYS=make|list: create and save a software key, or just report
        // how many saved keys this build can see (to check that a change to the
        // keychain setup hasn't hidden the ones already there).
        if let mode = env["BSNS_DEV_KEYS"] {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if mode == "make" { await store.generateKey(.ed25519) }
            print("dev keys: saved keys visible=\(KeyStore.loadAll().count) agent=\(store.identities.count)")
            return
        }
        // BSNS_DEV_NOTIFY=setup: pair with a made-up computer, share its message
        // key with the notification extension, and print a question sealed by
        // that computer, for pushing at the simulator. =list: report the
        // notifications now in Notification Center, as the extension left them.
        if let mode = env["BSNS_DEV_NOTIFY"] {
            let center = UNUserNotificationCenter.current()
            if mode == "setup" {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .provisional])
                center.removeAllDeliveredNotifications()
                let computer = LinkIdentity()
                for old in LinkStore.shared.paired { LinkStore.shared.remove(old.id) }
                LinkStore.shared.add(LinkPeer(publicKey: computer.publicKey, name: "Test Mac"))
                UserDefaults.standard.set(true, forKey: PhoneInbox.enabledKey)
                let status = RelayKeyVault.store(CloudRelay.shared.relayKeys())
                let mine = LinkStore.shared.identity
                if let channel = try? RelayChannel(identity: computer, peer: LinkPeer(publicKey: mine.publicKey, name: "phone")),
                   let box = try? channel.seal(Ask(text: "Deploy integration to prod?", options: ["approve", "rollback"],
                                                   machine: "Test Mac", source: "deploy"), as: .ask) {
                    print("dev notify: vault status=\(status) entries=\(RelayKeyVault.load().count) box64=\(box.base64EncodedString())")
                    // The extension's own step, run here: placeholder in, question out.
                    let content = UNMutableNotificationContent()
                    content.body = "Something on one of your machines needs you."
                    let ask = AskNotification.fill(content, from: box)
                    if let ask { await AskNotification.register(options: ask.options) }
                    let registered = await center.notificationCategories().first { $0.identifier == content.categoryIdentifier }
                    print("dev notify: filled title=\(content.title) | body=\(content.body) | buttons=\(registered?.actions.map(\.title) ?? []) | unlock needed=\(registered?.actions.allSatisfy { $0.options.contains(.authenticationRequired) } ?? false)")
                    var tampered = box
                    tampered[tampered.count - 5] ^= 1
                    let untouched = UNMutableNotificationContent()
                    untouched.body = "placeholder"
                    print("dev notify: a tampered message changes the notification: \(AskNotification.fill(untouched, from: tampered) != nil || untouched.body != "placeholder")")
                }
            } else {
                let delivered = await center.deliveredNotifications()
                let categories = await center.notificationCategories()
                print("dev notify: delivered=\(delivered.count) categories=\(categories.map { "\($0.identifier.replacingOccurrences(of: "\u{1f}", with: "+")) [\($0.actions.map(\.title).joined(separator: ","))]" })")
                for item in delivered {
                    let c = item.request.content
                    print("dev notify: title=\(c.title) | body=\(c.body) | category=\(c.categoryIdentifier.replacingOccurrences(of: "\u{1f}", with: "+")) | ask=\(c.userInfo[AskNotification.askID] != nil)")
                }
            }
            return
        }
        // BSNS_DEV_HOLD_KEY=1: just hold BSNS_DEV_KEY in the agent, for a run
        // that is then driven from outside (a link).
        if env["BSNS_DEV_HOLD_KEY"] == "1", let material = env["BSNS_DEV_KEY"].flatMap({ Data(base64Encoded: $0) }),
           let key = try? FileKey.from(algorithm: .ed25519, privateKeyMaterial: material) {
            await store.agent.add(key)
            print("dev hold: key ready")
            // BSNS_DEV_WATCH=1: watch every saved machine, as tapping Watch would.
            if env["BSNS_DEV_WATCH"] == "1" {
                machines.sync(hosts: hosts.hosts, localName: nil)
                for machine in machines.machines {
                    machines.watch(machine.id, agent: store.agent, knownHosts: knownHosts.knownHosts, keyBlob: nil)
                }
            }
            // BSNS_DEV_FOLLOW_URL: follow this link as if it had been opened
            // (the system's own "Open in…?" confirmation can't be scripted).
            if let url = env["BSNS_DEV_FOLLOW_URL"].flatMap(URL.init(string:)) {
                let problem = SessionOpener.follow(url, hosts: hosts, sessions: sessions, store: store, knownHosts: knownHosts)
                print("dev follow: \(problem ?? "opened")")
            }
            return
        }
        guard env["BSNS_DEV_AUTOCONNECT"] == "1",
              let keyB64 = env["BSNS_DEV_KEY"],
              let material = Data(base64Encoded: keyB64),
              let host = env["BSNS_DEV_HOST"],
              let user = env["BSNS_DEV_USER"],
              let key = try? FileKey.from(algorithm: .ed25519, privateKeyMaterial: material)
        else { return }
        let port = UInt16(env["BSNS_DEV_PORT"] ?? "22") ?? 22
        await store.agent.add(key)
        // BSNS_DEV_SAVE_HOST=1: instead of connecting, save BSNS_DEV_HOST (trusting
        // its host key) and, with BSNS_DEV_WORKSPACE="name|path", a workspace on
        // it — the state a link or a shortcut needs. BSNS_DEV_SAVE_MOSH=1 saves
        // the host as a mosh host.
        if env["BSNS_DEV_SAVE_HOST"] == "1" {
            let probe = SSHShell()
            do {
                try await probe.connect(host: host, port: port, user: user, agent: store.agent, knownHosts: KnownHosts())
            } catch SSHShellError.unknownHostKey(let hostKey) {
                knownHosts.trust(host: host, port: port, key: hostKey)
            } catch {}
            probe.disconnect()
            hosts.add(SavedHost(label: "", host: host, port: Int(port), user: user, useMosh: env["BSNS_DEV_SAVE_MOSH"] == "1"))
            for existing in WorkspaceStore.shared.workspaces { WorkspaceStore.shared.remove(existing.id) }
            if let fields = env["BSNS_DEV_WORKSPACE"]?.split(separator: "|"), fields.count == 2 {
                WorkspaceStore.shared.upsert(Workspace(name: String(fields[0]), path: String(fields[1]), hosts: [host]))
            }
            print("dev save: host saved, workspaces=\(WorkspaceStore.shared.workspaces.count)")
            return
        }
        // BSNS_DEV_ROUTES: other addresses for BSNS_DEV_HOST, as typed in the form.
        if let routes = env["BSNS_DEV_ROUTES"] {
            RouteBook.shared.set(HostRoutes.parse(routes, excluding: host), for: host)
            let route = await Task.detached { SSHShell.reachableRoute(host: host, port: port) }.value
            print("dev routes: \(host) answers via \(route ?? "nothing")")
        }
        let shell = SSHShell()
        var known = KnownHosts()
        do {
            // If a password is supplied, exercise ssh-copy-id first (install the
            // key via password), then connect with the now-installed key.
            if let password = env["BSNS_DEV_PASSWORD"], !password.isEmpty {
                let lines = [authorizedKeysLine(key.publicKey)]
                do {
                    try await SSHShell.installPublicKeys(lines, host: host, port: port, user: user, password: password, knownHosts: known)
                } catch SSHShellError.unknownHostKey(let hostKey) {
                    known.trust(host: host, port: port, key: hostKey)
                    try await SSHShell.installPublicKeys(lines, host: host, port: port, user: user, password: password, knownHosts: known)
                }
            }
            do {
                try await shell.connect(host: host, port: port, user: user, agent: store.agent, knownHosts: known)
            } catch SSHShellError.unknownHostKey(let hostKey) {
                known.trust(host: host, port: port, key: hostKey) // dev: auto-trust
                try await shell.connect(host: host, port: port, user: user, agent: store.agent, knownHosts: known)
            }
            // Dev hook: BSNS_DEV_MOSH=1 opens the session over mosh instead (the SSH
            // connect above then only served to learn and trust the host key), with
            // BSNS_DEV_TMUX naming an optional tmux session for the bootstrap.
            if env["BSNS_DEV_MOSH"] == "1" {
                shell.disconnect()
                let spec = TerminalSession.Spec(host: host, port: port, user: user,
                                                agent: store.agent, knownHosts: known,
                                                useMosh: true, tmuxSession: env["BSNS_DEV_TMUX"])
                let session = TerminalSession(spec: spec, title: "dev · mosh")
                sessions.add(session)
                session.start()
                devDrive(session, env: env)
                return
            }
            // Reconnect via the agent key (now installed), not the bootstrap password.
            let spec = TerminalSession.Spec(host: host, port: port, user: user,
                                            agent: store.agent, knownHosts: known)
            let session = TerminalSession(spec: spec, title: "dev")
            session.adopt(shell)
            sessions.add(session)
            devDrive(session, env: env)
            // Dev hook: BSNS_DEV_FORWARD="listenPort:destHost:destPort" exercises
            // local (-L) forwarding headlessly (curl the sim's listen port).
            if let f = env["BSNS_DEV_FORWARD"]?.split(separator: ":"), f.count == 3,
               let lp = UInt16(f[0]), let dp = UInt16(f[2]) {
                let err = shell.addLocalForward(id: UUID(), bindAddress: "127.0.0.1",
                                                listenPort: lp, destHost: String(f[1]), destPort: dp)
                print("dev forward 127.0.0.1:\(lp) -> \(f[1]):\(dp): \(err ?? "ok")")
            }
        } catch {
            print("dev autoconnect failed: \(error)")
        }
        #endif
    }
}

#if DEBUG
extension RootView {
    /// Dev hooks that act on the auto-connected session once it is up:
    /// BSNS_DEV_RUN=<command> types a command into it, and
    /// BSNS_DEV_RECONNECT_AFTER=<seconds> then takes the path a failed mosh
    /// resume takes (tear the transport down, re-bootstrap) — the reconnect can
    /// be exercised against a server that has been made unreachable.
    fileprivate func devDrive(_ session: TerminalSession, env: [String: String]) {
        Task { @MainActor in
            for _ in 0..<150 where session.status != .connected {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if let command = env["BSNS_DEV_RUN"], !command.isEmpty {
                try? await Task.sleep(nanoseconds: 1_000_000_000)   // let the prompt appear
                session.runCommand(command)
            }
            // BSNS_DEV_SPLIT=<command>: open a second session to the same host,
            // type that command into it, and show the two side by side.
            if let second = env["BSNS_DEV_SPLIT"] {
                let other = TerminalSession(spec: session.spec, title: "dev · second")
                sessions.add(other)
                other.start()
                for _ in 0..<150 where other.status != .connected {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !second.isEmpty { other.runCommand(second) }
                sessions.activate(session)
                sessions.split(with: other)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                print("dev split: showing \(sessions.splitSessions?.map(\.title) ?? []) active=\(sessions.active?.title ?? "-")")
            }
            if let after = env["BSNS_DEV_RECONNECT_AFTER"].flatMap(Double.init) {
                try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                print("dev reconnect: forcing")
                session.devForceReconnect()
                for _ in 0..<200 where session.status != .connected {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                print("dev reconnect: status=\(session.status)")
            }
        }
    }
}
#endif

/// A horizontal strip of one tab per live session, with a trailing button to
/// start a new connection. Tapping a tab switches to it; the ✕ closes it.
struct SessionTabBar: View {
    @Environment(SessionStore.self) private var sessions
    @Environment(TerminalSurfaceCache.self) private var surfaces
    let activeID: TerminalSession.ID

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sessions.sessions) { s in tab(s) }
                Button { sessions.goHome() } label: {
                    Image(systemName: "plus")
                        .font(.callout.weight(.medium))
                        .frame(width: 30, height: 30)
                        .background(Color.secondary.opacity(0.15), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New session")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        // Background + divider are owned by the enclosing control row (LiveTerminalScreen).
    }

    private func tab(_ s: TerminalSession) -> some View {
        let isActive = s.id == activeID
        return HStack(spacing: 7) {
            statusDot(s)
            Text(s.title)
                .font(.subheadline)
                .lineLimit(1)
                .foregroundStyle(isActive ? .primary : .secondary)
            Button {
                surfaces.drop(s.id); sessions.close(s)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(s.title)")
        }
        .padding(.leading, 12).padding(.trailing, 9).padding(.vertical, 7)
        .background(isActive ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.10),
                    in: Capsule())
        .overlay(Capsule().strokeBorder(isActive ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1))
        .frame(maxWidth: 200)
        .contentShape(Capsule())
        .onTapGesture { sessions.activate(s) }
    }

    @ViewBuilder private func statusDot(_ s: TerminalSession) -> some View {
        switch s.status {
        // Amber when connected-but-stale (mosh has lost contact) — not a reassuring green.
        case .connected: Circle().fill(s.isStale ? .yellow : .green).frame(width: 7, height: 7)
        case .connecting: ProgressView().controlSize(.mini)
        case .disconnected: Circle().fill(.orange).frame(width: 7, height: 7)
        }
    }
}
