import Darwin
import Network
import SwiftUI

/// A current Bonjour result. Never use the service's instance name (often a UUID) as an address.
struct BlackmagicPhone: Hashable {
    let host: String
    let title: String

    init?(address: Data, port: Int, name: String?, model: String?) {
        guard port == 2222, address.count >= MemoryLayout<sockaddr_in>.size else { return nil }
        let socket = address.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
        guard socket.sin_family == AF_INET else { return nil }
        let ip = withUnsafeBytes(of: socket.sin_addr.s_addr) { Array($0) }
        guard ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) ||
              (ip[0] == 192 && ip[1] == 168) else { return nil }
        host = ip.map(String.init).joined(separator: ".")
        let labels = [name, model].compactMap { value in
            value?.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && UUID(uuidString: $0) == nil }
        title = String((labels.first ?? "Blackmagic Camera").prefix(64))
    }

    /// Android can advertise several instances of the same camera after a restart.
    static func unique(_ results: [Self]) -> [Self] {
        var hosts = Set<String>()
        return results.sorted { ($0.title, $0.host) < ($1.title, $1.host) }
            .filter { hosts.insert($0.host).inserted }
    }
}

@MainActor final class BlackmagicConnectionDraft: ObservableObject {
    enum Method { case saved, nearby, manual }
    @Published var method = Method.nearby {
        didSet { if oldValue != method { reset() } }
    }
    @Published private(set) var replacing: SavedBlackmagicPhone?
    @Published var forgetting: SavedBlackmagicPhone?
    @Published var name = ""
    private var suggestedName: String?
    @Published var address = "" {
        didSet { if oldValue != address { password = "" } }
    }
    @Published var selection: BlackmagicPhone? {
        didSet { if oldValue != selection { password = "" } }
    }
    @Published var password = ""

    init(saved: [SavedBlackmagicPhone] = [], editing: SavedBlackmagicPhone? = nil, recordingUnknown: Bool = false,
         retry: BlackmagicPhones.RetryForm? = nil) {
        if let retry, retry.replacing == editing {
            method = .manual
            replacing = editing
            address = retry.host
            name = retry.name
            if retry.automaticTitle { suggestedName = retry.name }
        } else if let editing { edit(editing) }
        else if !recordingUnknown && !saved.isEmpty { method = .saved }
    }

    func edit(_ phone: SavedBlackmagicPhone) {
        reset()
        method = .manual
        replacing = phone
        address = phone.host ?? ""
        name = phone.title
    }

    func reset() {
        replacing = nil
        forgetting = nil
        name = ""
        suggestedName = nil
        selection = nil
        address = ""
        password = ""
    }

    var title: String {
        SavedBlackmagicPhone.displayName(method == .manual ? name : (selection?.title ?? ""))
    }

    var automaticTitle: Bool {
        method != .manual || name == suggestedName || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var passwordProblem: String? {
        if password.utf8.count > 256 { return "The remote password is too long." }
        if password.rangeOfCharacter(from: .controlCharacters) != nil {
            return "Remove line breaks and control characters from the password."
        }
        return nil
    }

    func host(in phones: [BlackmagicPhone]) -> String? {
        if method == .manual {
            guard address.utf8.count <= 15, BlackmagicCamera.localHost(address) else { return nil }
            return address
        }
        guard method == .nearby, let selection, phones.contains(selection) else { return nil }
        return selection.host
    }

    func destination(in phones: [BlackmagicPhone]) -> String? {
        guard !password.isEmpty, passwordProblem == nil else { return nil }
        return host(in: phones)
    }
}

@MainActor private final class BlackmagicDiscovery: NSObject, ObservableObject, @preconcurrency NetServiceDelegate {
    enum Phase { case searching, listening, blocked }
    @Published private(set) var phones: [BlackmagicPhone] = []
    @Published private(set) var phase = Phase.searching
    private var browser: NWBrowser?
    private var searches: [NWEndpoint: NetService] = [:]
    private var results: [NWEndpoint: NWBrowser.Result] = [:]
    private var timer: Task<Void, Never>?

    func start() {
        stop()
        phase = .searching
        let scan = NWBrowser(for: .bonjourWithTXTRecord(type: "_bmd-cam-control._tcp", domain: "local."), using: .tcp)
        browser = scan
        // All callbacks run on the main queue. Discard deliveries from a previous scan.
        scan.stateUpdateHandler = { [weak self, weak scan] state in
            MainActor.assumeIsolated {
                guard let self, let scan, self.browser === scan else { return }
                switch state {
                case .waiting, .failed:
                    self.stop()
                    self.phase = .blocked
                default: break
                }
            }
        }
        scan.browseResultsChangedHandler = { [weak self, weak scan] services, _ in
            MainActor.assumeIsolated {
                guard let self, let scan, self.browser === scan else { return }
                self.update(services)
            }
        }
        scan.start(queue: .main)
        // Keep browsing while the user sets up the phone, even after the initial empty state.
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.phase = .listening
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        browser?.cancel()
        browser = nil
        for key in Array(searches.keys) { remove(key) }
        results.removeAll()
        phones = []
    }

