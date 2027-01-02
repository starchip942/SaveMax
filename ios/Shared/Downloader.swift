import Foundation

enum Downloader {
    /// Downloads a file to `dest`, trying each of its addresses. `progress` gets (bytes so far, total or 0).
    static func fetch(_ f: RemoteFile, to dest: URL, progress: @escaping (Int64, Int64) -> Void) async throws {
        var lastError: Error = AppError("Download failed")
        for url in f.urls {
            try? FileManager.default.removeItem(at: dest)
            do {
                if f.chunked, let size = f.size {
                    try await chunked(url, f.headers, size, dest, progress)
                } else {
                    let request = Net.request(url, headers: f.headers)
                    let tmp: URL
                    do { tmp = try await FileDownload(progress).run(request) } catch let e as URLError where e.code == .networkConnectionLost {
                        // Happens after the app was in the background; the address itself is still good.
                        tmp = try await FileDownload(progress).run(request)
                    }
                    try FileManager.default.moveItem(at: tmp, to: dest)
                }
                return
            } catch {
                try Task.checkCancellation()
                if StorageFull.isReason(for: error) { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    /// YouTube takes the wanted bytes as part of the address.
    static func piece(of url: URL, from start: Int64, to end: Int64) -> URL {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        // Added as is: rebuilding the query would change characters that YouTube signed.
        c.percentEncodedQuery = (c.percentEncodedQuery.map { $0 + "&" } ?? "") + "range=\(start)-\(end)"
        return c.url ?? url
    }

    private static func chunked(_ url: URL, _ headers: [String: String], _ size: Int64, _ dest: URL,
                                _ progress: @escaping (Int64, Int64) -> Void) async throws {
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dest)
        defer { try? handle.close() }
        let step: Int64 = 10_000_000
        var start: Int64 = 0
        while start < size {
            let end = min(start + step, size) - 1
            let address = piece(of: url, from: start, to: end)
            var attempt = 0
            while true {
                do {
                    let base = start
                    let tmp = try await FileDownload { done, _ in progress(base + done, size) }
                        .run(Net.request(address, headers: headers))
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    let data = try Data(contentsOf: tmp)
                    guard !data.isEmpty else { throw AppError("YouTube sent an empty piece") }
                    guard Int64(data.count) <= end - start + 1 else { throw AppError("YouTube sent the wrong piece") }
                    try handle.write(contentsOf: data)
                    start += Int64(data.count)
                    break
                } catch {
                    attempt += 1
                    if attempt >= 3 || Task.isCancelled || StorageFull.isReason(for: error) { throw error }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }
}

/// One download with progress, using URLSession's file download (no big files in memory).
final class FileDownload: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Int64, Int64) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    private var finished: Result<URL, Error>?
    private let lock = NSLock()

    init(_ onProgress: @escaping (Int64, Int64) -> Void) { self.onProgress = onProgress }

    func run(_ request: URLRequest) async throws -> URL {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.httpShouldSetCookies = false   // so a Cookie header we set ourselves is sent as is
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
                lock.lock()
                let early = finished   // cancelled before it began
                if early == nil { continuation = c }
                lock.unlock()
                if let early { c.resume(with: early) } else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, max(totalBytesExpectedToWrite, 0))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let h = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            result = .failure(AppError("\(h.url?.host ?? "The server") said \(h.statusCode)"))
            return
        }
        if let type = downloadTask.response?.mimeType, type.contains("html") || type.contains("json") {
            result = .failure(AppError("Got a web page instead of the file"))
            return
        }
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: keep)
            result = .success(keep)
        } catch {
            result = .failure(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let r: Result<URL, Error>
        if let error { r = .failure(error) } else { r = result ?? .failure(AppError("Download failed")) }
        lock.lock()
        let waiting = continuation
        continuation = nil
        finished = r
        lock.unlock()
        waiting?.resume(with: r)
    }
}
