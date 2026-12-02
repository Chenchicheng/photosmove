import Foundation
import Combine

struct BackupComputer: Identifiable, Equatable {
    var id: String
    var name: String
    var address: String
}

final class BackupDiscovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published private(set) var computers: [BackupComputer] = []
    @Published private(set) var searchError = ""
    private let browser = NetServiceBrowser()
    private var services: [String: NetService] = [:]
    private var searching = false

    override init() { super.init(); browser.delegate = self }

    func start() {
        stop()
        searching = true
        searchError = ""
        browser.searchForServices(ofType: "_photosmove-sync._tcp.", inDomain: "local.")
    }

    func stop() {
        searching = false
        browser.stop()
        services.values.forEach { $0.stop() }
        services.removeAll()
        computers = []
    }

    private func identifier(_ service: NetService) -> String { service.domain + service.type + service.name }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard searching else { return }
        services[identifier(service)] = service
        service.delegate = self
        service.resolve(withTimeout: 8)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let id = identifier(sender)
        guard searching, services[id] === sender, let hostname = sender.hostName,
              sender.port > 0, sender.port <= 65535 else { return }
        let host = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
        let computer = BackupComputer(id: id, name: sender.name, address: "\(host):\(sender.port)")
        computers.removeAll { $0.id == id }
        computers.append(computer)
        computers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let id = identifier(service)
        services.removeValue(forKey: id)?.stop()
        computers.removeAll { $0.id == id }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        searchError = AppLocalization.text("backup_discovery_failed", comment: "")
    }
}
