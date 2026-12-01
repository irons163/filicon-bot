import Foundation
import XCTest
@testable import FiliconPlugins

private final class CatalogProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var sentValue = 0, foreignValue = 0, stoppedValue = 0, startedValue = 0
    private var startsByQuery: [String: Int] = [:], stopsByQuery: [String: Int] = [:]
    func reset() { lock.lock(); sentValue = 0; foreignValue = 0; stoppedValue = 0; startedValue = 0; startsByQuery = [:]; stopsByQuery = [:]; lock.unlock() }
    func sent() { lock.lock(); sentValue += 1; lock.unlock() }
    func foreign() { lock.lock(); foreignValue += 1; lock.unlock() }
    func stopped(query: String) { lock.lock(); stoppedValue += 1; stopsByQuery[query, default: 0] += 1; lock.unlock() }
    func started(query: String) { lock.lock(); startedValue += 1; startsByQuery[query, default: 0] += 1; lock.unlock() }
    func counts() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (sentValue, foreignValue) }
    func stops() -> Int { lock.lock(); defer { lock.unlock() }; return stoppedValue }
    func starts() -> Int { lock.lock(); defer { lock.unlock() }; return startedValue }
    func starts(query: String) -> Int { lock.lock(); defer { lock.unlock() }; return startsByQuery[query, default: 0] }
    func stops(query: String) -> Int { lock.lock(); defer { lock.unlock() }; return stopsByQuery[query, default: 0] }
}

private final class CatalogProtocol: URLProtocol, @unchecked Sendable {
    static let probe = CatalogProbe()
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.probe.started(query: url.query ?? "")
        if url.host == "foreign.test" { Self.probe.foreign() }
        if url.path == "/cross" || url.path == "/same" || url.path == "/loop" {
            let target = url.path == "/cross" ? "https://foreign.test/catalog" : (url.path == "/same" ? "https://catalog.test/auth" : "https://catalog.test/loop")
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
            return
        }
        let oversized = url.path == "/declared" || url.path == "/stream"
        let headers = url.path == "/declared" ? ["Content-Length": "50000000"] : [:]
        let status = url.path == "/auth" && request.value(forHTTPHeaderField: "Authorization") != "Bearer fixture-token" ? 403 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/stall" { return }
        if !oversized {
            let json = url.path == "/duplicates"
                ? #"{"entries":[{"manifest":{"id":"demo","name":"Demo","version":"1"}},{"manifest":{"id":"demo","name":"Other","version":"2"}}]}"#
                : #"{"entries":[]}"#
            client?.urlProtocol(self, didLoad: Data(json.utf8)); client?.urlProtocolDidFinishLoading(self); return
        }
        DispatchQueue.global().async { [self] in
            let chunk = Data(repeating: 0x20, count: 128 * 1024)
            for _ in 0..<110 {
                lock.lock(); let shouldStop = stopped; lock.unlock()
                if shouldStop { return }
                Self.probe.sent(); client?.urlProtocol(self, didLoad: chunk)
                Thread.sleep(forTimeInterval: 0.003)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock(); Self.probe.stopped(query: request.url?.query ?? "") }
}

private final class PermissiveCatalogSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request)
    }
}

