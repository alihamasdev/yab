import AppKit
import Darwin
import Foundation
import os
import WebKit

/// Multi-connection segmented HTTP downloader for WebKit tabs.
///
/// Integrity guarantees:
/// - Captures `ETag` (or `Last-Modified`) from Chunk 0 and sends `If-Range`
///   on every subsequent chunk so a file modified mid-download is caught.
/// - Verifies `Content-Range` matches the exact requested byte range.
/// - Verifies every chunk writes strictly `end - start + 1` bytes to its
///   disjoint 4 KiB-aligned offset via `pwrite` before publishing.
/// - Adapts concurrency down (`6 -> 4 -> 2 -> 1`) on `429`/`503` rate limits
///   and remembers per-host limits for subsequent downloads.
@MainActor
final class ParallelDownload: PageDownload {
    nonisolated private static let log = Logger(subsystem: "yab", category: "ParallelDownload")

    /// Minimum file size to attempt parallel segmented downloading (5 MB).
    nonisolated static let minimumBytes: Int64 = 5 * 1024 * 1024
    /// Sidecar filename stored beside `DownloadFile.staging` to survive app quit/crash.
    nonisolated static let checkpointFilename = "checkpoint.json"

    struct SavedChunk: Codable, Sendable {
        let index: Int
        let start: Int64
        var end: Int64
        var written: Int64
    }

    struct Checkpoint: Codable, Sendable {
        let url: URL
        let destination: URL
        let staging: URL
        let filename: String
        let fromHost: String
        let pageURL: URL?
        let totalBytes: Int64
        let targetConnections: Int
        let ifRangeValidator: String?
        let headers: [String: String]
        let chunks: [SavedChunk]
        let activeElapsed: TimeInterval
        let replacesExisting: Bool

        init(url: URL, destination: URL, staging: URL, filename: String, fromHost: String,
             pageURL: URL?, totalBytes: Int64, targetConnections: Int, ifRangeValidator: String?,
             headers: [String: String], chunks: [SavedChunk], activeElapsed: TimeInterval,
             replacesExisting: Bool = false) {
            self.url = url
            self.destination = destination
            self.staging = staging
            self.filename = filename
            self.fromHost = fromHost
            self.pageURL = pageURL
            self.totalBytes = totalBytes
            self.targetConnections = targetConnections
            self.ifRangeValidator = ifRangeValidator
            self.headers = headers
            self.chunks = chunks
            self.activeElapsed = activeElapsed
            self.replacesExisting = replacesExisting
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = try c.decode(URL.self, forKey: .url)
            destination = try c.decode(URL.self, forKey: .destination)
            staging = try c.decode(URL.self, forKey: .staging)
            filename = try c.decode(String.self, forKey: .filename)
            fromHost = try c.decode(String.self, forKey: .fromHost)
            pageURL = try c.decodeIfPresent(URL.self, forKey: .pageURL)
            totalBytes = try c.decode(Int64.self, forKey: .totalBytes)
            targetConnections = try c.decode(Int.self, forKey: .targetConnections)
            ifRangeValidator = try c.decodeIfPresent(String.self, forKey: .ifRangeValidator)
            headers = try c.decode([String: String].self, forKey: .headers)
            chunks = try c.decode([SavedChunk].self, forKey: .chunks)
            activeElapsed = try c.decode(TimeInterval.self, forKey: .activeElapsed)
            replacesExisting = try c.decodeIfPresent(Bool.self, forKey: .replacesExisting) ?? false
        }
    }