    private func remove(_ key: NWEndpoint) {
        let service = searches.removeValue(forKey: key)
        service?.delegate = nil
        service?.stop()
    }

    private func update(_ services: Set<NWBrowser.Result>) {
        results = Dictionary(services.map { ($0.endpoint, $0) }, uniquingKeysWith: { _, new in new })
        for key in Set(searches.keys).subtracting(results.keys) { remove(key) }
        for key in results.keys where searches[key] == nil {
            guard case let .service(name, type, domain, _) = key else { continue }
            let service = NetService(domain: domain, type: type, name: name)
            searches[key] = service
            service.delegate = self
            service.resolve(withTimeout: 5)
        }
        publish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard searches.values.contains(where: { $0 === sender }) else { return }
        publish()
    }

    private func publish() {
        var candidates: [BlackmagicPhone] = []
        for (key, service) in searches {
            let txt: [String: String]
            if case let .bonjour(record) = results[key]?.metadata { txt = record.dictionary }
            else { txt = [:] }
            for address in service.addresses ?? [] {
                if let phone = BlackmagicPhone(address: address, port: service.port,
                                               name: txt["name"], model: txt["model_name"]) {
                    candidates.append(phone)
                }
            }
        }
        phones = BlackmagicPhone.unique(candidates)
    }
}

@MainActor struct BlackmagicConnectionView: View {
    @ObservedObject var camera: Camera
    @Environment(\.dismiss) private var dismiss
    @StateObject private var discovery = BlackmagicDiscovery()
    @StateObject private var draft: BlackmagicConnectionDraft

