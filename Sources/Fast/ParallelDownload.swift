import AppKit
import Darwin
import Foundation
import os
import WebKit

/// Multi-connection segmented HTTP downloader that works identically for
/// both WebKit and Chromium tabs.
///
/// Integrity guarantees:
/// - Captures `ETag` (or `Last-Modified`) from Chunk 0 and sends `If-Range`
///   on every subsequent chunk so a file modified mid-download is caught.
/// - Verifies `Content-Range` matches the exact requested byte range.
/// - Verifies every chunk writes strictly `end - start + 1` bytes to its
///   disjoint offset via `pwrite` before publishing.
/// - Adapts concurrency down (`6 -> 4 -> 2 -> 1`) on `429`/`503` rate limits
///   instead of immediately aborting or dropping to 1x.
@MainActor
final class ParallelDownload: PageDownload {
    nonisolated private static let log = Logger(subsystem: "yab", category: "ParallelDownload")

    /// Minimum file size to attempt parallel segmented downloading (5 MB).
    nonisolated static let minimumBytes: Int64 = 5 * 1024 * 1024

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

    private let url: URL
    private let response: HTTPURLResponse
    private let suggestedFilename: String
    private let totalBytes: Int64
    private let targetConnections: Int
    private var worker: Worker?
    private var terminal = false
    private var canceled = false
    private let startedAt = CFAbsoluteTimeGetCurrent()

    init(upgrading source: any PageDownload, response: HTTPURLResponse, suggestedFilename: String) {
        let resolvedURL = response.url ?? source.originalRequest?.url ?? URL(string: "about:blank")!
        self.url = resolvedURL
        self.response = response
        self.suggestedFilename = suggestedFilename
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
    }

    private init(restarting old: ParallelDownload) {
        self.url = old.url
        self.response = old.response
        self.suggestedFilename = old.suggestedFilename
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
    }

    /// Starts downloading directly into an already-prepared staging file.
    func start(to staging: URL) {
        guard worker == nil, !terminal, !canceled else { return }
        progress.fileURL = staging
        Task { [weak self] in
            guard let self, !self.canceled, !self.terminal else { return }
            let headers = await self.buildHeaders()
            guard !self.canceled, !self.terminal else { return }
            self.launchWorker(to: staging, headers: headers)
        }
    }

