import AppKit
import Foundation
import Network
import Security
import WebKit

@MainActor
private final class Navigation: NSObject, WKNavigationDelegate {
    let anchor: SecCertificate
    var result: String?

    init(anchor: SecCertificate) { self.anchor = anchor }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        result = "loaded"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        result = "failed"
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        result = "failed"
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
    @MainActor
    static func main() async throws {
        let args = CommandLine.arguments
        let anchorData = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        guard let anchor = SecCertificateCreateWithData(nil, anchorData as CFData),
              let proxyPort = NWEndpoint.Port(args[2]),
              let originPort = UInt16(args[3]), let rtcPort = UInt16(args[5])
        else { throw CocoaError(.fileReadCorruptFile) }
        let control = URL(fileURLWithPath: args[4], isDirectory: true)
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
