import CryptoKit
import Foundation
import Photos
import Security
import SwiftUI

// BEGIN BACKUP POLICY
struct BackupResource: Codable, Equatable {
    var role: String
    var sha256: String
    var size: Int64
    var filename: String
}

enum BackupPolicy {
    static func isBackedUp(_ entry: BackupEntry?, modificationDate: Date?) -> Bool {
        guard let entry, !entry.resources.isEmpty, let modificationDate else { return false }
        return entry.modificationDate == modificationDate
    }

    static func includes(matchesType: Bool, date: Date?, year: Int?, calendar: Calendar = Calendar(identifier: .gregorian)) -> Bool {
        guard matchesType else { return false }
        guard let year else { return true }
        guard let date else { return false }
        return calendar.component(.year, from: date) == year
    }

    static func contentKey(_ resources: [BackupResource]) -> String {
        resources.map { "\($0.role):\($0.size):\($0.sha256)" }.sorted().joined(separator: "|")
    }
}

struct BackupEntry: Codable {
    var pairId: String
    var resources: [BackupResource]
    var modificationDate: Date?

    func canReuse(modificationDate: Date?, remote: [BackupResource]) -> Bool {
        guard let modificationDate, modificationDate == self.modificationDate else { return false }
        return !resources.isEmpty && BackupPolicy.contentKey(resources) == BackupPolicy.contentKey(remote)
    }
}

struct BackupState: Codable {
    var host = ""
    var folderId = ""
    var entries: [String: BackupEntry] = [:]
}
// END BACKUP POLICY

struct BackupStatusSnapshot {
    var entries: [String: BackupEntry] = [:]

    func contains(_ asset: PHAsset) -> Bool {
        BackupPolicy.isBackedUp(entries[asset.localIdentifier], modificationDate: asset.modificationDate)
    }
}

private struct BackupStatusKey: EnvironmentKey {
    static let defaultValue = BackupStatusSnapshot()
}

extension EnvironmentValues {
    var backupStatus: BackupStatusSnapshot {
        get { self[BackupStatusKey.self] }
        set { self[BackupStatusKey.self] = newValue }
    }
}

struct BackedUpBadge: View {
    let asset: PHAsset
    var showsDate = false
    @Environment(\.backupStatus) private var status

    var body: some View {
        if status.contains(asset) {
            HStack(spacing: 8) {
                if showsDate, let date = asset.creationDate {
                    Text(date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).locale(AppLocalization.locale)))
                        .foregroundStyle(TidyStyle.cream)
                }
                Label(AppLocalization.text("backup_uploaded", comment: ""), systemImage: "checkmark.circle.fill")
            }
                .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(TidyStyle.gold)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.black.opacity(0.65), in: Capsule())
                .accessibilityIdentifier("media-backed-up")
                .accessibilityHint(AppLocalization.text("backup_badge_hint", comment: ""))
        }
    }
}

enum BackupError: LocalizedError {
    case code(String)
    var errorDescription: String? {
        guard case .code(let code) = self else { return nil }
        switch code {
        case "E_ADDRESS": return AppLocalization.text("backup_bad_address", comment: "")
        case "E_PIN_FORMAT", "E_PIN": return AppLocalization.text("backup_bad_pin", comment: "")
        case "E_AUTH": return AppLocalization.text("backup_auth", comment: "")
        case "E_FOLDER": return AppLocalization.text("backup_folder_changed", comment: "")
        case "E_HTTP_404": return AppLocalization.text("backup_update_desktop", comment: "")
        default: return AppLocalization.text("backup_request_failed", comment: "") + " (\(code))"
        }
    }
}

enum BackupAddress {
    static func url(_ host: String, path: String) throws -> URL {
        let input = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty,
              var parts = URLComponents(string: input.contains("://") ? input : "http://" + input),
              parts.scheme == "http", let hostname = parts.host, !hostname.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.port == nil || (1...65535).contains(parts.port!) else { throw BackupError.code("E_ADDRESS") }
        parts.port = parts.port ?? 53621
        parts.path = path
        guard let url = parts.url else { throw BackupError.code("E_ADDRESS") }
        return url
    }
}