    private func startFresh() {
        guard worker == nil, !terminal, !canceled else { return }
        Task { [weak self] in
            guard let self, !self.canceled, !self.terminal, let events = self.downloadEvents else { return }
            let file: URL? = await withCheckedContinuation { done in
                events.download(self, decideDestinationUsing: self.response, suggestedFilename: self.suggestedFilename) {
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

    private func launchWorker(to staging: URL, headers: [String: String]) {
        Self.log.notice("Starting parallel download (\(self.targetConnections)x) for \(self.suggestedFilename, privacy: .public) (\(self.totalBytes) bytes)")
        let worker = Worker(
            url: url,
            filename: suggestedFilename,
            staging: staging,
            totalBytes: totalBytes,
            connections: targetConnections,
            headers: headers,
            onProgress: { [weak self] completed, activeConnections, segments in
                Task { @MainActor [weak self] in
                    guard let self, !self.terminal else { return }
                    self.parallelConnections = activeConnections
                    self.downloadSegments = segments
                    self.progress.completedUnitCount = completed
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
        worker.start()
    }

    private func fail(_ error: Error) {
        guard !terminal else { return }
        terminal = true
        worker?.cancel()
        worker = nil
        downloadEvents?.download(self, didFailWithError: error, resumeData: nil)
    }

    func cancelDownload(_ done: @escaping @MainActor (Data?) -> Void) {
        canceled = true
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

// MARK: - Segmented URLSession Worker

private extension ParallelDownload {
    final class Worker: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private struct Chunk {
            let index: Int
            let start: Int64
            let end: Int64 // inclusive
            var written: Int64 = 0
            var expectedLength: Int64 { end - start + 1 }
            var completed: Bool { written == expectedLength }
        }

        private let url: URL
        private let filename: String
        private let staging: URL
        private let totalBytes: Int64
        private let targetConnections: Int
        private let headers: [String: String]
        private let onProgress: @Sendable (Int64, Int, [DownloadSegment]) -> Void
        private let onComplete: @Sendable (Result<Int, Error>) -> Void

        private let lock = NSLock()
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
        private var tasks: [Int: URLSessionDataTask] = [:]
        private var ifRangeValidator: String?
        private var maxConcurrency: Int
        private var totalWritten: Int64 = 0
        private var usedConnections: Int = 1
        private var finished = false
        private var fallbackSingleStream = false
        private var lastProgressReport: CFAbsoluteTime = 0
        private var lastStepDown: CFAbsoluteTime = 0

        init(url: URL, filename: String, staging: URL, totalBytes: Int64, connections: Int, headers: [String: String],
             onProgress: @escaping @Sendable (Int64, Int, [DownloadSegment]) -> Void,
             onComplete: @escaping @Sendable (Result<Int, Error>) -> Void) {
            self.url = url
            self.filename = filename
            self.staging = staging
            self.totalBytes = totalBytes
            self.targetConnections = max(1, connections)
            self.maxConcurrency = max(1, connections)
            self.headers = headers
            self.onProgress = onProgress
            self.onComplete = onComplete
            super.init()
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
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 0
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil

            let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)

            let chunkSize = totalBytes / Int64(targetConnections)
            var built: [Chunk] = []
            for i in 0..<targetConnections {
                let start = Int64(i) * chunkSize
                let end = (i == targetConnections - 1) ? (totalBytes - 1) : (start + chunkSize - 1)
                built.append(Chunk(index: i, start: start, end: end))
            }

            lock.lock()
            self.fd = opened
            self.session = session
            self.allChunks = built
            self.pendingIndices = Array(1..<targetConnections)
            lock.unlock()

            // Probe with Chunk 0 first; fan out remaining chunks once 206 arrives.
            launchChunk(index: 0, rangeHeader: true)
        }

        func cancel() {
            finish(.failure(URLError(.cancelled)))
        }

        private func launchChunk(index: Int, rangeHeader: Bool) {
            lock.lock()
            guard !finished, let session, index < allChunks.count else { lock.unlock(); return }
            let chunk = allChunks[index]
            let validator = ifRangeValidator
            lock.unlock()

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            if rangeHeader {
                let resumeStart = chunk.start + chunk.written
                request.setValue("bytes=\(resumeStart)-\(chunk.end)", forHTTPHeaderField: "Range")
                if let validator {
                    request.setValue(validator, forHTTPHeaderField: "If-Range")
                }
            }

            lock.lock()
            guard !finished else { lock.unlock(); return }
            let task = session.dataTask(with: request)
            taskToChunkIndex[task.taskIdentifier] = index
            tasks[task.taskIdentifier] = task
            lock.unlock()
            task.resume()
        }

        private func pumpPendingChunks() {
            var toLaunch: [Int] = []
            lock.lock()
            while !finished, tasks.count < maxConcurrency, !pendingIndices.isEmpty {
                toLaunch.append(pendingIndices.removeFirst())
            }
            usedConnections = max(usedConnections, tasks.count + toLaunch.count)
            lock.unlock()

            for (offset, index) in toLaunch.enumerated() {
                if offset == 0 {
                    launchChunk(index: index, rangeHeader: true)
                } else {
                    let delay = Double(offset) * 0.1
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.launchChunk(index: index, rangeHeader: true)
                    }
                }
            }
        }

        private func stepDownConcurrencyAndRequeue(chunkIndex: Int) {
            let now = CFAbsoluteTimeGetCurrent()
            var didStepDown = false
            var cap = 1
            lock.lock()
            guard !finished else { lock.unlock(); return }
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
            pendingIndices.insert(chunkIndex, at: 0)
            cap = maxConcurrency
            lock.unlock()

            if didStepDown {
                ParallelDownload.log.notice("Rate limited on \(self.filename, privacy: .public); stepping down to \(cap)x")
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.pumpPendingChunks()
            }
        }

        private func startFallbackSingleStream() {
            ParallelDownload.log.notice("Falling back to single-stream for \(self.filename, privacy: .public)")
            lock.lock()
            guard !finished else { lock.unlock(); return }
            fallbackSingleStream = true
            maxConcurrency = 1
            usedConnections = 1
            totalWritten = 0
            allChunks = [Chunk(index: 0, start: 0, end: totalBytes - 1)]
            pendingIndices.removeAll()
            taskToChunkIndex.removeAll()
            let existing = Array(tasks.values)
            tasks.removeAll()
            lock.unlock()

            for task in existing { task.cancel() }
            launchChunk(index: 0, rangeHeader: false)
        }

        private func snapshotSegmentsLocked() -> [DownloadSegment] {
            guard totalBytes > 0 else { return [] }
            let total = Double(totalBytes)
            return allChunks.map { c in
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
            let fdToClose = fd
            fd = -1
            let sessionToStop = session
            session = nil
            tasks.removeAll()
            taskToChunkIndex.removeAll()
            pendingIndices.removeAll()
            lock.unlock()

            sessionToStop?.invalidateAndCancel()
            if fdToClose >= 0 { close(fdToClose) }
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
            let chunkIndex = taskToChunkIndex[dataTask.taskIdentifier]
            let isFallback = fallbackSingleStream
            let chunk = chunkIndex.flatMap { $0 < allChunks.count ? allChunks[$0] : nil }
            lock.unlock()

            guard !isFinished, let chunkIndex, let chunk else {
                completionHandler(.cancel)
                return
            }

            if isFallback {
                guard (200..<300).contains(http.statusCode) else {
                    completionHandler(.cancel)
                    finish(.failure(DownloadRequest.failure(http) ?? URLError(.badServerResponse)))
                    return
                }
                completionHandler(.allow)
                return
            }

            let expectedStart = chunk.start + chunk.written

            if chunkIndex == 0 {
                if http.statusCode == 206 {
                    guard contentRangeMatches(http.value(forHTTPHeaderField: "Content-Range"),
                                              expectedStart: expectedStart, expectedEnd: chunk.end) else {
                        completionHandler(.cancel)
                        startFallbackSingleStream()
                        return
                    }
                    // Capture ETag (or Last-Modified) for If-Range integrity on remaining chunks.
                    let validator = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "Last-Modified")
                    lock.lock()
                    if ifRangeValidator == nil { ifRangeValidator = validator }
                    lock.unlock()
                    completionHandler(.allow)
                    pumpPendingChunks()
                } else if http.statusCode == 200 {
                    ParallelDownload.log.notice("Server returned 200 instead of 206; continuing single-stream for \(self.filename, privacy: .public)")
                    lock.lock()
                    fallbackSingleStream = true
                    maxConcurrency = 1
                    usedConnections = 1
                    allChunks = [Chunk(index: 0, start: 0, end: totalBytes - 1)]
                    pendingIndices.removeAll()
                    lock.unlock()
                    completionHandler(.allow)
                } else {
                    completionHandler(.cancel)
                    startFallbackSingleStream()
                }
                return
            }

            // Rate limit on secondary chunk: step down concurrency instead of failing.
            if http.statusCode == 429 || http.statusCode == 503 {
                completionHandler(.cancel)
                lock.lock()
                tasks.removeValue(forKey: dataTask.taskIdentifier)
                taskToChunkIndex.removeValue(forKey: dataTask.taskIdentifier)
                lock.unlock()
                stepDownConcurrencyAndRequeue(chunkIndex: chunkIndex)
                return
            }

            guard http.statusCode == 206,
                  contentRangeMatches(http.value(forHTTPHeaderField: "Content-Range"),
                                      expectedStart: expectedStart, expectedEnd: chunk.end) else {
                // If-Range mismatch (file changed on server) or invalid range -> clean single-stream fallback.
                completionHandler(.cancel)
                startFallbackSingleStream()
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            lock.lock()
            guard !finished, fd >= 0, let chunkIndex = taskToChunkIndex[dataTask.taskIdentifier],
                  chunkIndex < allChunks.count else {
                lock.unlock()
                return
            }
            let chunk = allChunks[chunkIndex]
            let writeFD = fd
            let offset = chunk.start + chunk.written
            let maxAllowed = chunk.expectedLength - chunk.written
            lock.unlock()

            // Guard against a server sending more bytes than the chunk's exact range.
            guard Int64(data.count) <= maxAllowed else {
                finish(.failure(URLError(.badServerResponse)))
                return
            }

            let writeError: Error? = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                var remaining = rawBuffer.count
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
                finish(.failure(writeError))
                return
            }

            lock.lock()
            guard !finished, chunkIndex < allChunks.count else { lock.unlock(); return }
            allChunks[chunkIndex].written += Int64(data.count)
            totalWritten += Int64(data.count)
            let written = totalWritten
            let active = fallbackSingleStream ? 1 : maxConcurrency
            let now = CFAbsoluteTimeGetCurrent()
            let shouldReport = (now - lastProgressReport >= 0.05) || (written >= totalBytes)
            let segments = shouldReport ? snapshotSegmentsLocked() : []
            if shouldReport { lastProgressReport = now }
            lock.unlock()

            if shouldReport {
                onProgress(min(written, totalBytes), active, segments)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let isFinished = finished
            let chunkIndex = taskToChunkIndex.removeValue(forKey: task.taskIdentifier)
            let wasTracked = tasks.removeValue(forKey: task.taskIdentifier) != nil
            let allDone = allChunks.allSatisfy(\.completed) && pendingIndices.isEmpty && tasks.isEmpty
            let used = usedConnections
            lock.unlock()

            guard !isFinished, wasTracked else { return }

            if let error {
                if (error as NSError).code == NSURLErrorCancelled { return }
                finish(.failure(error))
                return
            }

            // Strict integrity check: the chunk must have written its exact byte count.
            if let chunkIndex {
                lock.lock()
                let chunkDone = chunkIndex < allChunks.count && allChunks[chunkIndex].completed
                lock.unlock()
                if !chunkDone {
                    finish(.failure(URLError(.networkConnectionLost)))
                    return
                }
            }

            if allDone {
                finish(.success(used))
            } else {
                pumpPendingChunks()
            }
        }
    }
}
