import SwiftUI

// MARK: - Entwurfs-Modelle

/// Quelle oder Ziel einer Regel: Gruppen, ein einzelner Peer oder eine Netzwerk-Ressource.
struct EndpointDraft: Hashable {
    enum Kind: String, CaseIterable, Identifiable {
        case groups = "Gruppen", peer = "Peer", resource = "Ressource"
        var id: String { rawValue }
    }

    var kind: Kind = .groups
    var groups: [String] = []
    var peerID = ""
    var resourceID = ""
    var resourceType = "host"

    init() {}

    init(groups: JSONValue?, resource: JSONValue?) {
        if let r = resource, let id = r["id"]?.stringValue, !id.isEmpty {
            let type = r["type"]?.stringValue ?? "host"
            if type == "peer" { kind = .peer; peerID = id } else { kind = .resource; resourceID = id; resourceType = type }
        } else {
            kind = .groups
            self.groups = PolicyDraft.ids(groups)
        }
    }

    var isEmpty: Bool {
        switch kind {
        case .groups: return groups.isEmpty
        case .peer: return peerID.isEmpty
        case .resource: return resourceID.isEmpty
        }
    }

    /// Schreibt entweder `<groupsKey>` oder `<resourceKey>` – nie beides (sonst lehnt der Server ab).
    func apply(to r: inout JSONValue, groupsKey: String, resourceKey: String) {
        r[groupsKey] = nil
        r[resourceKey] = nil
        switch kind {
        case .groups: r[groupsKey] = .strings(groups)
        case .peer: r[resourceKey] = .object(["id": .string(peerID), "type": .string("peer")])
        case .resource: r[resourceKey] = .object(["id": .string(resourceID), "type": .string(resourceType)])
        }
    }

    @MainActor func label(_ store: AppStore) -> String {
        switch kind {
        case .groups: return groups.isEmpty ? "–" : groups.map { store.groupName($0) }.joined(separator: ", ")
        case .peer: return "Peer " + store.peerName(peerID)
        case .resource: return store.resources.first { $0.id == resourceID }.map { "\($0.name) (\($0.address))" } ?? "Ressource"
        }
    }
}

struct RuleDraft: Identifiable, Hashable {
    var id = UUID()
    var ruleID: String?
    var raw: JSONValue = .object([:])
    var name = ""
    var description = ""
    var enabled = true
    var action = "accept"
    var proto = "all"
    var bidirectional = true
    var ports = ""
    var source = EndpointDraft()
    var destination = EndpointDraft()
    /// netbird-ssh: Gruppen-ID → lokale Benutzer (kommagetrennt)
    var sshUsers: [String: String] = [:]

    init() {}

    init(raw: JSONValue) {
        self.raw = raw
        ruleID = raw["id"]?.stringValue
        name = raw["name"]?.stringValue ?? ""
        description = raw["description"]?.stringValue ?? ""
        enabled = raw["enabled"]?.boolValue ?? true
        action = raw["action"]?.stringValue ?? "accept"
        proto = raw["protocol"]?.stringValue ?? "all"
        bidirectional = raw["bidirectional"]?.boolValue ?? true
        let single = raw["ports"]?.stringArray ?? []
        let ranges = (raw["port_ranges"]?.arrayValue ?? []).compactMap { pr -> String? in
            guard let a = pr["start"]?.intValue, let b = pr["end"]?.intValue else { return nil }
            return a == b ? "\(a)" : "\(a)-\(b)"
        }
        ports = (single + ranges).joined(separator: ", ")
        source = EndpointDraft(groups: raw["sources"], resource: raw["sourceResource"])
        destination = EndpointDraft(groups: raw["destinations"], resource: raw["destinationResource"])
        for (g, users) in raw["authorized_groups"]?.objectValue ?? [:] {
            sshUsers[g] = users.stringArray.joined(separator: ", ")
        }
    }

    var hasPorts: Bool { proto == "tcp" || proto == "udp" }
    /// Bei Netzwerk-Ressourcen als Ziel ist nur eine Richtung sinnvoll
    var directionLocked: Bool { destination.kind == .resource }

