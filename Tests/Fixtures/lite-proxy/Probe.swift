import AppKit
import Darwin
import Foundation
import Network
import Security
import WebKit

@MainActor
private final class Navigation: NSObject, WKNavigationDelegate {
    let anchor: SecCertificate
    var result: String?
    var errorClass: String?

    init(anchor: SecCertificate) { self.anchor = anchor }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        result = "loaded"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        result = "failed"
        let failure = error as NSError
        errorClass = "\(failure.domain):\(failure.code)"
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        result = "failed"
        let failure = error as NSError
        errorClass = "\(failure.domain):\(failure.code)"
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard ["127.0.0.1", "neantik-lite-fixture.invalid"].contains(space.host),
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, space.host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil)
        else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

@main
struct Probe {
    /// Positive and negative control in the same process that creates WKWebView.
    private static func socketControl(port: UInt16) -> String {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "unavailable" }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return "connected" }
        return errno == EACCES || errno == EPERM ? "blocked" : "unavailable"
    }

    @MainActor
    static func main() async throws {
        let args = CommandLine.arguments
        let anchorData = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        guard let anchor = SecCertificateCreateWithData(nil, anchorData as CFData),
              let proxyPort = NWEndpoint.Port(args[2]),
              let originPort = UInt16(args[3]), let rtcPort = UInt16(args[5])
        else { throw CocoaError(.fileReadCorruptFile) }
        let control = URL(fileURLWithPath: args[4], isDirectory: true)
        if args.dropFirst(6).first == "--parent-sandbox" {
            print("parent-proxy-socket=\(socketControl(port: proxyPort.rawValue))")
            print("parent-origin-socket=\(socketControl(port: originPort))")
        }
        _ = NSApplication.shared

        func makeView(proxied: Bool) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            let store = WKWebsiteDataStore.nonPersistent()
            if proxied {
                var proxy = Network.ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: proxyPort))
                proxy.allowFailover = false
                proxy.excludedDomains = []
                proxy.matchDomains = []
                store.proxyConfigurations = [proxy]
            }
            configuration.websiteDataStore = store
            return WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        }

        func navigate(_ view: WKWebView, _ host: String, _ phase: String) async throws -> Bool {
            let delegate = Navigation(anchor: anchor)
            view.navigationDelegate = delegate
            defer { view.stopLoading(); view.navigationDelegate = nil }
            let url = URL(string: "https://\(host):\(originPort)/\(phase)")!
            view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            let deadline = ContinuousClock.now + .seconds(8)
            while delegate.result == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let loaded = delegate.result == "loaded"
            let ready = loaded ? (try await view.evaluateJavaScript("document.body.textContent === 'owned-https-fixture'")) as? Bool == true : false
            print("\(phase)=\(ready ? "loaded" : delegate.result ?? "timeout")")
            if let errorClass = delegate.errorClass { print("\(phase)-error=\(errorClass)") }
            return ready
        }

        func checkRTC(_ view: WKWebView, phase: String) async throws {
            try Data(phase.utf8).write(to: control.appendingPathComponent("rtc-phase"), options: .atomic)
            let result = try await view.callAsyncJavaScript("""
                if (typeof RTCPeerConnection !== "function") return "unavailable";
                const peer = new RTCPeerConnection({iceServers: [{urls: "stun:127.0.0.1:" + port}]});
                try {
                    peer.createDataChannel("owned-probe");
                    await peer.setLocalDescription(await peer.createOffer());
                    await new Promise(resolve => setTimeout(resolve, 1000));
                    return "gathered";
                } catch {
                    return "failed";
                } finally { peer.close(); }
                """, arguments: ["port": Int(rtcPort)], in: nil, contentWorld: .page)
            print("\(phase)=\(result as? String ?? "unavailable")")
        }

        let direct = makeView(proxied: false)
        let proxy = makeView(proxied: true)
        if try await navigate(direct, "127.0.0.1", "direct-before") {
            try await checkRTC(direct, phase: "rtc-direct")
        }
        if try await navigate(proxy, "neantik-lite-fixture.invalid", "named-proxy") {
            try await checkRTC(proxy, phase: "rtc-proxy")
        }
        _ = try await navigate(proxy, "127.0.0.1", "literal-proxy")
        try Data().write(to: control.appendingPathComponent("proxy-refused"), options: .atomic)
        _ = try await navigate(proxy, "neantik-lite-fixture.invalid", "named-refused")
        _ = try await navigate(proxy, "127.0.0.1", "literal-refused")
        try Data().write(to: control.appendingPathComponent("proxy-disconnect"), options: .atomic)
        let stopAcknowledgment = control.appendingPathComponent("proxy-listener-closed")
        let deadline = ContinuousClock.now + .seconds(4)
        while !FileManager.default.fileExists(atPath: stopAcknowledgment.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard FileManager.default.fileExists(atPath: stopAcknowledgment.path) else {
            throw CocoaError(.fileReadUnknown)
        }
        _ = try await navigate(proxy, "neantik-lite-fixture.invalid", "named-disconnected")
        _ = try await navigate(proxy, "127.0.0.1", "literal-disconnected")
        _ = try await navigate(direct, "127.0.0.1", "direct-after")
    }
}