final class PluginCatalogSafetyTests: XCTestCase {
    private func client(_ path: String, timeout: TimeInterval = 60, token: @escaping @Sendable () async throws -> String? = { nil }) -> URLPluginCatalogClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogProtocol.self]
        return URLPluginCatalogClient(url: URL(string: "https://catalog.test\(path)")!,
                                      session: URLSession(configuration: configuration), maximumBytes: 10 * 1_024 * 1_024,
                                      resourceTimeout: timeout, bearerToken: token)
    }

    func testCatalogStopsOversizedResponsesBeforeDownloadingThemFully() async throws {
        for path in ["/declared", "/stream"] {
            CatalogProtocol.probe.reset()
            do { _ = try await client(path).fetchCatalog(); XCTFail("Oversized catalog must fail") }
            catch {}
            try await Task.sleep(for: .milliseconds(50))
            let counts = CatalogProtocol.probe.counts()
            XCTAssertLessThan(counts.0, path == "/declared" ? 10 : 105, "The request should stop before consuming the whole response")
        }
    }

    func testInjectedSessionDoesNotFollowCrossOriginRedirect() async throws {
        CatalogProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogProtocol.self]
        let session = URLSession(configuration: configuration, delegate: PermissiveCatalogSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let catalog = URLPluginCatalogClient(url: URL(string: "https://catalog.test/cross")!, session: session, bearerToken: { "fixture-token" })
        do { _ = try await catalog.fetchCatalog(); XCTFail("Cross-origin redirect must fail") }
        catch {}
        let counts = CatalogProtocol.probe.counts()
        XCTAssertEqual(counts.1, 0)
    }

    func testSameOriginRedirectPreservesAuthorization() async throws {
        let snapshot = try await client("/same", token: { "fixture-token" }).fetchCatalog()
        XCTAssertTrue(snapshot.entries.isEmpty)
    }

    func testRedirectLoopStopsAfterBoundedAttempts() async throws {
        CatalogProtocol.probe.reset()
        do { _ = try await client("/loop").fetchCatalog(); XCTFail("Redirect loop must fail") }
        catch {}
        XCTAssertLessThanOrEqual(CatalogProtocol.probe.starts(), 6)
    }

    func testCatalogSizeLimitAcceptsExactBoundary() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogProtocol.self]
        let url = URL(string: "https://catalog.test/catalog")!, size = Data(#"{"entries":[]}"#.utf8).count
        let allowed = URLPluginCatalogClient(url: url, session: URLSession(configuration: configuration), maximumBytes: size, resourceTimeout: 5)
        let result = try await allowed.fetchCatalog()
        XCTAssertTrue(result.entries.isEmpty)
        let denied = URLPluginCatalogClient(url: url, session: URLSession(configuration: configuration), maximumBytes: size - 1, resourceTimeout: 5)
        do { _ = try await denied.fetchCatalog(); XCTFail("One byte over the limit must fail") }
        catch let error as PluginError { XCTAssertEqual(error, .malformedCatalog) }
    }

    func testTimeoutAndCancellationStopStalledTransfers() async throws {
        CatalogProtocol.probe.reset()
        do { _ = try await client("/stall?case=timeout", timeout: 0.1).fetchCatalog(); XCTFail("Stalled request must time out") }
        catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let firstStarted = CatalogProtocol.probe.starts(query: "case=timeout")
        if firstStarted > 0 {
            for _ in 0..<500 where CatalogProtocol.probe.stops(query: "case=timeout") == 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertGreaterThanOrEqual(CatalogProtocol.probe.stops(query: "case=timeout"), 1)
        }
        let stalledClient = client("/stall?case=cancel")
        let fetch = Task { try await stalledClient.fetchCatalog() }
        defer { fetch.cancel() }
        for _ in 0..<500 where CatalogProtocol.probe.starts(query: "case=cancel") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        guard CatalogProtocol.probe.starts(query: "case=cancel") > 0 else { return XCTFail("Cancelled request did not start") }
        fetch.cancel()
        do { _ = try await fetch.value; XCTFail("Cancelled request must stop") }
        catch is CancellationError {}
        for _ in 0..<500 where CatalogProtocol.probe.stops(query: "case=cancel") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(CatalogProtocol.probe.stops(query: "case=cancel"), 0)
    }

    func testDuplicateCatalogIdentifiersAreRejected() async throws {
        do { _ = try await client("/duplicates").fetchCatalog(); XCTFail("Duplicate IDs must fail") }
        catch let error as PluginError { XCTAssertEqual(error, .malformedCatalog) }
    }

    func testUnsafeCatalogURLIsRejectedBeforeRequestingCredentials() async throws {
        let probe = CatalogTokenProbe(), config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogProtocol.self]
        for address in ["http://catalog.test/a", "https://user:password@catalog.test/a", "https://catalog.test/a#fragment"] {
            let client = URLPluginCatalogClient(url: URL(string: address)!, session: URLSession(configuration: config), bearerToken: {
                await probe.record(); return "fixture-token"
            })
            do { _ = try await client.fetchCatalog(); XCTFail("Unsafe URL must fail") }
            catch let error as PluginError { XCTAssertEqual(error, .malformedCatalog) }
        }
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
    }

    func testInvalidatingInFlightCatalogCannotRestoreStaleEntries() async throws {
        let client = PausedCatalogClient(), cache = PluginCatalogCache(client: client)
        let first = Task { try await cache.snapshot() }
        for _ in 0..<500 where await client.calls < 1 { try await Task.sleep(for: .milliseconds(10)) }
        guard await client.calls == 1 else { await client.release(); first.cancel(); return XCTFail("First fetch did not start") }
        await cache.invalidate()
        let second = Task { try await cache.snapshot(forceRefresh: true) }
        for _ in 0..<100 where await client.calls < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let callsBeforeRelease = await client.calls
        await client.release()
        let old = try? await first.value
        let newest = try await second.value
        XCTAssertEqual(callsBeforeRelease, 2)
        XCTAssertNil(old, "Invalidated in-flight work must not be published")
        XCTAssertEqual(newest.entries.first?.manifest.version, "new")
        let cached = try await cache.snapshot()
        XCTAssertEqual(cached.entries.first?.manifest.version, "new")
    }

    func testExplicitRefreshDoesNotHideCatalogErrorsBehindOldEntries() async throws {
        let cache = PluginCatalogCache(client: FailingRefreshCatalogClient())
        let first = try await cache.snapshot()
        XCTAssertEqual(first.entries.first?.manifest.version, "old")
        do { _ = try await cache.snapshot(forceRefresh: true); XCTFail("Refresh error must be visible") }
        catch let error as PluginError { XCTAssertEqual(error, .malformedCatalog) }
    }

    func testCancellingOneCacheWaiterDoesNotCancelAnother() async throws {
        let client = PausedCatalogClient(), cache = PluginCatalogCache(client: client), probe = CatalogWaiterProbe()
        let first = Task {
            do { _ = try await cache.snapshot(); await probe.finish(cancelled: false) }
            catch is CancellationError { await probe.finish(cancelled: true) }
            catch { await probe.finish(cancelled: false) }
        }
        for _ in 0..<500 where await client.calls < 1 { try await Task.sleep(for: .milliseconds(10)) }
        guard await client.calls == 1 else { await client.release(); first.cancel(); return XCTFail("Fetch did not start") }
        let second = Task { try await cache.snapshot() }
        try await Task.sleep(for: .milliseconds(50)); first.cancel()
        for _ in 0..<100 where !(await probe.finished) { try await Task.sleep(for: .milliseconds(10)) }
        let finishedBeforeRelease = await probe.finished, cancelled = await probe.cancelled
        await client.release()
        await first.value
        let snapshot = try await second.value
        XCTAssertTrue(finishedBeforeRelease); XCTAssertTrue(cancelled)
        XCTAssertEqual(snapshot.entries.first?.manifest.version, "old")
        let calls = await client.calls
        XCTAssertEqual(calls, 1)
    }

    func testCancellingLastWaiterCancelsUnderlyingFetch() async throws {
        let client = CancellableCatalogClient(), cache = PluginCatalogCache(client: client)
        let fetch = Task { try await cache.snapshot() }
        for _ in 0..<500 where !(await client.started) { try await Task.sleep(for: .milliseconds(10)) }
        guard await client.started else { fetch.cancel(); return XCTFail("Fetch did not start") }
        fetch.cancel()
        do { _ = try await fetch.value; XCTFail("Cancelled waiter must fail") }
        catch is CancellationError {}
        for _ in 0..<100 where !(await client.cancelled) { try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = await client.cancelled
        XCTAssertTrue(cancelled)
    }

    func testOnlyTransientErrorsPermitOrdinaryStaleFallback() async throws {
        let offline = PluginCatalogCache(client: CatalogFailureSequence(transient: true), ttl: 0)
        _ = try await offline.snapshot()
        let stale = try await offline.snapshot()
        XCTAssertEqual(stale.entries.first?.manifest.version, "old")
        do { _ = try await offline.snapshot(forceRefresh: true); XCTFail("Explicit refresh must report network failure") }
        catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }

        let malformed = PluginCatalogCache(client: CatalogFailureSequence(transient: false), ttl: 0)
        _ = try await malformed.snapshot()
        do { _ = try await malformed.snapshot(); XCTFail("Malformed catalog must not be masked by cache") }
        catch let error as PluginError { XCTAssertEqual(error, .malformedCatalog) }
    }

    func testClockMovingBackwardDoesNotKeepCatalogFresh() async throws {
        let clock = CatalogClock(), client = CountingCatalogClient()
        let cache = PluginCatalogCache(client: client, now: { clock.read() })
        let first = try await cache.snapshot()
        clock.set(Date(timeIntervalSince1970: 90))
        let second = try await cache.snapshot()
        XCTAssertEqual(first.entries.first?.manifest.version, "1")
        XCTAssertEqual(second.entries.first?.manifest.version, "2")
    }
}