enum BackupCredentials {
    static func save(_ token: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "photosmove.backup", kSecAttrAccount as String: "device-token"]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw BackupError.code("E_KEYCHAIN") }
        var add = query
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw BackupError.code("E_KEYCHAIN") }
    }

    static func load() throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "photosmove.backup", kSecAttrAccount as String: "device-token",
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, let token = String(data: data, encoding: .utf8) else { throw BackupError.code("E_AUTH") }
        return token
    }
}

struct BackupRemoteRecord: Decodable {
    var pairId: String
    var resources: [BackupResource]
}

final class BackupClient {
    private let session: URLSession
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        session = URLSession(configuration: configuration)
    }

    private func request(host: String, path: String, method: String = "GET", token: String? = nil, body: Data? = nil, offset: Int64? = nil, prefix: String? = nil) async throws -> Data {
        var request = URLRequest(url: try BackupAddress.url(host, path: path))
        request.httpMethod = method
        request.httpBody = body
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let offset {
            request.setValue(String(offset), forHTTPHeaderField: "X-Offset")
            request.setValue(prefix, forHTTPHeaderField: "X-Prefix-SHA256")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        } else if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw BackupError.code("E_RESPONSE") }
        guard (200..<300).contains(response.statusCode) else {
            let code = (try? JSONDecoder().decode([String: String].self, from: data))?["code"]
            throw BackupError.code(code ?? "E_HTTP_\(response.statusCode)")
        }
        return data
    }

    func pair(host: String, pin: String) async throws -> String {
        guard pin.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else { throw BackupError.code("E_PIN_FORMAT") }
        let body = try JSONSerialization.data(withJSONObject: ["protocol": 1, "pin": pin])
        let data = try await request(host: host, path: "/v1/pair", method: "POST", body: body)
        struct Response: Decodable { var token: String; var folderId: String; var `protocol`: Int }
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.protocol == 1, response.token.count == 64, !response.folderId.isEmpty else { throw BackupError.code("E_PROTOCOL") }
        try BackupCredentials.save(response.token)
        return response.folderId
    }

    func inventory(host: String, folderId: String) async throws -> [BackupRemoteRecord] {
        let token = try BackupCredentials.load()
        let body = try JSONSerialization.data(withJSONObject: ["protocol": 1])
        let data = try await request(host: host, path: "/v1/session", method: "POST", token: token, body: body)
        struct Folder: Decodable { var folderId: String }
        guard try JSONDecoder().decode(Folder.self, from: data).folderId == folderId else { throw BackupError.code("E_FOLDER") }
        struct Inventory: Decodable { var records: [BackupRemoteRecord] }
        return try JSONDecoder().decode(Inventory.self, from: await request(host: host, path: "/v1/backup/index", token: token)).records
    }

    func upload(host: String, pairId: String, albums: [String], favorite: Bool, creationDate: Int64, resources: [ExportedResource]) async throws {
        let token = try BackupCredentials.load()
        let list: [[String: Any]] = resources.map { ["role": $0.role, "sha256": $0.sha256, "size": $0.size, "filename": $0.filename] }
        let body = try JSONSerialization.data(withJSONObject: ["pairId": pairId, "albumTitles": albums,
            "favorite": favorite, "creationDate": creationDate, "resources": list])
        _ = try await request(host: host, path: "/v1/reserve", method: "POST", token: token, body: body)
        for resource in resources {
            let file = try FileHandle(forReadingFrom: resource.url)
            defer { try? file.close() }
            var offset: Int64 = 0
            var hasher = SHA256()
            while let chunk = try file.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                let prefix = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                _ = try await request(host: host, path: "/v1/blobs/\(pairId)/\(resource.role)", method: "PUT",
                    token: token, body: chunk, offset: offset, prefix: prefix)
                hasher.update(data: chunk)
                offset += Int64(chunk.count)
            }
        }
    }
}