    var parsedPorts: [(Int, Int)]? {
        var out: [(Int, Int)] = []
        for p in ServiceDraft.list(ports) {
            let parts = p.split(separator: "-", omittingEmptySubsequences: false).map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard (1...2).contains(parts.count), parts.allSatisfy({ $0 != nil && (1...65535).contains($0!) }) else { return nil }
            let a = parts[0]!, b = parts.count == 2 ? parts[1]! : parts[0]!
            guard a <= b else { return nil }
            out.append((a, b))
        }
        return out
    }

    var validationError: String? {
        if source.isEmpty { return "Quelle wählen" }
        if destination.isEmpty { return "Ziel wählen" }
        if hasPorts && parsedPorts == nil { return "Ungültige Ports – z. B. 22, 443, 8000-8100" }
        return nil
    }

    func json(policyName: String, index: Int) -> JSONValue {
        var r = raw.objectValue == nil ? JSONValue.object([:]) : raw
        if let ruleID { r["id"] = .string(ruleID) } else { r["id"] = nil }
        r["name"] = .string(name.isEmpty ? (index == 0 ? policyName : "\(policyName) \(index + 1)") : name)
        r["description"] = .string(description)
        r["enabled"] = .bool(enabled)
        r["action"] = .string(action)
        r["protocol"] = .string(proto)
        r["bidirectional"] = .bool(directionLocked ? false : bidirectional)
        source.apply(to: &r, groupsKey: "sources", resourceKey: "sourceResource")
        destination.apply(to: &r, groupsKey: "destinations", resourceKey: "destinationResource")

        // ports und port_ranges schließen sich gegenseitig aus
        r["ports"] = nil
        r["port_ranges"] = nil
        if hasPorts, let list = parsedPorts, !list.isEmpty {
            if list.contains(where: { $0.0 != $0.1 }) {
                r["port_ranges"] = .array(list.map { .object(["start": .int($0.0), "end": .int($0.1)]) })
            } else {
                r["ports"] = .strings(list.map { String($0.0) })
            }
        }

        r["authorized_groups"] = nil
        if proto == "netbird-ssh", source.kind == .groups {
            let mapped = source.groups.map { g in (g, ServiceDraft.list(sshUsers[g] ?? "")) }
            if mapped.contains(where: { !$0.1.isEmpty }) {
                r["authorized_groups"] = .object(Dictionary(mapped.map { ($0.0, JSONValue.strings($0.1)) }, uniquingKeysWith: { a, _ in a }))
            }
        }
        return r
    }
}

struct PolicyDraft {
    var raw: JSONValue = .object([:])
    var name = ""
    var description = ""
    var enabled = true
    var postureChecks: [String] = []
    var rules: [RuleDraft] = [RuleDraft()]

    init() {}

    init(raw: JSONValue) {
        self.raw = raw
        name = raw["name"]?.stringValue ?? ""
        description = raw["description"]?.stringValue ?? ""
        enabled = raw["enabled"]?.boolValue ?? true
        postureChecks = raw["source_posture_checks"]?.stringArray ?? []
        rules = (raw["rules"]?.arrayValue ?? []).map(RuleDraft.init(raw:))
        if rules.isEmpty { rules = [RuleDraft()] }
    }

    static func ids(_ v: JSONValue?) -> [String] {
        (v?.arrayValue ?? []).compactMap { $0.stringValue ?? $0["id"]?.stringValue }
    }

    var validationError: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Name fehlt" }
        if rules.isEmpty { return "Mindestens eine Regel" }
        for (i, r) in rules.enumerated() {
            if let e = r.validationError { return rules.count > 1 ? "Regel \(i + 1): \(e)" : e }
        }
        return nil
    }

    func json() -> JSONValue {
        var p = raw.objectValue == nil ? JSONValue.object([:]) : raw
        p["id"] = nil
        p["name"] = .string(name.trimmingCharacters(in: .whitespaces))
        p["description"] = .string(description)
        p["enabled"] = .bool(enabled)
        p["source_posture_checks"] = .strings(postureChecks)
        p["rules"] = .array(rules.enumerated().map { $0.element.json(policyName: name, index: $0.offset) })
        return p
    }
}

// MARK: - Liste

struct PoliciesView: View {
    @Environment(AppStore.self) private var store
    @State private var showCreate = false
    @State private var search = ""