private actor PausedCatalogClient: PluginCatalogClient {
    private(set) var calls = 0
    private var continuation: CheckedContinuation<Void, Never>?
    func fetchCatalog() async throws -> PluginCatalogSnapshot {
        calls += 1
        let call = calls
        if call == 1 { await withCheckedContinuation { continuation = $0 } }
        let manifest = PluginManifest(id: "demo", name: "Demo", version: call == 1 ? "old" : "new")
        return .init(entries: [.init(manifest: manifest)])
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor FailingRefreshCatalogClient: PluginCatalogClient {
    private var calls = 0
    func fetchCatalog() async throws -> PluginCatalogSnapshot {
        calls += 1
        if calls > 1 { throw PluginError.malformedCatalog }
        return .init(entries: [.init(manifest: .init(id: "demo", name: "Demo", version: "old"))])
    }
}

private actor CatalogTokenProbe {
    private(set) var calls = 0
    func record() { calls += 1 }
}

private actor CatalogWaiterProbe {
    private(set) var finished = false
    private(set) var cancelled = false
    func finish(cancelled: Bool) { self.cancelled = cancelled; finished = true }
}

private actor CatalogFailureSequence: PluginCatalogClient {
    private let transient: Bool
    private var calls = 0
    init(transient: Bool) { self.transient = transient }
    func fetchCatalog() async throws -> PluginCatalogSnapshot {
        calls += 1
        if calls > 1 {
            if transient { throw URLError(.notConnectedToInternet) }
            throw PluginError.malformedCatalog
        }
        return .init(entries: [.init(manifest: .init(id: "demo", name: "Demo", version: "old"))])
    }
}

private final class CatalogClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 100)
    func read() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ value: Date) { lock.lock(); self.value = value; lock.unlock() }
}

private actor CountingCatalogClient: PluginCatalogClient {
    private var count = 0
    func fetchCatalog() async throws -> PluginCatalogSnapshot {
        count += 1
        return .init(entries: [.init(manifest: .init(id: "demo", name: "Demo", version: String(count)))])
    }
}

private actor CancellableCatalogClient: PluginCatalogClient {
    private(set) var started = false
    private(set) var cancelled = false
    func fetchCatalog() async throws -> PluginCatalogSnapshot {
        started = true
        do { try await Task.sleep(for: .seconds(30)) }
        catch { cancelled = true; throw error }
        return .init(entries: [])
    }
}