    nonisolated static func loadCheckpoints(in root: URL) -> [Checkpoint] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var result: [Checkpoint] = []
        let decoder = JSONDecoder()
        for folder in folders {
            let cpURL = folder.appendingPathComponent(checkpointFilename)
            guard let data = try? Data(contentsOf: cpURL),
                  let cp = try? decoder.decode(Checkpoint.self, from: data),
                  FileManager.default.fileExists(atPath: cp.staging.path) else { continue }
            result.append(cp)
        }
        return result
    }

    /// IDM-style connection scaling based on file size.
    nonisolated static func connectionCount(for totalBytes: Int64) -> Int {
        switch totalBytes {
        case ..<minimumBytes: return 1
        case ..<(100 * 1024 * 1024): return 6
        case ..<(500 * 1024 * 1024): return 8
        case ..<(1024 * 1024 * 1024): return 10
        default: return 12
        }
    }

    /// Whether an incoming engine download should be upgraded to parallel.
    static func isEligible(_ download: any PageDownload, response: URLResponse) -> Bool {
        if download is ParallelDownload || download is ImageDownload || download.isExtensionDownload { return false }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return false }
        let total = response.expectedContentLength
        guard total >= minimumBytes else { return false }
        guard let url = response.url ?? download.originalRequest?.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return false }
        if let method = download.originalRequest?.httpMethod?.uppercased(), method != "GET" { return false }
        if let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased(),
           acceptRanges.contains("none") { return false }
        return true
    }

    let downloadID = UUID()
    let originalRequest: URLRequest?
    let isUserInitiated: Bool
    let isExtensionDownload = false
    let progress = Progress(totalUnitCount: -1)
    weak var page: (any PageHandle)?
    var sourceView: NSView? { page }
    let pageURL: URL?
    let pageTitle: String?
    weak var downloadEvents: (any PageDownloadEvents)?

    /// Active parallel connection count shown in Hoard (`6×`, `8×`, etc.).
    private(set) var parallelConnections: Int = 1
    /// Live per-chunk segments for the IDM-style progress bar in `Hoard`.
    private(set) var downloadSegments: [DownloadSegment] = []
    /// Whether this parallel download is currently paused in-place.
    private(set) var isPaused: Bool = false
    /// Whether this download may persist checkpoints across app quit (false for Private windows).
    let persistsCheckpoint: Bool
    /// Original WebKit download handle preserved so extension download trackers receive finish/fail events.
    let upgradedWebKitDownload: WKDownload?
    /// Called on MainActor when offline retries are exhausted or Mac sleeps.
    var onAutoPause: (@MainActor () -> Void)?
    /// Called on MainActor when Mac wakes and an auto-paused download resumes.
    var onAutoResume: (@MainActor () -> Void)?

    private let url: URL
    private let response: HTTPURLResponse?
    private let suggestedFilename: String
    private let fromHost: String
    private var destinationURL: URL?
    private var stagingURL: URL?
    private let replacesExisting: Bool
    private let totalBytes: Int64
    private let targetConnections: Int
    private var worker: Worker?
    private var pendingStart: (staging: URL, headers: [String: String])?
    private var terminal = false
    private var canceled = false
    private var wasActiveBeforeSleep = false
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private let startedAt = CFAbsoluteTimeGetCurrent()
    private var restoredCheckpoint: Checkpoint?

    init(upgrading source: any PageDownload, response: HTTPURLResponse, suggestedFilename: String,
         destination: URL? = nil, fromHost: String = "", replacesExisting: Bool = false,
         persistsCheckpoint: Bool = true) {
        let resolvedURL = response.url ?? source.originalRequest?.url ?? URL(string: "about:blank")!
        self.url = resolvedURL
        self.response = response
        self.suggestedFilename = suggestedFilename
        self.fromHost = fromHost.isEmpty ? (resolvedURL.host() ?? "") : fromHost
        self.destinationURL = destination
        self.replacesExisting = replacesExisting
        self.persistsCheckpoint = persistsCheckpoint
        self.upgradedWebKitDownload = source.webKitDownload
        self.totalBytes = response.expectedContentLength
        self.targetConnections = Self.connectionCount(for: response.expectedContentLength)
        self.originalRequest = source.originalRequest ?? URLRequest(url: resolvedURL)
        self.isUserInitiated = source.isUserInitiated
        self.page = source.page
        self.pageURL = source.pageURL
        self.pageTitle = source.pageTitle
        self.parallelConnections = self.targetConnections
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.totalUnitCount = response.expectedContentLength
        installSleepObservers()
    }

    init(restoring checkpoint: Checkpoint) {
        self.url = checkpoint.url
        self.response = nil
        self.suggestedFilename = checkpoint.filename
        self.fromHost = checkpoint.fromHost
        self.destinationURL = checkpoint.destination
        self.stagingURL = checkpoint.staging
        self.replacesExisting = checkpoint.replacesExisting
        self.persistsCheckpoint = true
        self.upgradedWebKitDownload = nil
        self.totalBytes = checkpoint.totalBytes
        self.targetConnections = max(1, checkpoint.targetConnections)
        self.originalRequest = URLRequest(url: checkpoint.url)
        self.isUserInitiated = true
        self.page = nil
        self.pageURL = checkpoint.pageURL
        self.pageTitle = nil
        self.parallelConnections = max(1, checkpoint.targetConnections)
        self.isPaused = true
        self.restoredCheckpoint = checkpoint
        let totalWritten = checkpoint.chunks.reduce(Int64(0)) { $0 + $1.written }
        let total = Double(max(1, checkpoint.totalBytes))
        self.downloadSegments = checkpoint.chunks
            .sorted { $0.start < $1.start }
            .map { DownloadSegment(start: Double($0.start) / total, end: Double($0.end + 1) / total, filled: Double($0.start + $0.written) / total) }
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.totalUnitCount = checkpoint.totalBytes
        progress.completedUnitCount = min(totalWritten, checkpoint.totalBytes)
        progress.fileURL = checkpoint.staging
        installSleepObservers()
    }

    private init(restarting old: ParallelDownload) {
        self.url = old.url
        self.response = old.response
        self.suggestedFilename = old.suggestedFilename
        self.fromHost = old.fromHost
        self.destinationURL = old.destinationURL
        self.replacesExisting = old.replacesExisting
        self.persistsCheckpoint = old.persistsCheckpoint
        self.upgradedWebKitDownload = old.upgradedWebKitDownload
        self.totalBytes = old.totalBytes
        self.targetConnections = old.targetConnections
        self.originalRequest = old.originalRequest
        self.isUserInitiated = old.isUserInitiated
        self.page = old.page
        self.pageURL = old.pageURL
        self.pageTitle = old.pageTitle
        self.parallelConnections = old.targetConnections
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.totalUnitCount = old.totalBytes
        installSleepObservers()
    }

    deinit {
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    private func installSleepObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.terminal, !self.canceled, !self.isPaused else { return }
                Self.log.notice("System sleeping; auto-pausing \(self.suggestedFilename, privacy: .public)")
                self.wasActiveBeforeSleep = true
                self.pauseDownload()
                self.onAutoPause?()
            }
        }
        wakeObserver = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.wasActiveBeforeSleep, !self.terminal, !self.canceled, self.isPaused else { return }
                self.wasActiveBeforeSleep = false
                try? await Task.sleep(for: .seconds(2))
                guard !self.terminal, !self.canceled, self.isPaused else { return }
                Self.log.notice("System woke; auto-resuming \(self.suggestedFilename, privacy: .public)")
                self.resumeDownload()
                self.onAutoResume?()
            }
        }
    }

    /// Starts downloading directly into an already-prepared staging file.
    func start(to staging: URL) {
        guard worker == nil, !terminal, !canceled else { return }
        stagingURL = staging
        progress.fileURL = staging
        Task { [weak self] in
            guard let self, !self.canceled, !self.terminal else { return }
            let headers = await self.buildHeaders()
            guard !self.canceled, !self.terminal else { return }
            if self.isPaused {
                self.pendingStart = (staging, headers)
                return
            }
            self.launchWorker(to: staging, headers: headers, checkpoint: nil)
        }
    }

    private func startFresh() {
        guard worker == nil, !terminal, !canceled else { return }
        let freshResponse: URLResponse = response ?? URLResponse(
            url: url,
            mimeType: nil,
            expectedContentLength: Int(totalBytes),
            textEncodingName: nil
        )
        Task { [weak self] in
            guard let self, !self.canceled, !self.terminal, let events = self.downloadEvents else { return }
            let file: URL? = await withCheckedContinuation { done in
                events.download(self, decideDestinationUsing: freshResponse, suggestedFilename: self.suggestedFilename) {
                    done.resume(returning: $0)
                }
            }
            guard !self.canceled, !self.terminal else { return }
            guard let file else { self.fail(URLError(.cancelled)); return }
            self.start(to: file)
        }
    }

    private func buildHeaders() async -> [String: String] {
        var headers: [String: String] = [:]
        if let referer = DownloadRequest.referrer(from: pageURL, to: url) {
            headers["Referer"] = referer
        }
        if let webKit = page?.webKit {
            let cookies = await webKit.configuration.websiteDataStore.httpCookieStore.allCookies()
            let matching = cookies.filter { Self.cookie($0, matches: url) }
            if !matching.isEmpty {
                for (k, v) in HTTPCookie.requestHeaderFields(with: matching) {
                    headers[k] = v
                }
            }
        }
        return headers
    }

    nonisolated private static func cookie(_ cookie: HTTPCookie, matches url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if cookie.isSecure, url.scheme?.lowercased() != "https" { return false }
        if let expires = cookie.expiresDate, expires < Date() { return false }
        let domain = cookie.domain.lowercased()
        let hostMatches = domain.hasPrefix(".")
            ? (host.hasSuffix(domain) || host == String(domain.dropFirst()))
            : (host == domain)
        guard hostMatches else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        return path.hasPrefix(cookie.path)
    }

    private func launchWorker(to staging: URL, headers: [String: String], checkpoint: Checkpoint?) {
        Self.log.notice("Starting parallel download (\(self.targetConnections)x) for \(self.suggestedFilename, privacy: .public) (\(self.totalBytes) bytes)")
        let worker = Worker(
            url: url,
            filename: suggestedFilename,
            fromHost: fromHost,
            pageURL: pageURL,
            destination: destinationURL ?? staging,
            staging: staging,
            replacesExisting: replacesExisting,
            persistsCheckpoint: persistsCheckpoint,
            totalBytes: totalBytes,
            connections: targetConnections,
            headers: headers,
            checkpoint: checkpoint,
            onProgress: { [weak self] completed, activeConnections, segments in
                Task { @MainActor [weak self] in
                    guard let self, !self.terminal else { return }
                    self.parallelConnections = activeConnections
                    self.downloadSegments = segments
                    self.progress.completedUnitCount = completed
                }
            },
            onAutoPause: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.terminal, !self.canceled else { return }
                    self.isPaused = true
                    self.onAutoPause?()
                }
            },
            onComplete: { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, !self.terminal else { return }
                    switch result {
                    case .success(let usedConnections):
                        let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - self.startedAt)
                        let mbps = Double(self.totalBytes) / (1024 * 1024) / elapsed
                        Self.log.notice("Finished \(self.suggestedFilename, privacy: .public) (\(usedConnections)x) in \(String(format: "%.2f", elapsed), privacy: .public)s (\(String(format: "%.2f", mbps), privacy: .public) MB/s)")
                        self.progress.completedUnitCount = self.totalBytes
                        self.terminal = true
                        self.worker = nil
                        self.downloadEvents?.downloadDidFinish(self)
                    case .failure(let error):
                        self.fail(error)
                    }
                }
            }
        )
        self.worker = worker
        if checkpoint != nil {
            worker.resume()
        } else {
            worker.start()
        }
    }

    private func fail(_ error: Error) {
        guard !terminal else { return }
        terminal = true
        isPaused = false
        wasActiveBeforeSleep = false
        worker?.cancel()
        worker = nil
        downloadEvents?.download(self, didFailWithError: error, resumeData: nil)
    }

    /// Pauses active chunk transfers without discarding `DownloadFile.staging`.
    func pauseDownload(activeElapsed: TimeInterval = 0) {
        guard !terminal, !canceled else { return }
        isPaused = true
        worker?.pause(activeElapsed: activeElapsed)
    }

    /// Resumes paused chunk transfers from each chunk's exact `start + written` offset.
    func resumeDownload() {
        guard !terminal, !canceled, isPaused else { return }
        isPaused = false
        wasActiveBeforeSleep = false
        if let worker {
            worker.resume()
        } else if let pending = pendingStart {
            pendingStart = nil
            launchWorker(to: pending.staging, headers: pending.headers, checkpoint: nil)
        } else if let cp = restoredCheckpoint {
            restoredCheckpoint = nil
            launchWorker(to: cp.staging, headers: cp.headers, checkpoint: cp)
        }
    }

    func cancelDownload(_ done: @escaping @MainActor (Data?) -> Void) {
        canceled = true
        isPaused = false
        worker?.cancel()
        worker = nil
        fail(URLError(.cancelled))
        done(nil)
    }

    func restartDownload(from resumeData: Data?, fallback: (any PageHandle)?,
                         done: @escaping @MainActor ((any PageDownload)?) -> Void) {
        let next = ParallelDownload(restarting: self)
        done(next)
        next.startFresh()
    }
}