    var filtered: [NBPolicy] {
        guard !search.isEmpty else { return store.policies }
        return store.policies.filter { p in
            p.name.localizedCaseInsensitiveContains(search)
                || p.rules.contains { r in
                    ((r.sources ?? []) + (r.destinations ?? [])).contains { $0.name.localizedCaseInsensitiveContains(search) }
                        || r.portText.contains(search)
                }
        }
    }

    var body: some View {
        List {
            Section {
                NavigationLink { PostureChecksView() } label: {
                    HStack {
                        Label("Posture-Checks", systemImage: "checkmark.seal")
                        Spacer()
                        Text("\(store.postureChecks.count)").foregroundStyle(.secondary)
                    }
                }
            }
            .listRowBackground(Rectangle().fill(.ultraThinMaterial))

            Section {
                if store.policies.isEmpty { Text("Keine Richtlinien").foregroundStyle(.secondary) }
                ForEach(filtered) { p in
                    NavigationLink { PolicyEditorView(policyID: p.id) } label: { PolicyRow(policy: p) }
                        .swipeActions {
                            Button(role: .destructive) {
                                Task {
                                    if await store.perform({ try await $0.deletePolicy(p.id) }) {
                                        store.policies.removeAll { $0.id == p.id }
                                    }
                                }
                            } label: { Label("Löschen", systemImage: "trash") }
                            Button { Task { await toggle(p) } } label: {
                                Label(p.enabled ? "Aus" : "An", systemImage: "power")
                            }
                            .tint(.orange)
                        }
                }
            } footer: {
                Text("NetBird blockiert standardmäßig alles. Erst eine Richtlinie erlaubt Verbindungen – zwischen Gruppen, zu einzelnen Peers oder zu Netzwerk-Ressourcen.")
            }
            .listRowBackground(Rectangle().fill(.ultraThinMaterial))
        }
        .glassScreen()
        .navigationTitle("Zugriffsrichtlinien")
        .searchable(text: $search, prompt: "Name, Gruppe, Port …")
        .refreshable { await reload() }
        .task { await reload() }
        .toolbar {
            Button { showCreate = true } label: { Image(systemName: "plus.circle.fill") }
        }
        .sheet(isPresented: $showCreate) { NavigationStack { PolicyEditorView(policyID: nil) } }
    }

    private func reload() async {
        async let a: Void = store.loadPolicies()
        async let b: Void = store.loadPostureChecks()
        _ = await (a, b)
        if store.resources.isEmpty { await store.loadResources() }
    }

    private func toggle(_ p: NBPolicy) async {
        _ = await store.perform { api in
            var draft = PolicyDraft(raw: try await api.rawPolicy(p.id))
            draft.enabled.toggle()
            let updated = try await api.updatePolicyRaw(p.id, draft.json())
            if let i = store.policies.firstIndex(where: { $0.id == p.id }) { store.policies[i] = updated }
        }
    }
}

struct PolicyRow: View {
    @Environment(AppStore.self) private var store
    let policy: NBPolicy

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: policy.enabled ? "checkmark.shield.fill" : "shield.slash")
                    .foregroundStyle(policy.enabled ? Color.nbOnline : .secondary)
                Text(policy.name).font(.subheadline.weight(.semibold))
                Spacer()
                if !(policy.sourcePostureChecks ?? []).isEmpty {
                    Pill(text: "\(policy.sourcePostureChecks!.count) Posture", color: .nbTeal, systemImage: "checkmark.seal")
                }
            }
            ForEach(Array(policy.rules.enumerated()), id: \.offset) { _, r in
                HStack(spacing: 4) {
                    Text(endpoint(r.sources, r.sourceResource))
                    Image(systemName: r.bidirectional ? "arrow.left.arrow.right" : "arrow.right")
                    Text(endpoint(r.destinations, r.destinationResource))
                }
                .font(.caption).foregroundStyle(r.enabled ? .secondary : .tertiary).lineLimit(1)
                HStack(spacing: 4) {
                    Pill(text: r.protocol == "netbird-ssh" ? "SSH" : r.protocol.uppercased(), color: .nbBlue)
                    if r.protocol == "tcp" || r.protocol == "udp" { Pill(text: r.portText, color: .gray) }
                    if r.action == "drop" { Pill(text: "blockieren", color: .red) }
                    if !r.enabled { Pill(text: "Regel aus", color: .gray) }
                }
            }
        }
    }

    private func endpoint(_ groups: [GroupMinimum]?, _ res: ResourceRef?) -> String {
        if let res {
            if res.type == "peer" { return "🖥 " + store.peerName(res.id) }
            return store.resources.first { $0.id == res.id }?.name ?? "Ressource"
        }
        return (groups ?? []).map(\.name).joined(separator: ", ")
    }
}