    init(camera: Camera) {
        self.camera = camera
        _draft = StateObject(wrappedValue: BlackmagicConnectionDraft(
            saved: camera.savedPhones, editing: camera.phoneToEdit, recordingUnknown: camera.recordingUnknown,
            retry: camera.phoneRetryForm))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(draft.replacing == nil ? "Connect Blackmagic Camera" : "Update phone details")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if draft.replacing != nil && !camera.recordingUnknown {
                    Button("Back to saved phones") { draft.method = .saved }
                }
            }
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                if draft.method != .saved {
                    Group {
                        Button("Connect Once") { connect(remember: false) }
                        Button("Save & Connect") { connect(remember: true) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(camera.phoneStorageProblem != nil)
                    }
                    .disabled(draft.destination(in: discovery.phones) == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .frame(maxHeight: 570)
        .onChange(of: draft.method, initial: true) { _, method in
            if method == .nearby { discovery.start() } else { discovery.stop() }
        }
        .onDisappear { reset() }
        .confirmationDialog("Forget this phone?", isPresented: Binding(
            get: { draft.forgetting != nil }, set: { if !$0 { draft.forgetting = nil } }
        ), titleVisibility: .visible, presenting: draft.forgetting) { phone in
            Button("Forget phone", role: .destructive) {
                guard !camera.recordingUnknown, camera.savedPhones.contains(phone) else { return }
                camera.forgetPhone(phone)
            }
            Button("Cancel", role: .cancel) {}
        } message: { phone in
            Text("Remove “\(phone.label)” and its password from app settings?")
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if camera.recordingUnknown {
                Label("Check recording on the phone. Reconnect only to that same phone to verify its status.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let problem = camera.phoneStorageProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let notice = camera.phoneNotice { Text(notice) }
            if draft.replacing == nil {
                HStack {
                    Picker("Connection method", selection: $draft.method) {
                        if !camera.recordingUnknown && (!camera.savedPhones.isEmpty || draft.method == .saved) {
                            Text("Saved phones").tag(BlackmagicConnectionDraft.Method.saved)
                        }
                        Text("Nearby phones").tag(BlackmagicConnectionDraft.Method.nearby)
                        Text("Enter IP address").tag(BlackmagicConnectionDraft.Method.manual)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    if draft.method == .nearby {
                        Button {
                            draft.reset()
                            discovery.start()
                        } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    }
                }
            }
            if draft.method == .saved && !camera.recordingUnknown {
                savedPhones
            } else {
                connectionForm
            }
        }
    }

    private var savedPhones: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keep Blackmagic Camera open on the same trusted Wi-Fi network. Reconnect uses the saved password.")
            List(camera.savedPhones) { phone in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: phone.title).lineLimit(1)
                        Text(verbatim: phone.addressLabel).monospacedDigit().foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                    Spacer()
                    if phone.host != nil {
                        Button("Reconnect") {
                            guard !camera.recordingUnknown, camera.savedPhones.contains(phone) else { return }
                            camera.reconnectPhone(phone)
                            if let editing = camera.phoneToEdit { draft.edit(editing) }
                        }.accessibilityLabel("Reconnect to \(phone.label)")
                    }
                    Button("Update details…") {
                        guard !camera.recordingUnknown, camera.savedPhones.contains(phone) else { return }
                        draft.edit(phone)
                    }.accessibilityLabel("Update details for \(phone.label)")
                    Button("Forget…", role: .destructive) { draft.forgetting = phone }
                        .accessibilityLabel("Forget \(phone.label)")
                }.buttonStyle(.bordered).controlSize(.small).padding(.vertical, 4)
            }
            .listStyle(.inset).frame(height: 200)
            .disabled(camera.phoneStorageProblem != nil)
            .accessibilityLabel("Saved Blackmagic cameras")
            .overlay { if camera.savedPhones.isEmpty { Text("No saved phones").foregroundStyle(.secondary) } }
        }
    }

    private var connectionForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            if draft.replacing == nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. Connect the phone and Mac to the same trusted Wi-Fi network.")
                    Text("2. In Blackmagic Camera, open **Settings → Remote Camera Control**.")
                    Text("3. Choose **Remote Camera** and **Control and Monitor**. Set a remote password and keep the app open.")
                }
            } else {
                Text("Check the address and enter this phone’s current Remote Camera password.")
            }
            if draft.method == .manual { manualAddress } else { phoneList.frame(height: 112) }
            HStack {
                Text("Remote password")
                SecureField("From Blackmagic Camera", text: $draft.password)
                    .accessibilityLabel("Remote password")
                    .textFieldStyle(.roundedBorder)
                    .disabled(draft.host(in: discovery.phones) == nil)
            }
            if let problem = draft.passwordProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Text("**Save & Connect** saves this phone and its password in plain text in app settings on this Mac. **Connect Once** leaves saved details unchanged.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func connect(remember: Bool) {
        guard !remember || camera.phoneStorageProblem == nil,
              !camera.recordingUnknown || draft.replacing == camera.phoneToEdit,
              let host = draft.destination(in: discovery.phones) else { return }
        let password = draft.password, title = draft.title, automatic = draft.automaticTitle, replacing = draft.replacing
        close()
        camera.connectPhone(host: host, password: password, title: title, automaticTitle: automatic,
                            remember: remember, replacing: replacing)
    }

    private var manualAddress: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Phone name") {
                TextField("Optional", text: $draft.name).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Phone name").help("Choose a name up to 64 characters.")
            }
            LabeledContent("IPv4 address") {
                TextField("From the phone’s Wi-Fi settings", text: $draft.address)
                    .textFieldStyle(.roundedBorder).monospacedDigit().autocorrectionDisabled()
                    .accessibilityLabel("Phone’s Wi-Fi IPv4 address")
            }
            if !draft.address.isEmpty && draft.host(in: []) == nil {
                Label("Enter a local IPv4 address without a port.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Text("Remote Camera uses port 2222 automatically.").foregroundStyle(.secondary)
            }
        }
    }

    private var phoneList: some View {
        List(discovery.phones, id: \.self, selection: $draft.selection) { phone in
            HStack {
                Text(verbatim: phone.title).lineLimit(1)
                Spacer()
                Text(verbatim: phone.host).monospacedDigit().foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .listStyle(.inset)
        .accessibilityLabel("Nearby Blackmagic cameras")
        .overlay { if discovery.phones.isEmpty { emptyState } }
        .onChange(of: discovery.phones) { _, phones in
            if let selected = draft.selection, !phones.contains(selected) { draft.selection = nil }
        }
    }

    @ViewBuilder private var emptyState: some View {
        switch discovery.phase {
        case .searching:
            ProgressView("Looking for phones…").controlSize(.small)
        case .listening:
            Text("No phone found yet. Keep Remote Camera open or choose Enter IP address.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
        case .blocked:
            Text("Check Wi-Fi and allow Local Network access for FX3 Director in System Settings, then rescan.")
                .multilineTextAlignment(.center).padding()
        }
    }

    private func reset() {
        draft.reset()
        discovery.stop()
    }

    private func close() {
        reset()
        dismiss()
    }
}