@MainActor
final class BackupStore: ObservableObject {
    @Published var host = ""
    @Published var pin = ""
    @Published var filter: StreamFilter = .photos
    @Published var year: Int?
    @Published private(set) var busy = false
    @Published private(set) var pairing = false
    @Published private(set) var message = ""
    @Published private(set) var processed = 0
    @Published private(set) var uploaded = 0
    @Published private(set) var skipped = 0
    @Published private(set) var failures: [String] = []
    @Published private var state = BackupState()
    private let client = BackupClient()
    private var task: Task<Void, Never>?
    private let stateURL: URL

    init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stateURL = directory.appendingPathComponent("backup-state.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: stateURL.path) {
                state = try JSONDecoder().decode(BackupState.self, from: Data(contentsOf: stateURL))
            }
        } catch { message = error.localizedDescription }
        host = state.host
    }

    var paired: Bool { !state.folderId.isEmpty && host.trimmingCharacters(in: .whitespacesAndNewlines) == state.host }
    var statusSnapshot: BackupStatusSnapshot {
        BackupStatusSnapshot(entries: state.folderId.isEmpty ? [:] : state.entries)
    }

    func matching(_ assets: [PHAsset]) -> [PHAsset] {
        let selfies = filter == .selfies ? PhotoLibrary.selfieIdentifiers() : []
        let calendar = Calendar(identifier: .gregorian)
        return assets.filter { asset in
            let motion: Set<String> = filter == .motion && asset.mediaType == .image &&
                PHAssetResource.assetResources(for: asset).contains(where: {
                    $0.uniformTypeIdentifier == "com.compuserve.gif" || $0.originalFilename.lowercased().hasSuffix(".gif")
                }) ? [asset.localIdentifier] : []
            return BackupPolicy.includes(matchesType: filter.includes(asset, selfies: selfies, motion: motion), date: asset.creationDate, year: year, calendar: calendar)
        }
    }

    func pair() async {
        guard !busy, !pairing else { return }
        pairing = true
        message = ""
        defer { pairing = false }
        do {
            let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let folder = try await client.pair(host: address, pin: pin)
            if folder != state.folderId { state.entries = [:] }
            state.host = address
            state.folderId = folder
            try save()
            pin = ""
            message = AppLocalization.text("backup_paired", comment: "")
        } catch { message = error.localizedDescription }
    }

    func start() {
        guard paired, !busy, !pairing else { return }
        busy = true
        processed = 0; uploaded = 0; skipped = 0; failures = []; message = ""
        let selection = matching(PhotoLibrary.reviewAssets())
        task = Task { await run(selection) }
    }

    func cancel() { task?.cancel() }

    private func save() throws {
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    private func run(_ assets: [PHAsset]) async {
        defer { busy = false; task = nil }
        do {
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw BackupError.code("E_PHOTOS") }
            message = AppLocalization.text("backup_checking", comment: "")
            let records = try await client.inventory(host: state.host, folderId: state.folderId)
            var remote = Dictionary(records.map { ($0.pairId, $0.resources) }, uniquingKeysWith: { first, _ in first })
            var byContent = Dictionary(records.map { (BackupPolicy.contentKey($0.resources), $0.pairId) }, uniquingKeysWith: { first, _ in first })
            for asset in assets {
                try Task.checkCancellation()
                message = String(format: AppLocalization.text("backup_processing", comment: ""), processed + 1, assets.count)
                do {
                    let id = asset.localIdentifier
                    if let entry = state.entries[id], let saved = remote[entry.pairId], entry.canReuse(modificationDate: asset.modificationDate, remote: saved) {
                        skipped += 1
                    } else {
                        let exported = try await PhotoLibrary.exportCurrentResources(for: asset)
                        defer { exported.forEach { try? FileManager.default.removeItem(at: $0.url) } }
                        try Task.checkCancellation()
                        let resources = exported.map { BackupResource(role: $0.role, sha256: $0.sha256, size: $0.size, filename: $0.filename) }
                        let key = BackupPolicy.contentKey(resources)
                        let pairId: String
                        if let existing = byContent[key] {
                            pairId = existing
                            skipped += 1
                        } else {
                            pairId = UUID().uuidString.lowercased()
                            let albums = Self.albumTitles(asset)
                            try await client.upload(host: state.host, pairId: pairId, albums: albums, favorite: asset.isFavorite,
                                creationDate: Int64(asset.creationDate?.timeIntervalSince1970 ?? 0), resources: exported)
                            remote[pairId] = resources
                            byContent[key] = pairId
                            uploaded += 1
                        }
                        state.entries[id] = BackupEntry(pairId: pairId, resources: resources, modificationDate: asset.modificationDate)
                        try save()
                    }
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    let filename = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? asset.localIdentifier
                    failures.append(filename + ": " + error.localizedDescription)
                    if let error = error as? BackupError, case .code(let code) = error, code == "E_AUTH" || code == "E_FOLDER" { throw error }
                }
                processed += 1
            }
            message = AppLocalization.text(failures.isEmpty ? "backup_complete" : "backup_partial", comment: "")
        } catch {
            message = AppLocalization.text(Task.isCancelled ? "backup_stopped" : "backup_failed", comment: "")
            if !Task.isCancelled { message += ": " + error.localizedDescription }
        }
    }

    private static func albumTitles(_ asset: PHAsset) -> [String] {
        var titles: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil).enumerateObjects { album, _, _ in
            if album.assetCollectionSubtype == .albumRegular, let title = album.localizedTitle { titles.append(title) }
        }
        return titles
    }
}

