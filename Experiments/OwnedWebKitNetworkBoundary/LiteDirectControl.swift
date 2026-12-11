import AppKit
import WebKit
import Network
@main struct DNSControl {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        guard [4, 5].contains(CommandLine.arguments.count),
              let port = Int(CommandLine.arguments[1]), (1024...65535).contains(port),
              let stun = Int(CommandLine.arguments[2]), (1024...65535).contains(stun),
              UUID(uuidString: CommandLine.arguments[3]) != nil else { return }
        let address = ProcessInfo.processInfo.environment["NEANTIK_QA_STUN_BIND"] ?? "127.0.0.1"
        guard IPv4Address(address) != nil else { return }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 200), configuration: cfg)
        var window: NSWindow?
        if ProcessInfo.processInfo.environment["NEANTIK_QA_GUEST_WINDOW"] == "1" {
            window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window?.contentView = view
            window?.orderFront(nil)
        }
        defer { window?.orderOut(nil) }
        view.loadHTMLString("""
            <body><script>
            document.body.appendChild(Object.assign(document.createElement('img'),
                {src:'https://127.0.0.1:\(port)/control'}));
            const peer = new RTCPeerConnection({iceServers:[{urls:'stun:\(address):\(stun)'}]});
            window.controlPeer = peer;
            peer.createDataChannel('control');
            peer.createOffer().then(offer => peer.setLocalDescription(offer)).catch(() => {});
            </script></body>
            """, baseURL: URL(string: "https://localhost/"))
        try await Task.sleep(for: .seconds(6))
        let host = CommandLine.arguments[3].lowercased()+".local"
        view.load(URLRequest(url: URL(string:"https://"+host+":"+String(port)+"/")!))
        try await Task.sleep(for:.seconds(5))
        if CommandLine.arguments.count == 5 && CommandLine.arguments[4] == "--unicast" {
            let ordinary = CommandLine.arguments[3].lowercased() + ".neantik-qa.test"
            view.load(URLRequest(url: URL(string: "https://" + ordinary + ":" + String(port) + "/")!))
            try await Task.sleep(for: .seconds(4))
        }
        view.stopLoading()
    }
}
