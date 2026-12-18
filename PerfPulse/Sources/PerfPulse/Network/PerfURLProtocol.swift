import Foundation

enum NetworkMonitor {
    private static var swizzled = false

    static func install() {
        PerfFlags.networkActive = true
        URLProtocol.registerClass(PerfURLProtocol.self)   // covers URLSession.shared
        swizzleSessionConfiguration()                      // covers sessions made with custom configs
    }

    static func uninstall() {
        PerfFlags.networkActive = false                    // canInit now returns false
        URLProtocol.unregisterClass(PerfURLProtocol.self)
    }

    /// `URLSession(configuration:)` ignores registerClass, so inject our protocol into
    /// `URLSessionConfiguration.protocolClasses` for configs created after start().
    private static func swizzleSessionConfiguration() {
        guard !swizzled else { return }
        swizzled = true
        let sel = NSSelectorFromString("protocolClasses")
        for config in [URLSessionConfiguration.default, URLSessionConfiguration.ephemeral] {
            guard let cls = object_getClass(config),
                  let method = class_getInstanceMethod(cls, sel) else { continue }
            typealias Getter = @convention(c) (AnyObject, Selector) -> [AnyClass]?
            let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            let block: @convention(block) (AnyObject) -> [AnyClass]? = { obj in
                var list = original(obj, sel) ?? []
                if !list.contains(where: { $0 == PerfURLProtocol.self }) { list.insert(PerfURLProtocol.self, at: 0) }
                return list
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }

    static func record(task: URLSessionTask, metrics: URLSessionTaskMetrics) {
        guard let req = task.originalRequest ?? task.currentRequest, let url = req.url else { return }
        let http = task.response as? HTTPURLResponse
        let last = metrics.transactionMetrics.last
        PerfStore.shared.addRecord(NetworkRecord(
            startedAt: metrics.taskInterval.start,
            method: req.httpMethod ?? "GET",
            url: url.absoluteString,
            host: url.host ?? "",
            statusCode: http?.statusCode,
            duration: metrics.taskInterval.duration,
            ttfb: ttfb(last),
            bytesIn: task.countOfBytesReceived,
            bytesOut: task.countOfBytesSent,
            error: task.error?.localizedDescription,
            inBackground: LifecycleMonitor.shared.isBackground))
    }

    fileprivate static func ttfb(_ m: URLSessionTaskTransactionMetrics?) -> TimeInterval? {
        guard let m = m, let start = m.requestStartDate ?? m.fetchStartDate, let end = m.responseStartDate else { return nil }
        return end.timeIntervalSince(start)
    }
}

/// Transparent proxy: re-issues each request on an internal session and measures it.
/// Caveat: caching is bypassed for captured requests, and the app's own URLSessionDelegate
/// (e.g. certificate pinning) is not consulted. Disable `captureNetwork` if you rely on either.
final class PerfURLProtocol: URLProtocol, URLSessionDataDelegate {
    private static let handledKey = "PerfPulse.handled"

    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var startedAt = Date()
    private var bytesIn: Int64 = 0
    private var http: HTTPURLResponse?
    private var metrics: URLSessionTaskMetrics?

    override class func canInit(with request: URLRequest) -> Bool {
        guard PerfFlags.networkActive else { return false }
        guard URLProtocol.property(forKey: handledKey, in: request) == nil else { return false }
        guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        if let host = url.host, PerfFlags.ignoredHosts.contains(host) { return false }
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let marked = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: marked)

        let config = URLSessionConfiguration.default
        config.protocolClasses = (config.protocolClasses ?? []).filter { $0 != PerfURLProtocol.self }
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session = s
        startedAt = Date()
        dataTask = s.dataTask(with: marked as URLRequest)
        dataTask?.resume()
    }

    override func stopLoading() {
        dataTask?.cancel()
        session?.invalidateAndCancel()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        http = response as? HTTPURLResponse
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bytesIn += Int64(data.count)
        client?.urlProtocol(self, didLoad: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request) // follow internally
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        self.metrics = metrics
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let duration = metrics?.taskInterval.duration ?? Date().timeIntervalSince(startedAt)
        let url = request.url
        PerfStore.shared.addRecord(NetworkRecord(
            startedAt: startedAt,
            method: request.httpMethod ?? "GET",
            url: url?.absoluteString ?? "",
            host: url?.host ?? "",
            statusCode: http?.statusCode,
            duration: duration,
            ttfb: NetworkMonitor.ttfb(metrics?.transactionMetrics.last),
            bytesIn: bytesIn,
            bytesOut: Int64(request.httpBody?.count ?? Int(task.countOfBytesSent)),
            error: error?.localizedDescription,
            inBackground: LifecycleMonitor.shared.isBackground))

        let slow = PerfPulse.shared.configuration.slowRequestSeconds
        if duration > slow {
            PerfStore.shared.addEvent(PerfEvent(
                title: String(format: "🐢 Slow API: %.1f s", duration),
                detail: "\(request.httpMethod ?? "GET") \(url?.path ?? "")", severity: .warning))
        }

        if let error = error, (error as NSError).code != NSURLErrorCancelled {
            client?.urlProtocol(self, didFailWithError: error)
        } else if error == nil {
            client?.urlProtocolDidFinishLoading(self)
        }
        session.finishTasksAndInvalidate()
    }
}
