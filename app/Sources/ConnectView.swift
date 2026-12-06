import SwiftUI
import BsnsSSHCore

struct ConnectView: View {
    @Environment(AgentStore.self) private var store
    @Environment(HostStore.self) private var hostStore
    @Environment(KnownHostsStore.self) private var knownHostsStore
    @Environment(SessionStore.self) private var sessions
    @Environment(TerminalSurfaceCache.self) private var surfaces
    @Environment(SnippetStore.self) private var snippetStore
    @Environment(SessionHandoffStore.self) private var handoff
    @Environment(\.horizontalSizeClass) private var hSize

    /// The home TabView's selection, so the no-keys empty state can switch the
    /// user to the Keys tab. Optional so previews / other call sites still work.
    var homeTab: Binding<String>? = nil

    private enum PendingAction { case connect, install }

    /// A jump host is configured — only the interactive shell tunnels through it
    /// for now, so mosh / SFTP / install-key are disabled (they'd go direct).
    private var hasJump: Bool { !jump.trimmingCharacters(in: .whitespaces).isEmpty }

    @State private var name = ""
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var group = ""
    @State private var jump = ""
    /// Other addresses for the same machine, as typed (see `SavedHost.routes`).
    @State private var routesText = ""
    @State private var presence = HostPresence()
    @State private var workspaceStore = WorkspaceStore.shared
    @State private var password = ""
    /// Fingerprint of the key to authenticate with — auth offers only this one.
    @State private var selectedKeyFP = ""
    @State private var useMosh = false
    @State private var tmuxSession = ""
    @State private var showSFTP = false
    @State private var showImport = false
    @State private var busy = false
    /// The saved host the pointer is hovering (iPad) — reveals its quick-connect button.
    @State private var hoveredHostID: UUID?
    @State private var error: String?
    @State private var notice: String?
    @State private var pendingHostKey: HostKey?
    @State private var pendingAction: PendingAction = .connect
    // A bastion (ProxyJump) host key awaiting trust — prompted + trusted under the
    // bastion's own host/port before we ever authenticate to it.
    @State private var pendingJumpKey: HostKey?
    @State private var pendingJumpHost = ""
    @State private var pendingJumpPort: UInt16 = 22

    var body: some View {
        paneLayout
        .navigationTitle("Connect")
        .onAppear { ensureKeySelection() }
        .task { await presence.watch { hostStore.hosts } }
        .onChange(of: hostStore.hosts) { _, hosts in presence.refresh(hosts) }
        .onChange(of: store.identities) { _, _ in ensureKeySelection() }
        .toolbar {
            if !hostStore.hosts.isEmpty { EditButton() }
        }
        .sheet(isPresented: $showSFTP) {
            if let p = UInt16(port), p > 0 {
                SFTPBrowserView(host: host, port: p, user: user, keyBlob: selectedKey?.blob)
            }
        }
        .sheet(isPresented: $showImport) { ImportConfigView() }
        .alert("Verify host key", isPresented: Binding(get: { pendingHostKey != nil }, set: { if !$0 { pendingHostKey = nil } })) {
            // First-trust is the normal path, not destructive — keep it non-alarming.
            // A changed/mismatched key never reaches this alert; it surfaces as the
            // "HOST KEY CHANGED" error banner instead.
            Button("Trust") { trustAndContinue() }
            Button("Cancel", role: .cancel) { pendingHostKey = nil }
        } message: {
            if let key = pendingHostKey {
                Text("""
                First connection to \(user)@\(host):\(port).

                \(key.keyType)
                \(key.fingerprint)

                Only trust this if the fingerprint matches what the server's admin gave you (e.g. `ssh-keygen -lf` on the host). Trusting an unverified key can expose your session to interception.
                """)
            }
        }
        .alert("Verify jump host key", isPresented: Binding(get: { pendingJumpKey != nil }, set: { if !$0 { pendingJumpKey = nil } })) {
            Button("Trust") { trustJumpAndContinue() }
            Button("Cancel", role: .cancel) { pendingJumpKey = nil }
        } message: {
            if let key = pendingJumpKey {
                Text("""
                First connection to the jump host \(pendingJumpHost):\(pendingJumpPort).

                \(key.keyType)
                \(key.fingerprint)

                You're routing through this bastion to reach \(host). Trust it only if the fingerprint matches what its admin gave you.
                """)
            }
        }
    }

