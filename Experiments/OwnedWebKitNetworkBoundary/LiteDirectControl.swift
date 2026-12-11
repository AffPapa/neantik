import AppKit
import WebKit
@main struct DNSControl {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        guard CommandLine.arguments.count == 4,
              let port = Int(CommandLine.arguments[1]), (1024...65535).contains(port),
              let stun = Int(CommandLine.arguments[2]), (1024...65535).contains(stun),
              UUID(uuidString: CommandLine.arguments[3]) != nil else { return }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.loadHTMLString("<body>qa</body>", baseURL: URL(string:"https://localhost/"))
        try await Task.sleep(for: .seconds(1))
        _ = try await view.callAsyncJavaScript("""
            const p = new RTCPeerConnection({iceServers:[{urls:'stun:127.0.0.1:'+s}]});
            p.createDataChannel('control'); await p.setLocalDescription(await p.createOffer());
            document.body.appendChild(Object.assign(document.createElement('img'), {src:'https://127.0.0.1:'+port+'/control'}));
            setTimeout(()=>p.close(),2500); return true;
            """, arguments:["s":stun,"port":port], in:nil, contentWorld:.page)
        try await Task.sleep(for:.seconds(3))
        let host = CommandLine.arguments[3].lowercased()+".local"
        view.load(URLRequest(url: URL(string:"https://"+host+":"+String(port)+"/")!))
        try await Task.sleep(for:.seconds(5))
        view.stopLoading()
    }
}