// MARK: - Global Connection Pool & Per-Host Learned Limits

private extension ParallelDownload {
    final class HostLimits: @unchecked Sendable {
        static let shared = HostLimits()
        private static let ttl: CFAbsoluteTime = 600 // 10 minutes

        private let lock = NSLock()
        private var limits: [String: (limit: Int, expiresAt: CFAbsoluteTime)] = [:]

        func limit(for host: String) -> Int? {
            guard !host.isEmpty else { return nil }
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            defer { lock.unlock() }
            guard let entry = limits[host] else { return nil }
            if now >= entry.expiresAt {
                limits.removeValue(forKey: host)
                return nil
            }
            return entry.limit
        }

        func record(host: String, limit: Int) {
            guard !host.isEmpty else { return }
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            limits[host] = (max(1, limit), now + Self.ttl)
            lock.unlock()
        }
    }

    final class ConnectionPool: @unchecked Sendable {
        static let shared = ConnectionPool()
        private static let maxGlobalConnections = 12

        private let lock = NSLock()
        private var activeCount = 0
        private var waiters: [ObjectIdentifier: @Sendable () -> Void] = [:]

        func tryAcquire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard activeCount < Self.maxGlobalConnections else { return false }
            activeCount += 1
            return true
        }

        func release(count: Int = 1) {
            guard count > 0 else { return }
            lock.lock()
            activeCount = max(0, activeCount - count)
            let callbacks = Array(waiters.values)
            lock.unlock()
            for cb in callbacks {
                DispatchQueue.global(qos: .utility).async(execute: cb)
            }
        }

        func registerWaiter(id: ObjectIdentifier, callback: @escaping @Sendable () -> Void) {
            lock.lock()
            waiters[id] = callback
            lock.unlock()
        }

        func unregisterWaiter(id: ObjectIdentifier) {
            lock.lock()
            waiters.removeValue(forKey: id)
            lock.unlock()
        }
    }
}

// MARK: - Segmented URLSession Worker

private extension ParallelDownload {
    final class Worker: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let splitAlign: Int64 = 4096
        private static let minStealRemainingBytes: Int64 = 2 * 1024 * 1024
        private static let minRaceRemainingBytes: Int64 = 64 * 1024
        private static let maxChunkRetries = 8

        private struct Chunk {
            let index: Int
            let start: Int64
            var end: Int64 // inclusive; may shrink when work-stealing splits the tail
            var written: Int64 = 0
            var retries: Int = 0
            var wasTrimmed: Bool = false
            var expectedLength: Int64 { end - start + 1 }
            var remaining: Int64 { max(0, expectedLength - written) }
            var completed: Bool { written >= expectedLength }
        }

        private let url: URL
        private let filename: String
        private let fromHost: String
        private let pageURL: URL?
        private let destination: URL
        private let staging: URL
        private let replacesExisting: Bool
        private let persistsCheckpoint: Bool
        private let totalBytes: Int64
        private let targetConnections: Int
        private let headers: [String: String]
        private let onProgress: @Sendable (Int64, Int, [DownloadSegment]) -> Void
        private let onAutoPause: @Sendable () -> Void
        private let onComplete: @Sendable (Result<Int, Error>) -> Void

