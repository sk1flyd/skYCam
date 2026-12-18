import Foundation
import Network

/// Автопоиск компьютера с DinoCam в Wi-Fi сети (Bonjour: _dinocam._tcp).
final class Discovery: ObservableObject {
    struct Server: Identifiable, Hashable {
        let id: String
        let name: String
        let host: String
        let port: Int
    }

    @Published var servers: [Server] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_dinocam._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var list: [Server] = []
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint,
                      case let .bonjour(txt) = r.metadata,
                      let ip = txt.dictionary["ip"] else { continue }
                let port = Int(txt.dictionary["port"] ?? "") ?? 8080
                let pretty = name.replacingOccurrences(of: "DinoCam ", with: "")
                list.append(Server(id: name, name: pretty, host: ip, port: port))
            }
            DispatchQueue.main.async { self?.servers = list.sorted { $0.name < $1.name } }
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                DispatchQueue.main.async {
                    self?.browser?.cancel()
                    self?.browser = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.start() }
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
