#if PUBFLOW_TESTING
import Foundation
import Network

/// Test packages only: launched with `-pfModelProxy <host>:<port>`, OpenAI's requests go through that HTTP CONNECT proxy
/// (a Mac's, on the same Wi-Fi), for a test device whose own network does not reach OpenAI. pi on iOS uses
/// URLSession.shared (registered here); the sign-in's own session adds this class to its configuration.
final class ModelProxy: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    nonisolated(unsafe) private static var proxy: (host: String, port: UInt16)?
    private static let hosts: Set<String> = ["api.openai.com", "chatgpt.com", "auth.openai.com"]
    private static let handledKey = "pfModelProxyHandled"
    private var session: URLSession?

    static func installIfAsked() {
        guard let value = UserDefaults.standard.string(forKey: "pfModelProxy"), let colon = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: colon)...]) else { return }
        proxy = (String(value[..<colon]), port)
        URLProtocol.registerClass(ModelProxy.self)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard proxy != nil, let host = request.url?.host, hosts.contains(host) else { return false }
        return URLProtocol.property(forKey: handledKey, in: request) == nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let proxy = Self.proxy, let port = NWEndpoint.Port(rawValue: proxy.port),
              let copy = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: copy)
        // A protocol gets the body as a stream; setting the stream (even to nil) clears the body, so it goes first.
        if copy.httpBody == nil, let stream = copy.httpBodyStream {
            let body = Self.read(stream)
            copy.httpBodyStream = nil
            copy.httpBody = body
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: port))]
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        session.dataTask(with: copy as URLRequest).resume()
    }

    override func stopLoading() { session?.invalidateAndCancel() }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        client?.urlProtocol(self, didLoad: data)
    }

    /// Redirects come back as they are (the sign-in's session does not follow them either).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
        session.finishTasksAndInvalidate()
    }

    private static func read(_ stream: InputStream) -> Data {
        var data = Data()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
#endif