// MARK: - Editor

struct PolicyEditorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let policyID: String?
    /// Vorbelegung: neue Richtlinie mit diesem Peer als Ziel
    var presetDestinationPeer: String? = nil

    @State private var draft = PolicyDraft()
    @State private var loaded = false
    @State private var saving = false
    @State private var errorText: String?
    @State private var confirmDelete = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                TextField("Beschreibung", text: $draft.description)
                Toggle("Aktiv", isOn: $draft.enabled)
            } header: { Text("Richtlinie") }

            Section {
                ForEach($draft.rules) { $rule in
                    NavigationLink { RuleEditorView(rule: $rule, policyName: draft.name) } label: { RuleSummary(rule: rule) }
                }
                .onDelete { idx in
                    draft.rules.remove(atOffsets: idx)
                    if draft.rules.isEmpty { draft.rules = [RuleDraft()] }
                }
                Button {
                    var r = RuleDraft()
                    if let last = draft.rules.last { r.source = last.source }
                    draft.rules.append(r)
                } label: { Label("Regel hinzufügen", systemImage: "plus") }
            } header: { Text("Regeln") } footer: {
                Text("Jede Regel: Quelle → Ziel mit Protokoll und Ports. Ziel kann eine Gruppe, ein einzelner Peer oder eine Netzwerk-Ressource sein.")
            }

            Section {
                if store.postureChecks.isEmpty {
                    Text("Keine Posture-Checks vorhanden").foregroundStyle(.secondary)
                }
                ForEach(store.postureChecks) { c in
                    Button {
                        if let i = draft.postureChecks.firstIndex(of: c.id) { draft.postureChecks.remove(at: i) }
                        else { draft.postureChecks.append(c.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(c.name).foregroundStyle(.primary)
                                Text(c.summary).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if draft.postureChecks.contains(c.id) { Image(systemName: "checkmark").foregroundStyle(Color.nbOrange) }
                        }
                    }
                }
                NavigationLink { PostureChecksView() } label: { Label("Posture-Checks verwalten", systemImage: "slider.horizontal.3") }
            } header: { Text("Posture-Checks (Quelle)") } footer: {
                Text("Die Regel gilt nur für Quell-Peers, die alle gewählten Prüfungen bestehen (z. B. Mindestversion, Standort).")
            }

            Section {
                if let v = draft.validationError {
                    Label(v, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                }
                Button {
                    Task { await save() }
                } label: {
                    if saving { ProgressView().frame(maxWidth: .infinity) } else { Text(policyID == nil ? "Richtlinie anlegen" : "Speichern") }
                }
                .buttonStyle(GlassButtonStyle())
                .listRowBackground(Color.clear)
                .disabled(saving || draft.validationError != nil)
                if policyID != nil {
                    Button("Richtlinie löschen", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .glassScreen()
        .navigationTitle(policyID == nil ? "Neue Richtlinie" : draft.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if policyID == nil { ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } } }
        }
        .task { await load() }
        .alert("Fehler", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
        .confirmationDialog("Richtlinie löschen?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Löschen", role: .destructive) {
                Task {
                    guard let id = policyID else { return }
                    if await store.perform({ try await $0.deletePolicy(id) }) {
                        store.policies.removeAll { $0.id == id }
                        dismiss()
                    }
                }
            }
        }
    }

    private func load() async {
        guard !loaded else { return }
        loaded = true
        if store.resources.isEmpty { await store.loadResources() }
        if store.postureChecks.isEmpty { await store.loadPostureChecks() }
        guard let id = policyID else {
            if let peer = presetDestinationPeer {
                draft.rules[0].destination.kind = .peer
                draft.rules[0].destination.peerID = peer
                draft.rules[0].proto = "tcp"
                draft.name = "Zugriff auf \(store.peerName(peer))"
            }
            return
        }
        do { draft = PolicyDraft(raw: try await store.api().rawPolicy(id)) }
        catch { errorText = error.localizedDescription }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let api = try store.api()
            let body = draft.json()
            if let id = policyID {
                let p = try await api.updatePolicyRaw(id, body)
                if let i = store.policies.firstIndex(where: { $0.id == id }) { store.policies[i] = p }
            } else {
                store.policies.append(try await api.createPolicyRaw(body))
            }
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct RuleSummary: View {
    @Environment(AppStore.self) private var store
    let rule: RuleDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(rule.source.label(store)).lineLimit(1)
                Image(systemName: rule.bidirectional && !rule.directionLocked ? "arrow.left.arrow.right" : "arrow.right")
                Text(rule.destination.label(store)).lineLimit(1)
            }
            .font(.subheadline)
            HStack(spacing: 4) {
                Pill(text: rule.proto == "netbird-ssh" ? "SSH" : rule.proto.uppercased(), color: .nbBlue)
                if rule.hasPorts { Pill(text: rule.ports.isEmpty ? "alle Ports" : rule.ports, color: .gray) }
                if rule.action == "drop" { Pill(text: "blockieren", color: .red) }
                if !rule.enabled { Pill(text: "aus", color: .gray) }
                if rule.validationError != nil { Pill(text: "unvollständig", color: .orange) }
            }
        }
    }
}