    @ViewBuilder private func statusDot(for s: TerminalSession) -> some View {
        switch s.status {
        case .connected: Circle().fill(s.isStale ? .yellow : .green).frame(width: 8, height: 8)
        case .connecting: ProgressView().controlSize(.mini)
        case .disconnected: Circle().fill(.orange).frame(width: 8, height: 8)
        }
    }

    /// Saved hosts grouped by folder: named groups first (alphabetical), then ungrouped.
    // MARK: layout

    /// Two columns on iPad (saved hosts beside the form), one scroll on iPhone.
    @ViewBuilder private var paneLayout: some View {
        if hSize == .regular {
            HStack(spacing: 0) {
                Form { PhoneInboxSection(); activeSection; handoffSection; workspacesSection; savedSections }
                    .frame(maxWidth: Layout.sidebarWidth)
                Divider()
                Form {
                    serverSection; keySection; passwordSection
                    actionsSection; importSection; messagesSection
                }
            }
        } else {
            Form {
                PhoneInboxSection(); activeSection; handoffSection; workspacesSection; savedSections; serverSection; keySection
                passwordSection; actionsSection; importSection; messagesSection
            }
        }
    }

    @ViewBuilder private var activeSection: some View {
        if !sessions.sessions.isEmpty {
            Section("Active") {
                ForEach(sessions.sessions) { s in
                    Button { sessions.activate(s) } label: {
                        HStack {
                            Image(systemName: "terminal").foregroundStyle(.secondary)
                            Text(s.title).foregroundStyle(.primary)
                            Spacer()
                            statusDot(for: s)
                        }
                    }
                }
                .onDelete { offsets in
                    offsets.map { sessions.sessions[$0] }.forEach { s in
                        surfaces.drop(s.id); sessions.close(s)
                    }
                }
            }
        }
    }

