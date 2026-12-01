import Foundation

public struct PluginCatalogSnapshot: Codable, Equatable, Sendable {
    public var fetchedAt: Date
    public var entries: [PluginCatalogEntry]
    public var includesPrivateMarketplaces: Bool

    public init(fetchedAt: Date = .now, entries: [PluginCatalogEntry], includesPrivateMarketplaces: Bool = false) {
        self.fetchedAt = fetchedAt
        self.entries = entries
        self.includesPrivateMarketplaces = includesPrivateMarketplaces
    }

    private enum CodingKeys: String, CodingKey { case fetchedAt, entries, includesPrivateMarketplaces }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(fetchedAt: try c.decodeIfPresent(Date.self, forKey: .fetchedAt) ?? .distantPast,
                  entries: try c.decode([PluginCatalogEntry].self, forKey: .entries),
                  includesPrivateMarketplaces: try c.decodeIfPresent(Bool.self, forKey: .includesPrivateMarketplaces) ?? false)
    }
}

public protocol PluginCatalogClient: Sendable {
    func fetchCatalog() async throws -> PluginCatalogSnapshot
}

public struct URLPluginCatalogClient: PluginCatalogClient {
    public let url: URL
    public let session: URLSession
    public let bearerToken: @Sendable () async throws -> String?
    private let maximumBytes: Int
    private let resourceTimeout: TimeInterval

    public static func isValidCatalogURL(_ url: URL) -> Bool { PluginCatalogURLPolicy.valid(url) }

    public init(
        url: URL,
        session: URLSession? = nil,
        bearerToken: @escaping @Sendable () async throws -> String? = { nil }
    ) {
        self.init(url: url, session: session, maximumBytes: 10 * 1_024 * 1_024, resourceTimeout: 60, bearerToken: bearerToken)
    }

    init(url: URL, session: URLSession?, maximumBytes: Int, resourceTimeout: TimeInterval,
         bearerToken: @escaping @Sendable () async throws -> String? = { nil }) {
        self.url = url; self.maximumBytes = maximumBytes; self.resourceTimeout = resourceTimeout
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            self.session = URLSession(configuration: configuration)
        }
        self.bearerToken = bearerToken
    }

    public func fetchCatalog() async throws -> PluginCatalogSnapshot {
        guard PluginCatalogURLPolicy.valid(url), maximumBytes > 0, resourceTimeout.isFinite,
              resourceTimeout > 0, resourceTimeout <= 3_600 else { throw PluginError.malformedCatalog }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var authorization: String?
        if let token = try await bearerToken(), !token.isEmpty {
            guard token.count <= 8_192, token.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7e }) else { throw PluginError.malformedCatalog }
            authorization = "Bearer \(token)"
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let transfer = PluginCatalogTransfer(origin: url, maximumBytes: maximumBytes, timeout: resourceTimeout, authorization: authorization)
        let data = try await transfer.perform(request, in: session)
        var snapshot: PluginCatalogSnapshot
        do { snapshot = try JSONDecoder().decode(PluginCatalogSnapshot.self, from: data) }
        catch { throw PluginError.malformedCatalog }
        var seen = Set<String>()
        for entry in snapshot.entries {
            try PluginSecurity.validate(entry.manifest)
            guard entry.id == entry.manifest.id, seen.insert(entry.id).inserted else { throw PluginError.malformedCatalog }
            guard entry.popularity >= 0 else { throw PluginError.malformedCatalog }
            if entry.ownership == .team {
                guard entry.teamID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { throw PluginError.malformedCatalog }
            } else if entry.teamID != nil {
                throw PluginError.malformedCatalog
            }
            if let downloadURL = entry.downloadURL {
                guard downloadURL.scheme?.lowercased() == "https", downloadURL.host != nil,
                      downloadURL.user == nil, downloadURL.password == nil, downloadURL.fragment == nil else { throw PluginError.malformedCatalog }
            }
            if let iconURL = entry.iconURL {
                guard iconURL.scheme?.lowercased() == "https", iconURL.host != nil,
                      iconURL.user == nil, iconURL.password == nil, iconURL.fragment == nil else { throw PluginError.malformedCatalog }
            }
        }
        snapshot.entries.sort { $0.manifest.displayName.localizedCaseInsensitiveCompare($1.manifest.displayName) == .orderedAscending }
        return snapshot
    }

}

public actor PluginCatalogCache {
    private struct Waiter {
        let forceRefresh: Bool
        let continuation: CheckedContinuation<PluginCatalogSnapshot, any Error>
    }
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }
    private let client: any PluginCatalogClient
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private var cached: PluginCatalogSnapshot?
    private var inFlight: Flight?

    public init(client: any PluginCatalogClient, ttl: TimeInterval = pluginCatalogTTL, now: @escaping @Sendable () -> Date = Date.init) {
        self.client = client
        self.ttl = max(0, ttl)
        self.now = now
    }

    public func snapshot(forceRefresh: Bool = false) async throws -> PluginCatalogSnapshot {
        try Task.checkCancellation()
        let current = now()
        if !forceRefresh, let cached {
            let age = current.timeIntervalSince(cached.fetchedAt)
            if age >= 0 && age < ttl { return cached }
        }
        let waiterID = UUID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if inFlight == nil {
                    let id = UUID(), client = self.client
                    let task = Task { [weak self] in
                        do { await self?.complete(id: id, result: .success(try await client.fetchCatalog())) }
                        catch { await self?.complete(id: id, result: .failure(error)) }
                    }
                    inFlight = Flight(id: id, task: task, waiters: [:])
                }
                inFlight?.waiters[waiterID] = Waiter(forceRefresh: forceRefresh, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        try Task.checkCancellation()
        return value
    }

    private func complete(id: UUID, result: Result<PluginCatalogSnapshot, any Error>) {
        guard let flight = inFlight, flight.id == id else { return }
        inFlight = nil
        switch result {
        case .success(var value):
            value.fetchedAt = now(); cached = value
            for waiter in flight.waiters.values { waiter.continuation.resume(returning: value) }
        case .failure(let error):
            for waiter in flight.waiters.values {
                if !waiter.forceRefresh, Self.isTransientNetworkError(error), let cached {
                    waiter.continuation.resume(returning: cached)
                } else { waiter.continuation.resume(throwing: error) }
            }
        }
    }

    private static func isTransientNetworkError(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return true
        default: return false
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = inFlight?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if let flight = inFlight, flight.waiters.isEmpty {
            inFlight = nil; flight.task.cancel()
        }
    }

    public func invalidate() {
        cached = nil
        if let flight = inFlight {
            inFlight = nil; flight.task.cancel()
            for waiter in flight.waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
        }
    }

    public func filter(_ filter: PluginCatalogFilter, installedIDs: Set<String>) async throws -> [PluginCatalogEntry] {
        try await snapshot().entries.filter { $0.matches(filter, installedIDs: installedIDs) }
    }
}