        private let lock = NSLock()
        private let ioLock = NSLock()
        private let queue: OperationQueue = {
            let q = OperationQueue()
            q.name = "yab.parallel-download"
            q.maxConcurrentOperationCount = 1
            return q
        }()

        private var session: URLSession?
        private var fd: Int32 = -1
        private var allChunks: [Chunk] = []
        private var pendingIndices: [Int] = []
        private var taskToChunkIndex: [Int: Int] = [:]
        private var taskRequestedRange: [Int: (start: Int64, end: Int64)] = [:]
        private var taskCursor: [Int: Int64] = [:]
        private var taskIsRacer: Set<Int> = []
        private var activeResponseReceived: Set<Int> = []
        private var tasks: [Int: URLSessionDataTask] = [:]
        private var heldPoolSlots: Int = 0
        private var ifRangeValidator: String?
        private var maxConcurrency: Int
        private var totalWritten: Int64 = 0
        private var usedConnections: Int = 1
        private var finished = false
        private var paused = false
        private var generation: Int = 0
        private var probeAccepted = false
        private var tailRacingAllowed = true
        private var fallbackSingleStream = false
        private var lastProgressReport: CFAbsoluteTime = 0
        private var lastCheckpointSave: CFAbsoluteTime = 0
        private var lastStepDown: CFAbsoluteTime = 0
        private var savedActiveElapsed: TimeInterval = 0

        init(url: URL, filename: String, fromHost: String, pageURL: URL?, destination: URL,
             staging: URL, replacesExisting: Bool, persistsCheckpoint: Bool,
             totalBytes: Int64, connections: Int, headers: [String: String],
             checkpoint: Checkpoint?,
             onProgress: @escaping @Sendable (Int64, Int, [DownloadSegment]) -> Void,
             onAutoPause: @escaping @Sendable () -> Void,
             onComplete: @escaping @Sendable (Result<Int, Error>) -> Void) {
            self.url = url
            self.filename = filename
            self.fromHost = fromHost
            self.pageURL = pageURL
            self.destination = destination
            self.staging = staging
            self.replacesExisting = replacesExisting
            self.persistsCheckpoint = persistsCheckpoint
            self.totalBytes = totalBytes
            let hostCap = HostLimits.shared.limit(for: url.host()?.lowercased() ?? "")
            self.targetConnections = max(1, min(connections, hostCap ?? connections))
            self.maxConcurrency = self.targetConnections
            self.headers = headers
            self.onProgress = onProgress
            self.onAutoPause = onAutoPause
            self.onComplete = onComplete
            super.init()

            if let cp = checkpoint {
                self.ifRangeValidator = cp.ifRangeValidator
                self.savedActiveElapsed = cp.activeElapsed
                self.allChunks = cp.chunks.map { Chunk(index: $0.index, start: $0.start, end: $0.end, written: $0.written) }
                self.totalWritten = cp.chunks.reduce(Int64(0)) { $0 + $1.written }
                self.paused = true
                self.probeAccepted = true
                let config = URLSessionConfiguration.ephemeral
                config.httpMaximumConnectionsPerHost = max(targetConnections + 2, 16)
                config.waitsForConnectivity = true
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 0
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.urlCache = nil
                self.session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
            }
            ConnectionPool.shared.registerWaiter(id: ObjectIdentifier(self)) { [weak self] in
                self?.pumpPendingChunks()
            }
        }

        deinit {
            ConnectionPool.shared.unregisterWaiter(id: ObjectIdentifier(self))
        }

        private func writeCheckpointLocked(activeElapsed: TimeInterval? = nil) {
            guard persistsCheckpoint, !allChunks.isEmpty else { return }
            if let activeElapsed, activeElapsed > 0 { savedActiveElapsed = activeElapsed }
            let cp = Checkpoint(
                url: url,
                destination: destination,
                staging: staging,
                filename: filename,
                fromHost: fromHost,
                pageURL: pageURL,
                totalBytes: totalBytes,
                targetConnections: targetConnections,
                ifRangeValidator: ifRangeValidator,
                headers: headers,
                chunks: allChunks.map { SavedChunk(index: $0.index, start: $0.start, end: $0.end, written: $0.written) },
                activeElapsed: savedActiveElapsed,
                replacesExisting: replacesExisting
            )
            let cpURL = staging.deletingLastPathComponent().appendingPathComponent(ParallelDownload.checkpointFilename)
            if let data = try? JSONEncoder().encode(cp) {
                try? data.write(to: cpURL, options: .atomic)
            }
        }

        func start() {
            let opened = open(staging.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
            guard opened >= 0 else {
                finish(.failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
                return
            }
            if ftruncate(opened, off_t(totalBytes)) != 0 {
                let err = errno
                close(opened)
                finish(.failure(POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)))
                return
            }

            let config = URLSessionConfiguration.ephemeral
            config.httpMaximumConnectionsPerHost = max(targetConnections + 2, 16)
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 0
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil

            let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)

            let alignedChunk = max(Self.splitAlign, (totalBytes / Int64(targetConnections)) & ~(Self.splitAlign - 1))
            var built: [Chunk] = []
            for i in 0..<targetConnections {
                let start = Int64(i) * alignedChunk
                guard start < totalBytes else { break }
                let end = (i == targetConnections - 1) ? (totalBytes - 1) : min(totalBytes - 1, start + alignedChunk - 1)
                built.append(Chunk(index: i, start: start, end: end))
            }

            lock.lock()
            self.fd = opened
            self.session = session
            self.allChunks = built
            self.pendingIndices = built.count > 1 ? Array(1..<built.count) : []
            lock.unlock()

            // Probe with Chunk 0 first; fan out remaining chunks once 206 arrives.
            launchChunk(index: 0, rangeHeader: true)
        }

        func pause(activeElapsed: TimeInterval = 0) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            if paused {
                writeCheckpointLocked(activeElapsed: activeElapsed)
                lock.unlock()
                return
            }
            paused = true
            generation += 1
            let activeTasks = Array(tasks.values)
            let slotsToRelease = heldPoolSlots
            heldPoolSlots = 0
            tasks.removeAll()
            taskToChunkIndex.removeAll()
            taskRequestedRange.removeAll()
            taskCursor.removeAll()
            taskIsRacer.removeAll()
            activeResponseReceived.removeAll()
            pendingIndices.removeAll()
            let writtenNow = totalWritten
            writeCheckpointLocked(activeElapsed: activeElapsed)
            lock.unlock()

            for task in activeTasks { task.cancel() }
            ConnectionPool.shared.release(count: slotsToRelease)

            ioLock.lock()
            lock.lock()
            let fdToClose = fd
            fd = -1
            lock.unlock()
            if fdToClose >= 0 { close(fdToClose) }
            ioLock.unlock()