struct BackupSheet: View {
    @ObservedObject var store: BackupStore
    @StateObject private var discovery = BackupDiscovery()
    let assets: [PHAsset]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectionCount = 0
    @State private var currentAssets: [PHAsset] = []
    private func refreshSelection() {
        currentAssets = PhotoLibrary.reviewAssets()
        selectionCount = store.matching(currentAssets).count
    }
    private func text(_ key: String) -> String { AppLocalization.text(key, comment: "") }
    var body: some View {
        ZStack {
            TidyStyle.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !store.failures.isEmpty {
                        DisclosureGroup(text("backup_failure_details")) {
                            ForEach(Array(store.failures.enumerated()), id: \.offset) { _, failure in
                                Text(failure).font(.body).foregroundStyle(.orange)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                            }
                        }.tint(.orange)
                    }
                    Text(text("backup_explanation")).font(.subheadline).foregroundStyle(TidyStyle.cream.opacity(0.65))
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(text("backup_nearby")).font(.headline)
                            Spacer()
                            Button(text("backup_search_again")) { discovery.start() }
                        }
                        ForEach(discovery.computers) { computer in
                            Button { store.host = computer.address } label: {
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                    Text(computer.name)
                                    Spacer()
                                    if store.host == computer.address { Image(systemName: "checkmark.circle.fill") }
                                }.padding(.vertical, 8).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityIdentifier("backup-computer-\(computer.id)")
                        }
                        if discovery.computers.isEmpty {
                            Text(text("backup_no_computers")).font(.caption).foregroundStyle(TidyStyle.cream.opacity(0.55))
                        }
                        if !discovery.searchError.isEmpty { Text(discovery.searchError).font(.caption).foregroundStyle(.orange) }
                    }.padding(20).background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                        .disabled(store.busy || store.pairing)
                    VStack(alignment: .leading, spacing: 14) {
                        Text(text("backup_computer")).font(.headline)
                        TextField(text("backup_host"), text: $store.host)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityIdentifier("backup-host")
                        SecureField(text("backup_pin"), text: $store.pin).keyboardType(.numberPad)
                            .accessibilityIdentifier("backup-pin")
                        Text(text("backup_pin_help")).font(.caption).foregroundStyle(TidyStyle.cream.opacity(0.55))
                        Button(text(store.pairing ? "backup_pairing" : "backup_pair")) { Task { await store.pair() } }
                            .buttonStyle(TidyPrimaryButton()).disabled(store.busy || store.pairing)
                            .accessibilityIdentifier("backup-pair")
                        if store.paired { Label(text("backup_paired"), systemImage: "checkmark.circle").font(.caption).foregroundStyle(TidyStyle.gold) }
                    }.padding(20).background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                        .disabled(store.busy || store.pairing)
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            Menu {
                                ForEach(StreamFilter.allCases) { item in
                                    Button { store.filter = item } label: {
                                        filterOption(item.title, selected: store.filter == item)
                                    }
                                    .accessibilityAddTraits(store.filter == item ? .isSelected : [])
                                }
                            } label: {
                                filterLabel(store.filter.title, active: true)
                            }
                            .accessibilityIdentifier("backup-type")
                            .accessibilityHint(text("backup_type"))
                            Menu {
                                Button { store.year = nil } label: {
                                    filterOption(text("filter_all_years"), selected: store.year == nil)
                                }
                                .accessibilityAddTraits(store.year == nil ? .isSelected : [])
                                ForEach(StreamYearFilter.years(in: currentAssets.map(\.creationDate)), id: \.self) { year in
                                    Button { store.year = year } label: {
                                        filterOption(String(year), selected: store.year == year)
                                    }
                                    .accessibilityAddTraits(store.year == year ? .isSelected : [])
                                }
                            } label: {
                                filterLabel(store.year.map(String.init) ?? text("filter_all_years"), active: store.year != nil)
                            }
                            .accessibilityIdentifier("backup-year")
                            .accessibilityHint(text("filter_year"))
                        }
                        .labelsHidden()
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        Text(String(format: text("backup_count"), selectionCount)).font(.caption)
                    }.tint(TidyStyle.gold)
                        .padding(20).background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                        .disabled(store.busy || store.pairing)
                    Button(text(store.busy ? "backup_stop" : "backup_start")) {
                        if store.busy { store.cancel() } else { refreshSelection(); store.start() }
                    }.buttonStyle(TidyPrimaryButton()).disabled(!store.paired || store.pairing || (!store.busy && selectionCount == 0))
                        .accessibilityIdentifier("backup-start")
                }.padding(26).foregroundStyle(TidyStyle.cream)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                TidySheetHeader(title: text("backup_title"), close: { dismiss() })
                if store.busy || !store.message.isEmpty || store.processed > 0 || !store.failures.isEmpty {
                    progressCard
                }
            }
            .padding(.horizontal, 26).padding(.top, 26).padding(.bottom, 16)
            .foregroundStyle(TidyStyle.cream)
            .background(TidyStyle.background)
        }
        .preferredColorScheme(.dark)
        .onAppear { refreshSelection(); discovery.start() }
        .onDisappear { discovery.stop() }
        .onChange(of: store.filter) { _ in selectionCount = store.matching(currentAssets).count }
        .onChange(of: store.year) { _ in selectionCount = store.matching(currentAssets).count }
        .onChange(of: assets) { _ in if !store.busy { refreshSelection() } }
        .onChange(of: scenePhase) {
            if $0 == .background { store.cancel() }
            if $0 == .active && !store.busy { refreshSelection() }
        }
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !store.message.isEmpty {
                Text(store.message).font(.body.weight(.medium))
                    .accessibilityIdentifier("backup-status")
            }
            if store.busy || store.processed > 0 || !store.failures.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    progressCount(store.uploaded, title: text("backup_uploaded"), color: TidyStyle.gold)
                    progressCount(store.skipped, title: text("backup_existing"), color: TidyStyle.cream)
                    if !store.failures.isEmpty {
                        progressCount(store.failures.count, title: text("backup_failed_count"), color: .orange)
                    }
                }
            }
            if store.busy {
                ProgressView(value: Double(store.processed), total: Double(max(selectionCount, 1)))
                    .tint(TidyStyle.gold)
                    .accessibilityLabel(text("backup_title"))
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 18))
    }

    private func progressCount(_ value: Int, title: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value, format: .number).font(.title2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(color)
            Text(title).font(.subheadline).foregroundStyle(TidyStyle.cream.opacity(0.75))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func filterOption(_ title: String, selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") }
        else { Text(title) }
    }

    private func filterLabel(_ title: String, active: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(.caption.weight(.semibold))
        }
        .foregroundStyle(active ? TidyStyle.gold : TidyStyle.cream)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(active ? TidyStyle.gold.opacity(0.12) : TidyStyle.cream.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(active ? TidyStyle.gold.opacity(0.6) : TidyStyle.cream.opacity(0.12)))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}