struct RuleEditorView: View {
    @Environment(AppStore.self) private var store
    @Binding var rule: RuleDraft
    let policyName: String

    private let quickPorts: [(String, String)] = [
        ("SSH", "22"), ("HTTP", "80"), ("HTTPS", "443"), ("RDP", "3389"), ("DNS", "53"),
        ("SMB", "445"), ("Postgres", "5432"), ("MySQL", "3306"), ("VNC", "5900"), ("WireGuard", "51820"),
    ]

    var body: some View {
        Form {
            Section {
                TextField(policyName.isEmpty ? "Regelname" : policyName, text: $rule.name)
                TextField("Beschreibung", text: $rule.description)
                Toggle("Regel aktiv", isOn: $rule.enabled)
                Picker("Aktion", selection: $rule.action) {
                    Text("Erlauben").tag("accept")
                    Text("Blockieren").tag("drop")
                }
                .pickerStyle(.segmented)
            } header: { Text("Regel") }

            EndpointSection(title: "Quelle", endpoint: $rule.source, allowResource: true)
            EndpointSection(title: "Ziel", endpoint: $rule.destination, allowResource: true)

            Section {
                Picker("Protokoll", selection: $rule.proto) {
                    Text("Alle").tag("all")
                    Text("TCP").tag("tcp")
                    Text("UDP").tag("udp")
                    Text("ICMP").tag("icmp")
                    Text("NetBird-SSH").tag("netbird-ssh")
                }
                if rule.hasPorts {
                    TextField("Ports, z. B. 22, 443, 8000-8100 (leer = alle)", text: $rule.ports)
                        .keyboardType(.numbersAndPunctuation).font(.body.monospaced())
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(quickPorts, id: \.0) { q in
                                Button("\(q.0) \(q.1)") { addPort(q.1) }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                }
                if rule.directionLocked {
                    Label("Bei Netzwerk-Ressourcen gilt die Regel nur in eine Richtung.", systemImage: "arrow.right")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Toggle("In beide Richtungen", isOn: $rule.bidirectional)
                }
            } header: { Text("Protokoll & Ports") } footer: {
                if rule.proto == "netbird-ssh" {
                    Text("Erlaubt den NetBird-SSH-Server auf den Ziel-Peers (Peer-Einstellung „SSH-Server aktiviert“).")
                } else if rule.proto == "icmp" || rule.proto == "all" {
                    Text("Bei „Alle“ und ICMP sind keine Ports möglich.")
                }
            }

            if rule.proto == "netbird-ssh" && rule.source.kind == .groups && !rule.source.groups.isEmpty {
                Section {
                    ForEach(rule.source.groups, id: \.self) { g in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.groupName(g)).font(.subheadline.weight(.semibold))
                            TextField("lokale Benutzer, z. B. root, admin", text: Binding(
                                get: { rule.sshUsers[g] ?? "" },
                                set: { rule.sshUsers[g] = $0 }))
                                .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
                        }
                    }
                } header: { Text("SSH: erlaubte lokale Benutzer") } footer: {
                    Text("Optional. Leer = keine Einschränkung. Wird ein Eintrag gesetzt, muss jede Quell-Gruppe Benutzer erhalten.")
                }
            }

            if let v = rule.validationError {
                Section { Label(v, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange) }
            }
        }
        .glassScreen()
        .navigationTitle(rule.name.isEmpty ? "Regel" : rule.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func addPort(_ p: String) {
        var list = ServiceDraft.list(rule.ports)
        if !list.contains(p) { list.append(p) }
        rule.ports = list.joined(separator: ", ")
    }
}

/// Auswahl Gruppen / Peer / Netzwerk-Ressource.
struct EndpointSection: View {
    @Environment(AppStore.self) private var store
    let title: String
    @Binding var endpoint: EndpointDraft
    var allowResource = true
    @State private var peerSearch = ""