    /// The user's projects: tap one and choose the machine to open it on.
    @ViewBuilder private var workspacesSection: some View {
        if !workspaceStore.workspaces.isEmpty {
            Section {
                ForEach(workspaceStore.workspaces) { workspace in
                    let machines = workspace.hosts.compactMap { SessionOpener.savedHost(named: $0, in: hostStore.hosts) }
                    Menu {
                        ForEach(machines) { machine in
                            Button("Open on \(machine.label.isEmpty ? machine.host : machine.label)") {
                                SessionOpener.open(workspace, on: machine, sessions: sessions, store: store, knownHosts: knownHostsStore)
                            }
                        }
                        if machines.isEmpty { Text("None of its hosts are saved on this device") }
                    } label: {
                        HStack {
                            Image(systemName: "folder").foregroundStyle(Brand.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(workspace.name).foregroundStyle(Color.primary)
                                Text("\(workspace.path) · \(machines.count) machine\(machines.count == 1 ? "" : "s")")
                                    .font(.caption).foregroundStyle(Color.secondary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                            .multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Color.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Workspaces")
            } footer: {
                Text("Opens the workspace's tmux session on the machine you pick, so the same work is under the same name everywhere. Workspaces are created on a Mac and arrive here by sync.")
            }
        }
    }

    /// Sessions open on the user's other devices, one tap from open here.
    @ViewBuilder private var handoffSection: some View {
        if !handoff.offers.isEmpty {
            Section {
                ForEach(handoff.offers) { offer in
                    Button { loadOffer(offer); attemptConnect() } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(offer.session.title).foregroundStyle(.primary)
                                Text(SessionHandoffStore.caption(for: offer))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(offer.continuesWork ? "Continue" : "Open")
                                .font(.callout.weight(.medium)).foregroundStyle(Brand.accent)
                        }
                    }
                    .disabled(busy)
                }
            } header: {
                Text("On Your Other Devices")
            } footer: {
                Text("Sessions with a tmux session pick up where the other device left off. Others start a new shell on the same server.")
            }
        }
    }

    @ViewBuilder private var savedSections: some View {
        if hostStore.hosts.isEmpty {
            Section("Saved") {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "bookmark").font(.title3).foregroundStyle(.secondary)
                    Text("No saved hosts yet").font(.callout.weight(.medium))
                    Text("Fill in a server, then **Save host** to keep it here for one-tap connect.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
        }
        ForEach(groupedHosts, id: \.0) { groupName, groupHosts in
            Section(groupName ?? "Saved") {
                ForEach(groupHosts) { entry in
                    HStack(spacing: 8) {
                        Button { loadHost(entry) } label: {
                            savedRow(entry).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        // Always visible so it works on touch (not just pointer); hover just
                        // brightens it. Loads the host and connects in one tap.
                        Button { loadHost(entry); attemptConnect() } label: {
                            Text("Connect").font(.callout.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Brand.accent)
                        .help("Connect")
                        .accessibilityLabel("Connect to \(entry.label.isEmpty ? "\(entry.user)@\(entry.host)" : entry.label)")
                        .disabled(busy)
                        .opacity(hoveredHostID == entry.id ? 1 : 0.7)
                    }
                    .onHover { hovering in
                        withAnimation(.easeInOut(duration: 0.12)) {
                            if hovering { hoveredHostID = entry.id }
                            else if hoveredHostID == entry.id { hoveredHostID = nil }
                        }
                    }
                }
                .onDelete { offsets in offsets.map { groupHosts[$0] }.forEach(hostStore.remove) }
            }
        }
    }

    @ViewBuilder private var serverSection: some View {
        Section("Server") {
            FieldRow(label: "name") {
                TextField("optional · e.g. Production", text: $name).autocorrectionDisabled()
            }
            FieldRow(label: "host") {
                TextField("example.com", text: $host).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("22", text: $port).keyboardType(.numberPad).frame(width: 52).multilineTextAlignment(.trailing)
            }
            FieldRow(label: "user") {
                TextField("root", text: $user).autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            FieldRow(label: "group") {
                TextField("optional", text: $group).autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            FieldRow(label: "jump") {
                TextField("optional · user@host[:port]", text: $jump).autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            FieldRow(label: "also at") {
                TextField("optional · other addresses", text: $routesText)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).disabled(hasJump)
            }
            if !routesText.trimmingCharacters(in: .whitespaces).isEmpty && !hasJump {
                Text("The same machine under other names — a LAN name, a tailnet name. The connection goes to whichever answers first; the host key is checked the same either way.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Use mosh (UDP · survives roaming)", isOn: $useMosh).disabled(hasJump)
            if hasJump {
                Text("Via a jump host, only a shell tunnels through — mosh, SFTP, and key install go direct and are off. The bastion uses your key; any password is for the target only.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if useMosh {
                Text("Starts mosh-server over SSH, then roams over UDP across sleep and network changes. Needs mosh-server on the host and key-based login.")
                    .font(.caption).foregroundStyle(.secondary)
                FieldRow(label: "tmux") {
                    TextField("optional · session name", text: $tmuxSession)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                Text("Recommended for real work: attach a persistent tmux session (`tmux new-session -A -s …`). Auto reconnect and app relaunch will re-attach here instead of opening a fresh shell.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var keySection: some View {
        if !store.identities.isEmpty {
            Section("Key") {
                Picker("Authenticate with", selection: $selectedKeyFP) {
                    ForEach(store.identities, id: \.blob) { id in
                        Text(keyLabel(id)).tag(fp(id))
                    }
                }
                Text("Only this key is offered, so a host that limits auth attempts won't reject you.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            // First-run dead-end: with no keys, key/mosh/jump connects are disabled
            // and there's no hint why. Explain it and offer a one-tap way out —
            // generate a key inline (user-initiated, never silent on launch) or jump
            // to the Keys tab. Password login below still works without a key.
            Section("Key") {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "key").font(.title3).foregroundStyle(.secondary)
                    Text("No keys yet").font(.callout.weight(.medium))
                    Text("Key, mosh, and jump-host connections need an SSH key. Generate one to get started, or add your own on the Keys tab. (Password login below works without a key.)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                Button("Generate an Ed25519 key") {
                    // Generation updates store.identities, and ensureKeySelection()
                    // (onChange) auto-selects the new key.
                    Task { await store.generateKey(.ed25519) }
                }
                Button("Add a key on the Keys tab") { homeTab?.wrappedValue = "keys" }
                    .disabled(homeTab == nil)
            }
        }
    }

    @ViewBuilder private var passwordSection: some View {
        Section("Password (optional)") {
            SecureField("for login or installing a key", text: $password).textContentType(.password)
            Text(password.isEmpty
                 ? "Empty: connect with your key (\(store.identities.count) available)."
                 : "Set: connect with the password, or install your key below.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Why Connect is disabled, so an empty form reads as "fill this in", not
    /// "broken button". Short, leads with the host (the first thing needed).
    private var connectHint: String? {
        guard !busy else { return nil }
        if host.isEmpty || user.isEmpty { return "Enter a host to connect over SSH." }
        let needsCredential = (useMosh || hasJump) ? store.identities.isEmpty
                                                   : (password.isEmpty && store.identities.isEmpty)
        guard needsCredential else { return nil }
        return store.identities.isEmpty ? "Add a key on the Keys tab to connect."
                                        : "Enter a password or select a key to connect."
    }

    @ViewBuilder private var actionsSection: some View {
        Section {
            Button(busy ? "Working…" : (useMosh && !hasJump ? "Connect (mosh)" : "Connect")) { attemptConnect() }
                .buttonStyle(.brand)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color.clear)
                .disabled(busy || host.isEmpty || user.isEmpty
                          || (useMosh || hasJump ? store.identities.isEmpty : (password.isEmpty && store.identities.isEmpty)))
            Button("Browse files (SFTP)") { if let p = UInt16(port), p > 0 { showSFTP = true } }
                .disabled(busy || host.isEmpty || user.isEmpty || store.identities.isEmpty || hasJump)
            Button("Install my key (ssh-copy-id)") { attemptInstall() }
                .disabled(busy || host.isEmpty || user.isEmpty || password.isEmpty || store.identities.isEmpty || hasJump)
            Button("Save host") { saveHost() }
                .disabled(host.isEmpty || user.isEmpty)
        } footer: {
            if let connectHint { Text(connectHint) }
        }
    }

    @ViewBuilder private var importSection: some View {
        Section {
            Button("Import from OpenSSH (config · known_hosts · keys)") { showImport = true }
        }
    }

    @ViewBuilder private var messagesSection: some View {
        if let notice {
            Section { Text(notice).foregroundStyle(Brand.accent).font(.callout) }
        }
        if let error {
            Section { Text(error).foregroundStyle(.red).font(.callout) }
        }
    }

    private var groupedHosts: [(String?, [SavedHost])] {
        let groups = Dictionary(grouping: hostStore.hosts) { (h: SavedHost) -> String? in
            let g = h.group?.trimmingCharacters(in: .whitespaces)
            return (g?.isEmpty == false) ? g : nil
        }
        let named = groups.keys.compactMap { $0 }.sorted().map { ($0 as String?, groups[$0]!) }
        let ungrouped = groups[nil].map { [(String?.none, $0)] } ?? []
        return named + ungrouped
    }

    @ViewBuilder private func savedRow(_ entry: SavedHost) -> some View {
        let title = entry.label.isEmpty ? "\(entry.user)@\(entry.host)" : entry.label
        let subtitle = "\(entry.user)@\(entry.host):\(entry.port)" + (entry.jump.map { " ⇢ \($0)" } ?? "")
        VStack(alignment: .leading) {
            HStack(spacing: 6) {
                if let state = presence.states[entry.id] {
                    Circle().fill(state == .unreachable ? Color.red : state == .checking ? Color.gray : Color.green)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel(state == .unreachable ? "Unreachable" : state == .checking ? "Checking" : "Reachable")
                }
                Text(title).foregroundStyle(.primary)
                if entry.useMosh == true { tag("mosh", .green) }
                if entry.jump?.isEmpty == false { tag("via jump", .orange) }
            }
            Text(subtitle + presenceNote(for: entry)).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func presenceNote(for entry: SavedHost) -> String {
        switch presence.states[entry.id] {
        case .reachable(let route): return route == entry.host ? "" : " · via \(route)"
        case .unreachable: return " · unreachable"
        default: return ""
        }
    }

    /// Tell the transport about addresses typed but not saved, before dialing.
    private func registerRoutes() {
        RouteBook.shared.set(hasJump ? [] : HostRoutes.parse(routesText, excluding: host), for: host)
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: key selection

    private func fp(_ id: SSHPublicKey) -> String { SSHKeyFormat.fingerprint(ofPublicKeyBlob: id.blob) }

    /// The currently chosen identity (the one auth will offer).
    private var selectedKey: SSHPublicKey? { store.identities.first { fp($0) == selectedKeyFP } }

    private func keyLabel(_ id: SSHPublicKey) -> String {
        let kind = store.isSecurityKey(id) ? "FIDO2 security key"
            : store.isYubiKey(id) ? "Smart card"
            : store.isHardware(id) ? "Secure Enclave"
            : id.algorithm.rawValue.replacingOccurrences(of: "ssh-", with: "")
                .replacingOccurrences(of: "ecdsa-sha2-nistp256", with: "ecdsa")
        return id.comment.isEmpty ? kind : "\(id.comment) · \(kind)"
    }

    /// Keep a valid key selected (default to the first) — auth always offers
    /// exactly one chosen key, so the picker must never be empty when keys exist.
    private func ensureKeySelection() {
        if !store.identities.contains(where: { fp($0) == selectedKeyFP }) {
            selectedKeyFP = store.identities.first.map(fp) ?? ""
        }
    }

    /// The tmux session to attach, sanitized to the bootstrap's shell-safe set
    /// (nil when blank). Persisted on the host and applied to mosh connections.
    private var tmuxName: String? { MoshBootstrap.sanitizedTmuxName(tmuxSession) }

    /// Load a session that is open on another device. The key it used there is
    /// chosen if this device has it too; a hardware key doesn't travel, so
    /// otherwise the key saved for that host here, or the default, is used.
    private func loadOffer(_ offer: HandoffOffer) {
        let s = offer.session
        host = s.host; port = String(s.port); user = s.user
        useMosh = s.useMosh
        group = ""; jump = ""
        tmuxSession = s.tmuxSession ?? ""
        let saved = hostStore.hosts.first { $0.host == s.host && $0.user == s.user }
        name = saved?.label ?? ""
        routesText = (saved?.routes ?? []).joined(separator: ", ")
        if let blob = s.keyBlob, let mine = store.identities.first(where: { $0.blob == blob }) {
            selectedKeyFP = fp(mine)
        } else if let kid = saved?.keyID, store.identities.contains(where: { fp($0) == kid }) {
            selectedKeyFP = kid
        } else {
            ensureKeySelection()
        }
    }

    private func loadHost(_ saved: SavedHost) {
        name = saved.label
        host = saved.host; port = String(saved.port); user = saved.user
        useMosh = saved.useMosh ?? false
        group = saved.group ?? ""; jump = saved.jump ?? ""
        tmuxSession = saved.tmuxSession ?? ""
        routesText = (saved.routes ?? []).joined(separator: ", ")
        // Restore the saved key if it still exists, else fall back to the default.
        if let kid = saved.keyID, store.identities.contains(where: { fp($0) == kid }) {
            selectedKeyFP = kid
        } else {
            ensureKeySelection()
        }
    }

    /// Fire "run on connect" snippets once the shell has settled.
    private func runStartupSnippets(on session: TerminalSession) {
        let startup = snippetStore.runOnConnect
        guard !startup.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            for s in startup { session.runCommand(s.command) }
        }
    }

    private func saveHost() {
        hostStore.add(SavedHost(label: name.trimmingCharacters(in: .whitespacesAndNewlines), host: host, port: Int(port) ?? 22, user: user,
                                useMosh: useMosh,
                                jump: jump.trimmingCharacters(in: .whitespaces).isEmpty ? nil : jump.trimmingCharacters(in: .whitespaces),
                                group: group.trimmingCharacters(in: .whitespaces).isEmpty ? nil : group.trimmingCharacters(in: .whitespaces),
                                keyID: selectedKeyFP.isEmpty ? nil : selectedKeyFP,
                                tmuxSession: tmuxName,
                                routes: { let r = HostRoutes.parse(routesText, excluding: host); return r.isEmpty || hasJump ? nil : r }()))
    }

    private enum JumpParseError: Error { case invalidPort }

    /// Parse the first hop of a ProxyJump spec ("user@bastion[:port]"); a missing
    /// user falls back to the target user. Returns nil when no jump is set, and
    /// throws when a port is given but isn't a valid 1...65535 (no silent fallback
    /// to 22 that could authenticate to / trust the wrong bastion endpoint).
    private func parsedJump() throws -> SSHShell.JumpHop? {
        let spec = jump.trimmingCharacters(in: .whitespaces)
        guard let first = spec.split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces),
              !first.isEmpty else { return nil }
        let who: String, hostPort: String
        if let at = first.firstIndex(of: "@") {
            who = String(first[first.startIndex..<at]); hostPort = String(first[first.index(after: at)...])
        } else { who = user; hostPort = first }
        if let colon = hostPort.lastIndex(of: ":"), colon != hostPort.startIndex {
            let h = String(hostPort[hostPort.startIndex..<colon])
            guard let p = UInt16(hostPort[hostPort.index(after: colon)...]), p > 0 else {
                throw JumpParseError.invalidPort
            }
            return SSHShell.JumpHop(host: h, port: p, user: who)
        }
        return SSHShell.JumpHop(host: hostPort, port: 22, user: who)
    }

    private func attemptConnect() {
        guard let portValue = UInt16(port), portValue > 0 else { error = "Invalid port."; return }
        registerRoutes()
        if useMosh && !hasJump { attemptConnectMosh(portValue); return }   // jump ⇒ shell only
        let hop: SSHShell.JumpHop?
        do { hop = try parsedJump() }
        catch { self.error = "Jump host port must be a number from 1 to 65535."; return }
        error = nil; notice = nil; busy = true
        let shell = SSHShell()
        let known = knownHostsStore.knownHosts
        let pw = password.isEmpty ? nil : password
        let keyBlob = selectedKey?.blob
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await shell.connect(host: host, port: portValue, user: user, agent: store.agent,
                                        knownHosts: known, password: pw, jump: hop, keyBlob: keyBlob)
                await MainActor.run {
                    busy = false
                    let baseTitle = displayName.isEmpty ? "\(user)@\(host)" : displayName
                    let title = hop.map { "\(baseTitle) ⇢ \($0.host)" } ?? baseTitle
                    let spec = TerminalSession.Spec(host: host, port: portValue, user: user,
                                                    agent: store.agent,
                                                    knownHosts: knownHostsStore.knownHosts, jump: hop,
                                                    keyBlob: keyBlob)
                    let s = TerminalSession(spec: spec, title: title)
                    // Persist for auto-reconnect only when there's no jump host —
                    // restoring a session without re-establishing its bastion could
                    // connect to / trust the wrong endpoint.
                    if hop == nil {
                        s.restorable = RestorableSession(id: s.id, title: title, host: host,
                                                         port: portValue, user: user, useMosh: false,
                                                         keyBlob: keyBlob, tmuxSession: nil)
                    }
                    s.adopt(shell)
                    sessions.add(s)
                    runStartupSnippets(on: s)
                    password = ""
                }
            } catch let e as SSHShellError {
                await MainActor.run { busy = false; handle(e, action: .connect) }
            } catch {
                await MainActor.run { busy = false; self.error = "\(error)" }
            }
        }
    }

    private func attemptConnectMosh(_ portValue: UInt16) {
        error = nil; notice = nil; busy = true
        let spec = TerminalSession.Spec(host: host, port: portValue, user: user, agent: store.agent,
                                        knownHosts: knownHostsStore.knownHosts, useMosh: true,
                                        keyBlob: selectedKey?.blob, tmuxSession: tmuxName)
        let hostName = host, userName = user
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = "\(displayName.isEmpty ? "\(userName)@\(hostName)" : displayName) · mosh"
        // The session id is minted up front: the bootstrap records the server it
        // starts against it, so a later reconnect knows which server it replaced
        // and can reap it (see MoshServerRegistry).
        let sessionID = UUID()
        Task {
            do {
                let connect = try await MoshBootstrap.connect(spec: spec, sessionID: sessionID)
                let mosh = MoshSession()
                mosh.serverPID = connect.pid
                if let err = mosh.open(host: RouteBook.shared.address(for: hostName), port: connect.port, key: connect.key, cols: 80, rows: 24) {
                    connect.transfer.disconnect()
                    // Started but unreachable — mark it for the next connect to reap.
                    if let pid = connect.pid {
                        MoshServerRegistry.shared.abandon(
                            pid: pid, hostKey: MoshServerRegistry.hostKey(host: hostName, port: portValue, user: userName))
                    }
                    throw MoshBootstrap.Failure.noConnectLine(err)
                }
                await MainActor.run {
                    busy = false
                    let s = TerminalSession(id: sessionID, spec: spec, title: title)
                    s.restorable = RestorableSession(id: s.id, title: s.title, host: hostName,
                                                     port: portValue, user: userName, useMosh: true,
                                                     keyBlob: spec.keyBlob, tmuxSession: spec.tmuxSession)
                    s.adopt(mosh, transfer: connect.transfer)
                    sessions.add(s)
                    runStartupSnippets(on: s)
                    password = ""
                }
            } catch let e as SSHShellError {
                await MainActor.run { busy = false; handle(e, action: .connect) }
            } catch {
                await MainActor.run { busy = false; self.error = TerminalSession.describe(error) }
            }
        }
    }

    private func attemptInstall() {
        guard let portValue = UInt16(port), portValue > 0 else { error = "Invalid port."; return }
        registerRoutes()
        error = nil; notice = nil; busy = true
        // Install just the chosen key (the one you'll authenticate with), not every key.
        let lines = (selectedKey.map { [$0] } ?? store.identities).map(authorizedKeysLine)
        let known = knownHostsStore.knownHosts
        let pw = password
        Task {
            do {
                try await SSHShell.installPublicKeys(lines, host: host, port: portValue, user: user,
                                                     password: pw, knownHosts: known)
                await MainActor.run {
                    busy = false
                    password = ""   // don't keep the password in UI state after use
                    notice = "Installed \(lines.count) key(s). Tap Connect."
                }
            } catch let e as SSHShellError {
                await MainActor.run { busy = false; handle(e, action: .install) }
            } catch {
                await MainActor.run { busy = false; self.error = TerminalSession.describe(error) }
            }
        }
    }

    private func handle(_ e: SSHShellError, action: PendingAction) {
        switch e {
        case .unknownHostKey(let key):
            pendingHostKey = key
            pendingAction = action
        case let .unknownJumpHostKey(key, jumpHost, jumpPort):
            pendingJumpKey = key; pendingJumpHost = jumpHost; pendingJumpPort = jumpPort
            pendingAction = action
        case .hostKeyMismatch(let stored, let presented):
            error = "⚠️ HOST KEY CHANGED — possible interception.\nstored: \(stored)\nnow:    \(presented)"
        case .jumpHostKeyMismatch(let stored, let presented):
            error = "⚠️ JUMP HOST KEY CHANGED — possible interception.\nstored: \(stored)\nnow:    \(presented)"
        default:
            error = TerminalSession.describe(e)
        }
    }

    private func trustAndContinue() {
        guard let key = pendingHostKey, let portValue = UInt16(port) else { return }
        knownHostsStore.trust(host: host, port: portValue, key: key)
        pendingHostKey = nil
        switch pendingAction {
        case .connect: attemptConnect()
        case .install: attemptInstall()
        }
    }

    private func trustJumpAndContinue() {
        guard let key = pendingJumpKey else { return }
        knownHostsStore.trust(host: pendingJumpHost, port: pendingJumpPort, key: key)
        pendingJumpKey = nil
        switch pendingAction {
        case .connect: attemptConnect()
        case .install: attemptInstall()
        }
    }
}
