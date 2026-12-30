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
    @Published var manual = false {
        didSet { if oldValue != manual { reset() } }
    }
    @Published var address = "" {
        didSet { if oldValue != address { password = "" } }
    }
    @Published var selection: BlackmagicPhone? {
        didSet { if oldValue != selection { password = "" } }
    }
    @Published var password = ""

    func reset() {
        selection = nil
        address = ""
        password = ""
    }

    var passwordProblem: String? {
        if password.utf8.count > 256 { return "The remote password is too long." }
        if password.rangeOfCharacter(from: .controlCharacters) != nil {
            return "Remove line breaks and control characters from the password."
        }
        return nil
    }

    func host(in phones: [BlackmagicPhone]) -> String? {
        if manual {
            guard address.utf8.count <= 15, BlackmagicCamera.localHost(address) else { return nil }
            return address
        }
        guard let selection, phones.contains(selection) else { return nil }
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
    let onConnect: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var discovery = BlackmagicDiscovery()
    @StateObject private var draft = BlackmagicConnectionDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect Blackmagic Camera").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Connect the phone and Mac to the same trusted Wi-Fi network.")
                Text("2. In Blackmagic Camera, open **Settings → Remote Camera Control**.")
                Text("3. Choose **Remote Camera** and **Control and Monitor**. Set a remote password and keep the app open.")
            }.fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Picker("Connection method", selection: $draft.manual) {
                    Text("Nearby phones").tag(false)
                    Text("Enter IP address").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if !draft.manual {
                    Button {
                        draft.reset()
                        discovery.start()
                    } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                }
            }
            Group {
                if draft.manual { manualAddress } else { phoneList }
            }.frame(height: 112)
            HStack {
                Text("Remote password")
                SecureField("From Blackmagic Camera", text: $draft.password)
                    .accessibilityLabel("Remote password")
                    .textFieldStyle(.roundedBorder)
                    .disabled(draft.host(in: discovery.phones) == nil)
            }
            if let problem = draft.passwordProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Text("The address and password are used only for this connection.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button("Connect") {
                    guard let host = draft.destination(in: discovery.phones) else { return }
                    let password = draft.password
                    close()
                    onConnect(host, password)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.destination(in: discovery.phones) == nil)
            }
        }
        .padding(20)
        .frame(width: 510)
        .onChange(of: draft.manual, initial: true) { _, manual in
            if manual { discovery.stop() } else { discovery.start() }
        }
        .onDisappear { reset() }
    }

    private var manualAddress: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Find the phone’s IPv4 address in its Wi-Fi settings.")
            TextField("Phone’s Wi-Fi IPv4 address", text: $draft.address)
                .textFieldStyle(.roundedBorder).monospacedDigit().autocorrectionDisabled()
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