            ParallelDownload.log.notice("Paused \(self.filename, privacy: .public) at \(writtenNow)/\(self.totalBytes) bytes")
        }

        func resume() {
            lock.lock()
            guard !finished, paused else { lock.unlock(); return }
            let isFallback = fallbackSingleStream
            lock.unlock()

            var opened = open(staging.path, O_RDWR | O_CLOEXEC, 0o644)
            var resetAll = false
            if opened < 0 {
                opened = open(staging.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
                guard opened >= 0 else {
                    finish(.failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
                    return
                }
                if ftruncate(opened, off_t(totalBytes)) != 0 {
                    let err = errno
                    close(opened)
                    finish(.failure(POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)))
                    return
                }
                resetAll = true
            }

            lock.lock()
            guard !finished, paused else {
                lock.unlock()
                close(opened)
                return
            }
            fd = opened
            paused = false
            generation += 1
            // Without an ETag/Last-Modified validator, restart from byte 0 on resume
            // rather than risking mixing two file versions of the same size.
            let mustReset = resetAll || isFallback || ifRangeValidator == nil
            if mustReset {
                totalWritten = 0
                for i in allChunks.indices {
                    allChunks[i].written = 0
                    allChunks[i].retries = 0
                }
            } else {
                for i in allChunks.indices {
                    allChunks[i].retries = 0
                }
            }
            if isFallback {
                pendingIndices.removeAll()
                let used = usedConnections
                lock.unlock()
                ParallelDownload.log.notice("Resuming single-stream fallback for \(self.filename, privacy: .public)")
                if allChunks.allSatisfy(\.completed) {
                    finish(.success(used))
                } else {
                    launchChunk(index: 0, rangeHeader: false)
                }
                return
            }
            pendingIndices = allChunks.indices.filter { !allChunks[$0].completed }
            let allDone = pendingIndices.isEmpty
            let used = usedConnections
            lock.unlock()

            ParallelDownload.log.notice("Resuming \(self.filename, privacy: .public) (\(self.pendingIndices.count) incomplete chunks)")
            if allDone {
                finish(.success(used))
            } else {
                pumpPendingChunks()
            }
        }

        func cancel() {
            finish(.failure(URLError(.cancelled)))
        }

        private func launchChunk(index: Int, rangeHeader: Bool, expectedGeneration: Int? = nil, isRacer: Bool = false) {
            lock.lock()
            if let expectedGeneration, expectedGeneration != generation { lock.unlock(); return }
            guard !finished, !paused, let session, index < allChunks.count else { lock.unlock(); return }
            let chunk = allChunks[index]
            guard !chunk.completed else { lock.unlock(); return }
            let validator = ifRangeValidator
            let reqStart = chunk.start + chunk.written
            let reqEnd = chunk.end
            lock.unlock()

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            if rangeHeader {
                request.setValue("bytes=\(reqStart)-\(reqEnd)", forHTTPHeaderField: "Range")
                if let validator {
                    request.setValue(validator, forHTTPHeaderField: "If-Range")
                }
            }

            lock.lock()
            if let expectedGeneration, expectedGeneration != generation { lock.unlock(); return }
            guard !finished, !paused else { lock.unlock(); return }
            guard ConnectionPool.shared.tryAcquire() else {
                if !isRacer, !pendingIndices.contains(index) { pendingIndices.insert(index, at: 0) }
                lock.unlock()
                return
            }
            heldPoolSlots += 1
            let task = session.dataTask(with: request)
            taskToChunkIndex[task.taskIdentifier] = index
            taskRequestedRange[task.taskIdentifier] = (reqStart, reqEnd)
            taskCursor[task.taskIdentifier] = reqStart
            if isRacer { taskIsRacer.insert(task.taskIdentifier) }
            tasks[task.taskIdentifier] = task
            lock.unlock()
            task.resume()
        }

        private func pumpPendingChunks() {
            var toLaunch: [(index: Int, isRacer: Bool)] = []
            var gen = 0
            lock.lock()
            guard !finished, !paused else { lock.unlock(); return }
            if !probeAccepted && !fallbackSingleStream {
                if let zeroPos = pendingIndices.firstIndex(of: 0), tasks.isEmpty {
                    pendingIndices.remove(at: zeroPos)
                    gen = generation
                    lock.unlock()
                    launchChunk(index: 0, rangeHeader: true, expectedGeneration: gen)
                    return
                }
                lock.unlock()
                return
            }
            if pendingIndices.isEmpty, !fallbackSingleStream, tasks.count < maxConcurrency {
                stealWorkLocked()
            }
            while !finished, !paused, (tasks.count + toLaunch.count) < maxConcurrency, !pendingIndices.isEmpty {
                let next = pendingIndices.removeFirst()
                if next < allChunks.count, !allChunks[next].completed {
                    toLaunch.append((next, false))
                }
            }
            // Tail-racing: if nothing left is splittable and we have an idle slot, race the slowest tail chunk.
            if toLaunch.isEmpty, pendingIndices.isEmpty, !fallbackSingleStream, tailRacingAllowed,
               tasks.count < maxConcurrency, let raceIdx = findRaceCandidateLocked() {
                toLaunch.append((raceIdx, true))
            }
            usedConnections = max(usedConnections, tasks.count + toLaunch.count)
            gen = generation
            lock.unlock()

            // Immediate fan-out once probe is accepted (no artificial stagger).
            for item in toLaunch {
                launchChunk(index: item.index, rangeHeader: !fallbackSingleStream, expectedGeneration: gen, isRacer: item.isRacer)
            }
        }

        /// Finds an active chunk with > 64 KB remaining that does not already have a racer.
        private func findRaceCandidateLocked() -> Int? {
            var counts: [Int: Int] = [:]
            for (_, idx) in taskToChunkIndex { counts[idx, default: 0] += 1 }
            var bestIdx: Int?
            var bestRemaining: Int64 = Self.minRaceRemainingBytes
            for (taskID, chunkIdx) in taskToChunkIndex {
                guard activeResponseReceived.contains(taskID),
                      counts[chunkIdx] == 1,
                      chunkIdx < allChunks.count else { continue }
                let rem = allChunks[chunkIdx].remaining
                if rem > bestRemaining {
                    bestRemaining = rem
                    bestIdx = chunkIdx
                }
            }
            return bestIdx
        }

        /// IDM-style dynamic work-stealing: when a connection becomes idle and
        /// another active chunk still has > 2 MB unread, split its remaining range at a 4 KiB-aligned midpoint.
        private func stealWorkLocked() {
            var bestIndex: Int?
            var bestRemaining: Int64 = Self.minStealRemainingBytes
            for (taskID, chunkIdx) in taskToChunkIndex {
                guard activeResponseReceived.contains(taskID), chunkIdx < allChunks.count else { continue }
                let rem = allChunks[chunkIdx].remaining
                if rem > bestRemaining {
                    bestRemaining = rem
                    bestIndex = chunkIdx
                }
            }
            guard let donorIdx = bestIndex else { return }
            let donor = allChunks[donorIdx]
            let currentPos = donor.start + donor.written
            let half = donor.remaining / 2
            guard half >= 512 * 1024 else { return }
            let rawSplit = currentPos + half
            let thiefStart = (rawSplit + Self.splitAlign - 1) & ~(Self.splitAlign - 1)
            let newDonorEnd = thiefStart - 1
            let thiefEnd = donor.end
            guard newDonorEnd > currentPos, thiefStart <= thiefEnd else { return }

            allChunks[donorIdx].end = newDonorEnd
            allChunks[donorIdx].wasTrimmed = true
            let newChunk = Chunk(index: allChunks.count, start: thiefStart, end: thiefEnd)
            allChunks.append(newChunk)
            pendingIndices.append(newChunk.index)
            ParallelDownload.log.debug("Work-steal on \(self.filename, privacy: .public): split chunk \(donorIdx) at \(thiefStart)-\(thiefEnd)")
        }

        private func isTransientError(_ error: Error) -> Bool {
            let ns = error as NSError
            guard ns.domain == NSURLErrorDomain else { return false }
            switch ns.code {
            case NSURLErrorNetworkConnectionLost,
                 NSURLErrorTimedOut,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorInternationalRoamingOff,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorCallIsActive:
                return true
            default:
                return false
            }
        }

        private func retryAfterSeconds(from http: HTTPURLResponse) -> TimeInterval? {
            guard let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
                  !raw.isEmpty else { return nil }
            if let secs = TimeInterval(raw) {
                return min(60.0, max(0.5, secs))
            }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(abbreviation: "GMT")
            fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = fmt.date(from: raw) {
                let delta = date.timeIntervalSinceNow
                return min(60.0, max(0.5, delta))
            }
            return nil
        }

        private func requeueChunkWithBackoff(chunkIndex: Int, retryAfter: TimeInterval?, reason: String) {
            var delay: TimeInterval = 1.0
            var gen = 0
            var exceeded = false
            lock.lock()
            guard !finished, !paused, chunkIndex < allChunks.count else { lock.unlock(); return }
            allChunks[chunkIndex].retries += 1
            let attempt = allChunks[chunkIndex].retries
            if attempt > Self.maxChunkRetries {
                exceeded = true
            } else {
                let backoff = min(16.0, pow(2.0, Double(attempt - 1)))
                delay = max(backoff, retryAfter ?? 0)
                gen = generation
            }
            lock.unlock()

            if exceeded {
                ParallelDownload.log.notice("Chunk \(chunkIndex) exhausted retries on \(self.filename, privacy: .public) (\(reason, privacy: .public)); auto-pausing to preserve progress")
                pause()
                onAutoPause()
                return
            }

            ParallelDownload.log.notice("Retrying chunk \(chunkIndex) of \(self.filename, privacy: .public) in \(String(format: "%.1f", delay), privacy: .public)s (attempt \(attempt)/\(Self.maxChunkRetries), \(reason, privacy: .public))")
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                guard !self.finished, !self.paused, self.generation == gen,
                      chunkIndex < self.allChunks.count, !self.allChunks[chunkIndex].completed else {
                    self.lock.unlock()
                    return
                }
                if self.fallbackSingleStream {
                    self.allChunks[chunkIndex].written = 0
                    self.totalWritten = 0
                }
                if !self.pendingIndices.contains(chunkIndex) {
                    self.pendingIndices.insert(chunkIndex, at: 0)
                }
                self.lock.unlock()
                self.pumpPendingChunks()
            }
        }

        private func stepDownConcurrencyOnly(statusCode: Int) {
            let now = CFAbsoluteTimeGetCurrent()
            var didStepDown = false
            var cap = 1
            lock.lock()
            guard !finished, !paused else { lock.unlock(); return }
            tailRacingAllowed = false
            // Debounce step-down: multiple simultaneous 429/503 responses only
            // reduce concurrency once per 2s window so we settle at the server's
            // actual limit (e.g. 4x or 6x) instead of collapsing straight to 1x.
            if now - lastStepDown >= 2.0 {
                lastStepDown = now
                didStepDown = true
                switch maxConcurrency {
                case 9...: maxConcurrency = 8
                case 7...8: maxConcurrency = 6
                case 5...6: maxConcurrency = 4
                case 3...4: maxConcurrency = 2
                default: maxConcurrency = 1
                }
            }
            cap = maxConcurrency
            lock.unlock()

            if didStepDown {
                if let host = url.host()?.lowercased() {
                    HostLimits.shared.record(host: host, limit: cap)
                }
                ParallelDownload.log.notice("Rate limited (HTTP \(statusCode)) on \(self.filename, privacy: .public); stepping down to \(cap)x")
            }
        }

        private func stepDownConcurrencyAndRequeue(chunkIndex: Int, retryAfter: TimeInterval?, statusCode: Int) {
            stepDownConcurrencyOnly(statusCode: statusCode)
            requeueChunkWithBackoff(chunkIndex: chunkIndex, retryAfter: retryAfter ?? 1.5, reason: "HTTP \(statusCode)")
        }

        private func startFallbackSingleStream() {
            ParallelDownload.log.notice("Falling back to single-stream for \(self.filename, privacy: .public)")
            lock.lock()
            guard !finished, !paused else { lock.unlock(); return }
            fallbackSingleStream = true
            maxConcurrency = 1
            usedConnections = 1
            totalWritten = 0
            allChunks = [Chunk(index: 0, start: 0, end: totalBytes - 1)]
            pendingIndices.removeAll()
            taskToChunkIndex.removeAll()
            taskRequestedRange.removeAll()
            taskCursor.removeAll()
            taskIsRacer.removeAll()
            activeResponseReceived.removeAll()
            let existing = Array(tasks.values)
            let slotsToRelease = heldPoolSlots
            heldPoolSlots = 0
            tasks.removeAll()
            generation += 1
            let gen = generation
            lock.unlock()

            for task in existing { task.cancel() }
            ConnectionPool.shared.release(count: slotsToRelease)
            launchChunk(index: 0, rangeHeader: false, expectedGeneration: gen)
        }

        private func snapshotSegmentsLocked() -> [DownloadSegment] {
            guard totalBytes > 0 else { return [] }
            let total = Double(totalBytes)
            return allChunks
                .sorted { $0.start < $1.start }
                .map { c in
                    DownloadSegment(
                        start: Double(c.start) / total,
                        end: Double(c.end + 1) / total,
                        filled: Double(c.start + c.written) / total
                    )
                }
        }

        private func finish(_ result: Result<Int, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            paused = false
            generation += 1
            let sessionToStop = session
            session = nil
            let slotsToRelease = heldPoolSlots
            heldPoolSlots = 0
            tasks.removeAll()
            taskToChunkIndex.removeAll()
            taskRequestedRange.removeAll()
            taskCursor.removeAll()
            taskIsRacer.removeAll()
            activeResponseReceived.removeAll()
            pendingIndices.removeAll()
            lock.unlock()

            ConnectionPool.shared.unregisterWaiter(id: ObjectIdentifier(self))
            ConnectionPool.shared.release(count: slotsToRelease)
            sessionToStop?.invalidateAndCancel()

            ioLock.lock()
            lock.lock()
            let fdToClose = fd
            fd = -1
            lock.unlock()
            if fdToClose >= 0 { close(fdToClose) }
            ioLock.unlock()

            onComplete(result)
        }

        /// Verifies `Content-Range: bytes <start>-<end>/<total>` matches our chunk.
        private func contentRangeMatches(_ header: String?, expectedStart: Int64, expectedEnd: Int64) -> Bool {
            guard let header else { return true }
            let trimmed = header.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("bytes ") else { return false }
            let body = trimmed.dropFirst(6)
            let parts = body.split(separator: "/")
            guard parts.count == 2 else { return false }
            if parts[1] != "*", let reportedTotal = Int64(parts[1]), reportedTotal != totalBytes { return false }
            let bounds = parts[0].split(separator: "-")
            guard bounds.count == 2, let s = Int64(bounds[0]), let e = Int64(bounds[1]) else { return false }
            return s == expectedStart && e == expectedEnd
        }

        // MARK: URLSessionDataDelegate

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(URLError(.badServerResponse)))
                return
            }

            lock.lock()
            let isFinished = finished
            let isPaused = paused
            let chunkIndex = taskToChunkIndex[dataTask.taskIdentifier]
            let requested = taskRequestedRange[dataTask.taskIdentifier]
            let isFallback = fallbackSingleStream
            let chunk = chunkIndex.flatMap { $0 < allChunks.count ? allChunks[$0] : nil }
            lock.unlock()

            guard !isFinished, !isPaused, let chunkIndex, let chunk else {
                completionHandler(.cancel)
                return
            }

            // Rate limit on any chunk (including Chunk 0 and tail racers): disable tail-racing,
            // step down concurrency, and retry primary chunks with backoff.
            if http.statusCode == 429 || http.statusCode == 503 {
                completionHandler(.cancel)
                var releaseSlot = false
                var otherActive = false
                lock.lock()
                if tasks.removeValue(forKey: dataTask.taskIdentifier) != nil, heldPoolSlots > 0 {
                    heldPoolSlots -= 1
                    releaseSlot = true
                }
                taskToChunkIndex.removeValue(forKey: dataTask.taskIdentifier)
                taskRequestedRange.removeValue(forKey: dataTask.taskIdentifier)
                taskCursor.removeValue(forKey: dataTask.taskIdentifier)
                let wasRacer = taskIsRacer.remove(dataTask.taskIdentifier) != nil
                activeResponseReceived.remove(dataTask.taskIdentifier)
                tailRacingAllowed = false
                otherActive = taskToChunkIndex.values.contains(chunkIndex)
                lock.unlock()
                if releaseSlot { ConnectionPool.shared.release() }
                if !wasRacer || !otherActive {
                    stepDownConcurrencyAndRequeue(chunkIndex: chunkIndex, retryAfter: retryAfterSeconds(from: http), statusCode: http.statusCode)
                } else {
                    // Record lower host limit without requeuing while primary continues.
                    stepDownConcurrencyOnly(statusCode: http.statusCode)
                }
                return
            }

            if isFallback {
                guard (200..<300).contains(http.statusCode) else {
                    completionHandler(.cancel)
                    finish(.failure(DownloadRequest.failure(http) ?? URLError(.badServerResponse)))
                    return
                }
                if http.expectedContentLength >= 0, http.expectedContentLength != totalBytes {
                    completionHandler(.cancel)
                    finish(.failure(URLError(.badServerResponse)))
                    return
                }
                completionHandler(.allow)
                return
            }

            let expectedStart = requested?.start ?? (chunk.start + chunk.written)
            let expectedEnd = requested?.end ?? chunk.end

            if chunkIndex == 0 {
                if http.statusCode == 206 {
                    guard contentRangeMatches(http.value(forHTTPHeaderField: "Content-Range"),
                                              expectedStart: expectedStart, expectedEnd: expectedEnd) else {
                        completionHandler(.cancel)
                        startFallbackSingleStream()
                        return
                    }
                    // Capture ETag (or Last-Modified) for If-Range integrity on remaining chunks.
                    let validator = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "Last-Modified")
                    lock.lock()
                    if ifRangeValidator == nil { ifRangeValidator = validator }
                    probeAccepted = true
                    activeResponseReceived.insert(dataTask.taskIdentifier)
                    lock.unlock()
                    completionHandler(.allow)
                    pumpPendingChunks()
                } else if http.statusCode == 200 {
                    if http.expectedContentLength >= 0, http.expectedContentLength != totalBytes {
                        completionHandler(.cancel)
                        finish(.failure(URLError(.badServerResponse)))
                        return
                    }
                    ParallelDownload.log.notice("Server returned 200 instead of 206; continuing single-stream for \(self.filename, privacy: .public)")
                    lock.lock()
                    fallbackSingleStream = true
                    maxConcurrency = 1
                    usedConnections = 1
                    totalWritten = 0
                    allChunks = [Chunk(index: 0, start: 0, end: totalBytes - 1)]
                    taskCursor[dataTask.taskIdentifier] = 0
                    pendingIndices.removeAll()
                    activeResponseReceived.insert(dataTask.taskIdentifier)
                    lock.unlock()
                    completionHandler(.allow)
                } else {
                    completionHandler(.cancel)
                    startFallbackSingleStream()
                }
                return
            }

            guard http.statusCode == 206,
                  contentRangeMatches(http.value(forHTTPHeaderField: "Content-Range"),
                                      expectedStart: expectedStart, expectedEnd: expectedEnd) else {
                completionHandler(.cancel)
                var racerWithPartner = false
                var releaseSlot = false
                lock.lock()
                if taskIsRacer.contains(dataTask.taskIdentifier) {
                    let otherActive = taskToChunkIndex.contains { $0.key != dataTask.taskIdentifier && $0.value == chunkIndex }
                    if otherActive {
                        racerWithPartner = true
                        tailRacingAllowed = false
                        if tasks.removeValue(forKey: dataTask.taskIdentifier) != nil, heldPoolSlots > 0 {
                            heldPoolSlots -= 1
                            releaseSlot = true
                        }
                        taskToChunkIndex.removeValue(forKey: dataTask.taskIdentifier)
                        taskRequestedRange.removeValue(forKey: dataTask.taskIdentifier)
                        taskCursor.removeValue(forKey: dataTask.taskIdentifier)
                        taskIsRacer.remove(dataTask.taskIdentifier)
                        activeResponseReceived.remove(dataTask.taskIdentifier)
                    }
                }
                lock.unlock()
                if racerWithPartner {
                    if releaseSlot { ConnectionPool.shared.release() }
                    return
                }
                // If-Range mismatch (file changed on server) or invalid range -> clean single-stream fallback.
                startFallbackSingleStream()
                return
            }
            lock.lock()
            activeResponseReceived.insert(dataTask.taskIdentifier)
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            ioLock.lock()

            lock.lock()
            guard !finished, !paused, fd >= 0, let chunkIndex = taskToChunkIndex[dataTask.taskIdentifier],
                  chunkIndex < allChunks.count else {
                lock.unlock()
                ioLock.unlock()
                return
            }
            let chunk = allChunks[chunkIndex]
            let writeFD = fd
            let offset = taskCursor[dataTask.taskIdentifier] ?? (chunk.start + chunk.written)
            let maxAllowed = max(0, chunk.end - offset + 1)
            let isFallback = fallbackSingleStream
            let wasTrimmed = chunk.wasTrimmed
            let gen = generation
            lock.unlock()

            if maxAllowed == 0 {
                ioLock.unlock()
                if isFallback || !wasTrimmed {
                    // Server sent more bytes than expected for an untrimmed chunk or fallback stream.
                    finish(.failure(URLError(.badServerResponse)))
                } else {
                    dataTask.cancel()
                }
                return
            }

            if Int64(data.count) > maxAllowed, (isFallback || !wasTrimmed) {
                ioLock.unlock()
                finish(.failure(URLError(.badServerResponse)))
                return
            }

            let bytesToWrite = min(Int64(data.count), maxAllowed)
            let hitShrunkBoundary = bytesToWrite < Int64(data.count)

            let writeError: Error? = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                var remaining = Int(bytesToWrite)
                var cursor = 0
                while remaining > 0 {
                    let n = pwrite(writeFD, base.advanced(by: cursor), remaining, off_t(offset + Int64(cursor)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        return POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    cursor += n
                    remaining -= n
                }
                return nil
            }

            if let writeError {
                ioLock.unlock()
                lock.lock()
                let isPausedNow = paused
                lock.unlock()
                if !isPausedNow { finish(.failure(writeError)) }
                return
            }

            var partnersToCancel: [URLSessionDataTask] = []
            lock.lock()
            guard !finished, !paused, generation == gen,
                  taskToChunkIndex[dataTask.taskIdentifier] == chunkIndex,
                  chunkIndex < allChunks.count else {
                lock.unlock()
                ioLock.unlock()
                return
            }
            let newCursor = offset + bytesToWrite
            taskCursor[dataTask.taskIdentifier] = newCursor
            let newWritten = max(allChunks[chunkIndex].written, newCursor - allChunks[chunkIndex].start)
            let delta = newWritten - allChunks[chunkIndex].written
            allChunks[chunkIndex].written = newWritten
            allChunks[chunkIndex].retries = 0
            totalWritten += delta
            let written = totalWritten
            let active = fallbackSingleStream ? 1 : maxConcurrency
            let now = CFAbsoluteTimeGetCurrent()
            let shouldReport = (now - lastProgressReport >= 0.05) || (written >= totalBytes)
            let segments = shouldReport ? snapshotSegmentsLocked() : []
            if shouldReport { lastProgressReport = now }
            if now - lastCheckpointSave >= 5.0 {
                lastCheckpointSave = now
                writeCheckpointLocked()
            }
            let chunkCompleted = allChunks[chunkIndex].completed
            if chunkCompleted {
                for (tid, idx) in taskToChunkIndex where idx == chunkIndex && tid != dataTask.taskIdentifier {
                    if let partner = tasks[tid] { partnersToCancel.append(partner) }
                }
            }
            lock.unlock()
            ioLock.unlock()

            for partner in partnersToCancel { partner.cancel() }
            if shouldReport {
                onProgress(min(written, totalBytes), active, segments)
            }
            if hitShrunkBoundary && chunkCompleted {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let isFinished = finished
            let isPaused = paused
            let chunkIndex = taskToChunkIndex.removeValue(forKey: task.taskIdentifier)
            taskRequestedRange.removeValue(forKey: task.taskIdentifier)
            taskCursor.removeValue(forKey: task.taskIdentifier)
            let wasRacer = taskIsRacer.remove(task.taskIdentifier) != nil
            activeResponseReceived.remove(task.taskIdentifier)
            let wasTracked = tasks.removeValue(forKey: task.taskIdentifier) != nil
            var releaseSlot = false
            if wasTracked, heldPoolSlots > 0 {
                heldPoolSlots -= 1
                releaseSlot = true
            }
            let chunkDone = chunkIndex.map { $0 < allChunks.count && allChunks[$0].completed } ?? false
            let otherActiveOnChunk = chunkIndex.map { idx in taskToChunkIndex.values.contains(idx) } ?? false
            let allDone = allChunks.allSatisfy(\.completed) && pendingIndices.isEmpty && tasks.isEmpty
            let used = usedConnections
            lock.unlock()

            if releaseSlot { ConnectionPool.shared.release() }
            guard !isFinished, !isPaused, wasTracked else { return }

            if let error {
                if (error as NSError).code == NSURLErrorCancelled {
                    // Work-stealing or tail-racing cancels a partner task once the chunk completes.
                    if chunkDone {
                        if allDone {
                            finish(.success(used))
                        } else {
                            pumpPendingChunks()
                        }
                    }
                    return
                }
                // If a partner task is still actively downloading this chunk, let it finish.
                if otherActiveOnChunk {
                    if wasRacer {
                        lock.lock()
                        tailRacingAllowed = false
                        lock.unlock()
                    }
                    pumpPendingChunks()
                    return
                }
                if let chunkIndex, isTransientError(error) {
                    requeueChunkWithBackoff(chunkIndex: chunkIndex, retryAfter: nil, reason: error.localizedDescription)
                    return
                }
                finish(.failure(error))
                return
            }

            // Strict integrity check: if the server closed the stream early and no partner is active, retry.
            if let chunkIndex, !chunkDone {
                if otherActiveOnChunk {
                    pumpPendingChunks()
                    return
                }
                requeueChunkWithBackoff(chunkIndex: chunkIndex, retryAfter: nil, reason: "short read")
                return
            }

            if allDone {
                finish(.success(used))
            } else {
                pumpPendingChunks()
            }
        }
    }
}