    var body: some View {
        Section {
            Picker("Art", selection: $endpoint.kind) {
                ForEach(EndpointDraft.Kind.allCases.filter { allowResource || $0 != .resource }) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            switch endpoint.kind {
            case .groups:
                GroupPicker(selection: $endpoint.groups, excludeAll: false)
            case .peer:
                TextField("Peer suchen", text: $peerSearch).textInputAutocapitalization(.never)
                ForEach(store.peers.filter { peerSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(peerSearch) || $0.ip.contains(peerSearch) }) { p in
                    Button { endpoint.peerID = p.id } label: {
                        HStack {
                            StatusDot(online: p.connected)
                            VStack(alignment: .leading) {
                                Text(p.name).foregroundStyle(.primary)
                                Text(p.ip + ((p.ipv6 ?? "").isEmpty ? "" : " · \(p.ipv6!)"))
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if endpoint.peerID == p.id { Image(systemName: "checkmark").foregroundStyle(Color.nbOrange) }
                        }
                    }
                }
            case .resource:
                if store.resources.isEmpty {
                    Text("Keine Netzwerk-Ressourcen. Unter Netzwerk → Netzwerke & Ressourcen anlegen.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(store.resources) { r in
                    Button {
                        endpoint.resourceID = r.id
                        endpoint.resourceType = r.type
                    } label: {
                        HStack {
                            Image(systemName: r.type == "subnet" ? "square.grid.3x3" : (r.type == "domain" ? "globe" : "server.rack"))
                                .foregroundStyle(Color.nbTeal)
                            VStack(alignment: .leading) {
                                Text(r.name).foregroundStyle(.primary)
                                Text("\(r.address)\(r.networkName.map { " · \($0)" } ?? "")")
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if endpoint.resourceID == r.id { Image(systemName: "checkmark").foregroundStyle(Color.nbOrange) }
                        }
                    }
                }
            }
        } header: { Text(title) }
    }
}

// MARK: - Posture-Checks

struct PostureChecksView: View {
    @Environment(AppStore.self) private var store
    @State private var editing: PostureCheckItem?
    @State private var addNew = false

    var body: some View {
        List {
            Section {
                if store.postureChecks.isEmpty { Text("Keine Posture-Checks").foregroundStyle(.secondary) }
                ForEach(store.postureChecks) { c in
                    Button { editing = c } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text(c.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task {
                                if await store.perform({ try await $0.deletePostureCheck(c.id) }) {
                                    store.postureChecks.removeAll { $0.id == c.id }
                                }
                            }
                        } label: { Label("Löschen", systemImage: "trash") }
                    }
                }
                Button { addNew = true } label: { Label("Posture-Check hinzufügen", systemImage: "plus") }
            } footer: {
                Text("Posture-Checks prüfen Quell-Peers vor dem Zugriff: NetBird-Version, Betriebssystem, Standort, Netzbereich, laufende Prozesse.")
            }
            .listRowBackground(Rectangle().fill(.ultraThinMaterial))
        }
        .glassScreen()
        .navigationTitle("Posture-Checks")
        .refreshable { await store.loadPostureChecks() }
        .task { await store.loadPostureChecks() }
        .sheet(item: $editing) { c in NavigationStack { PostureCheckEditor(item: c) } }
        .sheet(isPresented: $addNew) { NavigationStack { PostureCheckEditor(item: nil) } }
    }
}

struct PostureCheckEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let item: PostureCheckItem?

    struct ProcessDraft: Identifiable, Hashable {
        var id = UUID()
        var linux = ""
        var mac = ""
        var windows = ""
    }
    struct LocationDraft: Identifiable, Hashable {
        var id = UUID()
        var country = ""
        var city = ""
    }

    @State private var name = ""
    @State private var description = ""
    @State private var nbOn = false
    @State private var nbMin = ""
    @State private var osOn = false
    @State private var osAndroid = ""
    @State private var osIOS = ""
    @State private var osDarwin = ""
    @State private var osLinux = ""
    @State private var osWindows = ""
    @State private var geoOn = false
    @State private var geoAction = "allow"
    @State private var locations: [LocationDraft] = []
    @State private var netOn = false
    @State private var netAction = "allow"
    @State private var ranges = ""
    @State private var procOn = false
    @State private var processes: [ProcessDraft] = []
    @State private var errorText: String?
    @State private var saving = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                TextField("Beschreibung", text: $description)
            }
            Section {
                Toggle("Mindestversion NetBird-Client", isOn: $nbOn.animation())
                if nbOn {
                    TextField("z. B. \(SemVer(store.latestRelease?.tagName)?.description ?? "0.60.0")", text: $nbMin)
                        .keyboardType(.decimalPad).font(.body.monospaced())
                }
            }
            Section {
                Toggle("Betriebssystem-Version", isOn: $osOn.animation())
                if osOn {
                    versionField("iOS ab", $osIOS, "17.0")
                    versionField("Android ab", $osAndroid, "13")
                    versionField("macOS ab", $osDarwin, "14.0")
                    versionField("Linux-Kernel ab", $osLinux, "5.10")
                    versionField("Windows-Kernel ab", $osWindows, "10.0.19045")
                }
            } footer: { if osOn { Text("Leere Felder = dieses Betriebssystem nicht zulassen.") } }
            Section {
                Toggle("Standort", isOn: $geoOn.animation())
                if geoOn {
                    Picker("Aktion", selection: $geoAction) {
                        Text("Nur erlauben").tag("allow")
                        Text("Verbieten").tag("deny")
                    }
                    .pickerStyle(.segmented)
                    ForEach($locations) { $l in
                        HStack {
                            TextField("DE", text: $l.country).frame(width: 50)
                                .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            TextField("Stadt (optional)", text: $l.city)
                        }
                    }
                    .onDelete { locations.remove(atOffsets: $0) }
                    Button { locations.append(LocationDraft()) } label: { Label("Land hinzufügen", systemImage: "plus") }
                }
            }
            Section {
                Toggle("Netzbereich des Peers", isOn: $netOn.animation())
                if netOn {
                    Picker("Aktion", selection: $netAction) {
                        Text("Nur erlauben").tag("allow")
                        Text("Verbieten").tag("deny")
                    }
                    .pickerStyle(.segmented)
                    TextField("192.168.0.0/16, 2001:db8::/32", text: $ranges, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
                }
            } footer: { if netOn { Text("Greift bei lokalen Interface-IPs oder der öffentlichen IP des Peers.") } }
            Section {
                Toggle("Laufende Prozesse", isOn: $procOn.animation())
                if procOn {
                    ForEach($processes) { $p in
                        VStack {
                            TextField("Linux-Pfad", text: $p.linux)
                            TextField("macOS-Pfad", text: $p.mac)
                            TextField("Windows-Pfad", text: $p.windows)
                        }
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.caption.monospaced())
                    }
                    .onDelete { processes.remove(atOffsets: $0) }
                    Button { processes.append(ProcessDraft()) } label: { Label("Prozess hinzufügen", systemImage: "plus") }
                }
            }
        }
        .glassScreen()
        .navigationTitle(item == nil ? "Neuer Posture-Check" : name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() } else {
                    Button("Sichern") { Task { await save() } }
                        .disabled(name.isEmpty || !(nbOn || osOn || geoOn || netOn || procOn))
                }
            }
        }
        .onAppear(perform: load)
        .alert("Fehler", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
    }

    private func versionField(_ label: String, _ value: Binding<String>, _ placeholder: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField(placeholder, text: value).multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad).font(.body.monospaced()).frame(width: 130)
        }
    }

    private func load() {
        guard let c = item else { return }
        name = c.name
        description = c.description
        let k = c.checks
        if let v = k["nb_version_check"]?["min_version"]?.stringValue { nbOn = true; nbMin = v }
        if let os = k["os_version_check"], os.objectValue != nil {
            osOn = true
            osAndroid = os["android"]?["min_version"]?.stringValue ?? ""
            osIOS = os["ios"]?["min_version"]?.stringValue ?? ""
            osDarwin = os["darwin"]?["min_version"]?.stringValue ?? ""
            osLinux = os["linux"]?["min_kernel_version"]?.stringValue ?? ""
            osWindows = os["windows"]?["min_kernel_version"]?.stringValue ?? ""
        }
        if let g = k["geo_location_check"], g.objectValue != nil {
            geoOn = true
            geoAction = g["action"]?.stringValue ?? "allow"
            locations = (g["locations"]?.arrayValue ?? []).map {
                LocationDraft(country: $0["country_code"]?.stringValue ?? "", city: $0["city_name"]?.stringValue ?? "")
            }
        }
        if let n = k["peer_network_range_check"], n.objectValue != nil {
            netOn = true
            netAction = n["action"]?.stringValue ?? "allow"
            ranges = (n["ranges"]?.stringArray ?? []).joined(separator: ", ")
        }
        if let p = k["process_check"], p.objectValue != nil {
            procOn = true
            processes = (p["processes"]?.arrayValue ?? []).map {
                ProcessDraft(linux: $0["linux_path"]?.stringValue ?? "", mac: $0["mac_path"]?.stringValue ?? "",
                             windows: $0["windows_path"]?.stringValue ?? "")
            }
        }
    }

    private func save() async {
        // Unbekannte Prüfungen (z. B. Zertifikat) bleiben erhalten
        var checks = item?.checks.objectValue ?? [:]
        checks["nb_version_check"] = nbOn ? .object(["min_version": .string(nbMin)]) : nil
        if osOn {
            var os: [String: JSONValue] = [:]
            if !osAndroid.isEmpty { os["android"] = .object(["min_version": .string(osAndroid)]) }
            if !osIOS.isEmpty { os["ios"] = .object(["min_version": .string(osIOS)]) }
            if !osDarwin.isEmpty { os["darwin"] = .object(["min_version": .string(osDarwin)]) }
            if !osLinux.isEmpty { os["linux"] = .object(["min_kernel_version": .string(osLinux)]) }
            if !osWindows.isEmpty { os["windows"] = .object(["min_kernel_version": .string(osWindows)]) }
            checks["os_version_check"] = .object(os)
        } else { checks["os_version_check"] = nil }
        if geoOn {
            let locs: [JSONValue] = locations.filter { !$0.country.isEmpty }.map { l in
                var o: [String: JSONValue] = ["country_code": .string(l.country.uppercased())]
                if !l.city.isEmpty { o["city_name"] = .string(l.city) }
                return .object(o)
            }
            checks["geo_location_check"] = .object(["action": .string(geoAction), "locations": .array(locs)])
        } else { checks["geo_location_check"] = nil }
        checks["peer_network_range_check"] = netOn
            ? .object(["action": .string(netAction), "ranges": .strings(ServiceDraft.list(ranges))]) : nil
        if procOn {
            let procs: [JSONValue] = processes.map { p in
                var o: [String: JSONValue] = [:]
                if !p.linux.isEmpty { o["linux_path"] = .string(p.linux) }
                if !p.mac.isEmpty { o["mac_path"] = .string(p.mac) }
                if !p.windows.isEmpty { o["windows_path"] = .string(p.windows) }
                return .object(o)
            }
            checks["process_check"] = .object(["processes": .array(procs)])
        } else { checks["process_check"] = nil }

        let body: JSONValue = .object([
            "name": .string(name), "description": .string(description), "checks": .object(checks),
        ])
        saving = true
        defer { saving = false }
        do {
            let api = try store.api()
            if let c = item { try await api.updatePostureCheck(c.id, body) } else { try await api.createPostureCheck(body) }
            await store.loadPostureChecks()
            dismiss()
        } catch { errorText = error.localizedDescription }
    }
}
