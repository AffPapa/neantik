import AppKit
import Combine
import Darwin
import Foundation
#if NEANTIK_WEBKIT_PROXY_QUALIFICATION
import ImageIO
import Metal
import QuartzCore

@MainActor
class WebKitQAPreviewPointerView: NSView {
    private var onClick: ((ProxyRelayPrivatePipe.PreviewClick) -> Void)?
    private var pressed = false

    var clickRect: NSRect { bounds }

    func armClick(_ action: ((ProxyRelayPrivatePipe.PreviewClick) -> Void)?) {
        onClick = action
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressed = onClick != nil && event.clickCount == 1 &&
            WebKitFrameTransport.PreviewGeometry.normalized(point, in: clickRect) != nil
    }

    override func mouseDragged(with event: NSEvent) { pressed = false }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        let point = convert(event.locationInWindow, from: nil)
        guard pressed, let onClick, let window, window.isKeyWindow, window.screen != nil,
              let primary = NSScreen.screens.first,
              let normalized = WebKitFrameTransport.PreviewGeometry.normalized(point, in: clickRect) else { return }
        let global = WebKitFrameTransport.PreviewGeometry.globalTopLeft(
            window.convertPoint(toScreen: event.locationInWindow), primaryDisplayTop: primary.frame.maxY)
        let click = ProxyRelayPrivatePipe.PreviewClick(
            x: normalized.x, y: normalized.y, screenX: global.x, screenY: global.y
        )
        guard click.isValid else { return }
        self.onClick = nil
        onClick(click)
    }
}

@MainActor
private final class WebKitQAPreviewImage: WebKitQAPreviewPointerView {
    private var image: NSImage

    init(image: NSImage, onClick: ((ProxyRelayPrivatePipe.PreviewClick) -> Void)?) {
        self.image = image
        super.init(frame: .zero)
        armClick(onClick)
    }

    required init?(coder: NSCoder) { nil }

    override var clickRect: NSRect {
        WebKitFrameTransport.PreviewGeometry.fit(image.size, inside: bounds)
    }

    func updateImage(_ image: NSImage) {
        self.image = image
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: clickRect, from: .zero, operation: .sourceOver, fraction: 1)
    }

}

@MainActor
final class WebKitQAMetalView: WebKitQAPreviewPointerView {
    private let drawableLayer: CAMetalLayer
    private let contentSize: CGSize

    init(frame: NSRect, drawableLayer: CAMetalLayer, contentSize: CGSize) {
        self.drawableLayer = drawableLayer
        self.contentSize = contentSize
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        // CARenderer supplies the shared Metal frame with its vertical axis
        // reversed. Correct it at presentation and keep input in view space.
        drawableLayer.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
        layer?.addSublayer(drawableLayer)
        updateDrawableFrame()
    }

    required init?(coder: NSCoder) { nil }

    override var clickRect: NSRect {
        WebKitFrameTransport.PreviewGeometry.fit(contentSize, inside: bounds)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        updateDrawableFrame()
    }

    private func updateDrawableFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Keep drawableSize and the shared allocation fixed while the AppKit
        // presentation changes size. Input uses this same fitted rectangle.
        let rect = clickRect
        drawableLayer.bounds = CGRect(origin: .zero, size: rect.size)
        drawableLayer.position = CGPoint(x: rect.midX, y: rect.midY)
        CATransaction.commit()
    }
}

@MainActor
private final class WebKitQAMetalSample {
    private var color: WebKitFrameTransport.ClickPixels.Color?
    private var sampled = false
    private var presented = false
    private var deliver: ((WebKitFrameTransport.ClickPixels.Color?) -> Void)?

    init(deliver: @escaping (WebKitFrameTransport.ClickPixels.Color?) -> Void) {
        self.deliver = deliver
    }

    func didSample(_ bgra: UInt32) {
        color = .init(bgra: bgra)
        sampled = true
        finish()
    }

    func didPresent() {
        presented = true
        finish()
    }

    private func finish() {
        guard sampled, presented, let deliver else { return }
        self.deliver = nil
        deliver(color)
    }
}

@MainActor
private final class WebKitQAPreviewWindow: NSObject, NSWindowDelegate {
    let generation: UUID
    private let window: NSWindow
    private var onClose: (() -> Void)?
    private var stopFrames: (() -> Void)?
    var metalClickPixels = WebKitFrameTransport.ClickPixels()
    var recordedFirstPresentation = false

    init?(png: Data, generation: UUID, onClick: ((ProxyRelayPrivatePipe.PreviewClick) -> Void)?,
          onClose: @escaping () -> Void) {
        guard let image = Self.previewImage(png) else { return nil }

        self.generation = generation
        self.onClose = onClose
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 442),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "WebKit · первый кадр QA"
        window.contentView = WebKitQAPreviewImage(image: image, onClick: onClick)
    }

    init(generation: UUID, metalLayer: CAMetalLayer, contentSize: CGSize, stopFrames: @escaping () -> Void,
         onClose: @escaping () -> Void) {
        self.generation = generation
        self.onClose = onClose
        self.stopFrames = stopFrames
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 442),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        let view = WebKitQAMetalView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size),
                                     drawableLayer: metalLayer, contentSize: contentSize)
        window.contentMinSize = NSSize(width: 320, height: 220)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "WebKit · Metal QA"
        window.contentView = view
    }

    private static func previewImage(_ png: Data) -> NSImage? {
        guard png.count <= ProxyRelayPrivatePipe.maximumPreviewBytes,
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int, (1...1280).contains(width),
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int, (1...960).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    func armMetalClick(_ action: @escaping (ProxyRelayPrivatePipe.PreviewClick) -> Void) {
        (window.contentView as? WebKitQAPreviewPointerView)?.armClick(action)
        window.makeKeyAndOrderFront(nil)
    }

    func updateImage(_ png: Data) {
        guard let view = window.contentView as? WebKitQAPreviewImage,
              let image = Self.previewImage(png) else { return }
        view.updateImage(image)
    }

    func show() -> Bool {
        window.center()
        window.orderFront(nil)
        return window.isVisible
    }

    func dismiss() {
        guard onClose != nil else { return }
        onClose = nil
        stopFrames?()
        stopFrames = nil
        window.delegate = nil
        window.contentView = nil
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        let close = onClose
        onClose = nil
        stopFrames?()
        stopFrames = nil
        window.delegate = nil
        window.contentView = nil
        close?()
    }
}
#endif

/// Private QA only: retain the child's closed-vocabulary image count after a
/// failed launch. The normal alert stays human-readable and never exposes
/// paths, profile data, or arbitrary stderr.
enum WebKitQAImageFailureReceipt {
    static func matchesFixtureRoot(_ root: URL, fixture: String) -> Bool {
        let expected = URL(fileURLWithPath: fixture, isDirectory: true)
        return root.standardizedFileURL.path == expected.standardizedFileURL.path &&
            root.resolvingSymlinksInPath().standardizedFileURL.path ==
                expected.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func code(from error: Error) -> String? {
        guard let failure = error as? WebKitHostClient.Failure,
              case let .childRefusedStartup(code, _) = failure,
              code.range(of: "^runtime-ambiguousImages-owned[0-9]-system[0-9]-other[0-9](-entry[0-9]-appkit[0-9])?$",
                         options: .regularExpression) != nil else { return nil }
        return code
    }

    static func record(_ error: Error, root: URL, bundle: Bundle = .main) {
        guard let code = code(from: error) else { return }
        write(code + "\n", name: "webkit-image-failure-qa.txt", root: root, bundle: bundle)
    }

    /// Dev-only failure and last stage. Both tokens come from the parent's
    /// closed vocabulary; no child stderr, profile paths, or URLs are saved.
    static func recordStartup(_ error: Error, root: URL, bundle: Bundle = .main) {
        guard let failure = error as? WebKitHostClient.Failure,
              case let .childRefusedStartup(code, stage) = failure,
              WebKitStartupDiagnosticCapture.Tokens.isSafeFailureCode(code) else { return }
        let safeStage = stage.flatMap {
            WebKitStartupDiagnosticCapture.Tokens.stages.contains($0) ? $0 : nil
        } ?? "unknown"
        write("failure=\(code) stage=\(safeStage)\n",
              name: "webkit-startup-failure-qa.txt", root: root, bundle: bundle)
    }

    static func recordCloseStage(_ stage: String?, root: URL, bundle: Bundle = .main) {
        let safe = stage.flatMap {
            WebKitStartupDiagnosticCapture.Tokens.stages.contains($0) ? $0 : nil
        } ?? "unknown"
        write("stage=\(safe)\n", name: "webkit-close-failure-qa.txt",
              root: root, bundle: bundle)
    }

    static func recordNavigationStage(_ stage: String?, profileID: UUID,
                                      root: URL, bundle: Bundle = .main) {
        let safe = stage.flatMap {
            WebKitStartupDiagnosticCapture.Tokens.isSafeQANavigationStage($0) ? $0 : nil
        } ?? "unknown"
        write("stage=\(safe)\n", name: "webkit-nav-stage-\(profileID.uuidString)-qa.txt",
              root: root, bundle: bundle)
    }

    static func recordWindowStage(_ stage: String?, profileID: UUID,
                                  root: URL, bundle: Bundle = .main) {
        let safe = stage.flatMap {
            WebKitStartupDiagnosticCapture.Tokens.isSafeQAWindowStage($0) ? $0 : nil
        } ?? "unknown"
        write("stage=\(safe)\n", name: "webkit-window-stage-\(profileID.uuidString)-qa.txt",
              root: root, bundle: bundle)
    }

    #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
    static func recordPreviewVisible(profileID: UUID, generation: UUID, root: URL) {
        write("stage=qa-preview-visible generation=\(generation.uuidString)\n",
              name: "webkit-preview-\(profileID.uuidString)-qa.txt", root: root, bundle: .main)
    }
    enum MetalCheckpoint: String {
        case inputReady, inputUnavailable, commandCompleted, commandFailed
        case firstCallbackSkipped, secondCallbackSkipped, firstPresented
        case inputArmed, clickSent, clickSendFailed
    }

    static func recordMetalCheckpoint(_ checkpoint: MetalCheckpoint, profileID: UUID,
                                      generation: UUID, sequence: UInt64, root: URL) {
        write("stage=\(checkpoint.rawValue) generation=\(generation.uuidString) sequence=\(sequence)\n",
              name: "webkit-metal-\(checkpoint.rawValue)-\(profileID.uuidString)-\(generation.uuidString)-qa.txt",
              root: root, bundle: .main)
    }

    static func recordMetalFramePresented(profileID: UUID, generation: UUID, sequence: UInt64, root: URL) {
        guard sequence == 1 || sequence == 2 else { return }
        write("stage=qa-metal-frame-presented generation=\(generation.uuidString) sequence=\(sequence)\n",
              name: "webkit-metal-frame-\(sequence)-\(profileID.uuidString)-qa.txt", root: root, bundle: .main)
    }
    static func recordMetalClickPixels(profileID: UUID, generation: UUID, baseline: UInt64,
                                       changed: UInt64, root: URL) {
        write("stage=qa-metal-click-pixels generation=\(generation.uuidString) red=\(baseline) green=\(changed)\n",
              name: "webkit-metal-click-\(profileID.uuidString)-qa.txt", root: root, bundle: .main)
    }
    #endif

    static func recordTLSStage(_ stage: String?, profileID: UUID,
                               root: URL, bundle: Bundle = .main) {
        let safe = stage.flatMap {
            WebKitStartupDiagnosticCapture.Tokens.isSafeQATLSStage($0) ? $0 : nil
        } ?? "unknown"
        write("stage=\(safe)\n", name: "webkit-tls-stage-\(profileID.uuidString)-qa.txt",
              root: root, bundle: bundle)
    }

    #if NEANTIK_WEBKIT_PROXY_QUALIFICATION || NEANTIK_WEBKIT_PROXY_DIAGNOSTIC
    static func recordBrokerCounters(_ counters: WebKitLoopbackBroker.QACounters,
                                     profileID: UUID, root: URL,
                                     bundle: Bundle = .main) {
        let values = [counters.inbound, counters.loopback, counters.connectMethods,
                      counters.httpMethods, counters.otherMethods, counters.parsed,
                      counters.parseMalformed, counters.parseLimit, counters.parseIncomplete,
                      counters.parseRejectHeaderEncoding, counters.parseRejectRequestLine,
                      counters.parseRejectRequestTargetSeparator, counters.parseRejectRequestTargetPort,
                      counters.parseRejectRequestTargetHost, counters.parseRejectHeaderSyntax,
                      counters.parseRejectHeaderPolicy, counters.parseRejectHostAuthority,
                      counters.authorized, counters.bound]
        guard values.allSatisfy({ (0...999_999).contains($0) }) else { return }
        let line = "inbound=\(counters.inbound) loopback=\(counters.loopback) " +
            "connectMethods=\(counters.connectMethods) httpMethods=\(counters.httpMethods) " +
            "otherMethods=\(counters.otherMethods) " +
            "parsed=\(counters.parsed) parseMalformed=\(counters.parseMalformed) " +
            "parseLimit=\(counters.parseLimit) parseIncomplete=\(counters.parseIncomplete) " +
            "parseRejectHeaderEncoding=\(counters.parseRejectHeaderEncoding) " +
            "parseRejectRequestLine=\(counters.parseRejectRequestLine) " +
            "parseRejectRequestTargetSeparator=\(counters.parseRejectRequestTargetSeparator) " +
            "parseRejectRequestTargetPort=\(counters.parseRejectRequestTargetPort) " +
            "parseRejectRequestTargetHost=\(counters.parseRejectRequestTargetHost) " +
            "parseRejectHeaderSyntax=\(counters.parseRejectHeaderSyntax) " +
            "parseRejectHeaderPolicy=\(counters.parseRejectHeaderPolicy) " +
            "parseRejectHostAuthority=\(counters.parseRejectHostAuthority) " +
            "authorized=\(counters.authorized) bound=\(counters.bound)\n"
        write(line, name: "webkit-broker-counts-\(profileID.uuidString)-qa.txt",
              root: root, bundle: bundle)
    }
    #endif

    #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
    static func recordNetworkOwner(_ lease: WebKitNetworkProcessCodeIdentity.Lease,
                                   root: URL) {
        guard let owner = lease.qualificationOwner else { return }
        let session = lease.session
        let fields: [String: Any] = [
            "profileID": session.profileID.uuidString,
            "generation": session.generation.uuidString,
            "pid": owner.pid,
            "startSeconds": owner.startedAtSeconds,
            "startMicroseconds": owner.startedAtMicroseconds
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let line = String(data: bytes, encoding: .utf8) else { return }
        write(line + "\n",
              name: "webkit-network-owner-\(session.profileID.uuidString)-\(session.generation.uuidString)-qa.json",
              root: root, bundle: .main)
    }
    #endif

    private static func write(_ value: String, name: String,
                              root: URL, bundle: Bundle) {
        let fixture: String
        #if NEANTIK_WEBKIT_PROXY_DIAGNOSTIC
        if bundle.bundleIdentifier == "app.neantik.desktop" {
            fixture = root.path
            guard NeAntikApplicationEnvironment.isValidProductionDiagnosticRoot(fixture) else { return }
        } else {
            guard bundle.bundleIdentifier == "app.neantik.desktop.dev",
                  let configured = bundle.object(forInfoDictionaryKey: "NeAntikDevelopmentFixtureRoot") as? String,
                  matchesFixtureRoot(root, fixture: configured) else { return }
            fixture = configured
        }
        #else
        guard bundle.bundleIdentifier == "app.neantik.desktop.dev",
              let configured = bundle.object(forInfoDictionaryKey: "NeAntikDevelopmentFixtureRoot") as? String,
              matchesFixtureRoot(root, fixture: configured) else { return }
        fixture = configured
        #endif
        var entry = stat()
        guard lstat(fixture, &entry) == 0,
              entry.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              entry.st_mode & 0o777 == 0o700,
              entry.st_uid == geteuid() else { return }
        let file = root.appendingPathComponent(name)
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        let bytes = Array(value.utf8)
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written != bytes.count || fsync(fd) != 0 { _ = unlink(file.path) }
    }
}

enum BrowserProcessLockPhase: String, Codable, Equatable, Sendable {
    case starting
    case running
}

struct BrowserProcessLock: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 3

    let schemaVersion: Int
    let ownerToken: UUID?
    let managerPID: pid_t?
    let phase: BrowserProcessLockPhase
    let pid: pid_t
    let executablePath: String
    let browserDataPath: String
    let createdAt: Date
    let relay: ProxyRelayLeaseReceipt?
    let pendingRelayOwner: ProxyRelayPendingOwnerFence?

    init(
        pid: pid_t,
        executablePath: String,
        browserDataPath: String,
        createdAt: Date,
        schemaVersion: Int = 1,
        ownerToken: UUID? = nil,
        managerPID: pid_t? = nil,
        phase: BrowserProcessLockPhase = .running,
        relay: ProxyRelayLeaseReceipt? = nil,
        pendingRelayOwner: ProxyRelayPendingOwnerFence? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.ownerToken = ownerToken
        self.managerPID = managerPID
        self.phase = phase
        self.pid = pid
        self.executablePath = executablePath
        self.browserDataPath = browserDataPath
        self.createdAt = createdAt
        self.relay = relay
        self.pendingRelayOwner = pendingRelayOwner
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case ownerToken
        case managerPID
        case phase
        case pid
        case executablePath
        case browserDataPath
        case createdAt
        case relay
        case pendingRelayOwner
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion =
            try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        ownerToken = try container.decodeIfPresent(
            UUID.self,
            forKey: .ownerToken
        )
        managerPID = try container.decodeIfPresent(
            pid_t.self,
            forKey: .managerPID
        )
        phase =
            try container.decodeIfPresent(
                BrowserProcessLockPhase.self,
                forKey: .phase
            ) ?? .running
        pid = try container.decode(pid_t.self, forKey: .pid)
        executablePath = try container.decode(
            String.self,
            forKey: .executablePath
        )
        browserDataPath = try container.decode(
            String.self,
            forKey: .browserDataPath
        )
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        relay = try container.decodeIfPresent(ProxyRelayLeaseReceipt.self, forKey: .relay)
        pendingRelayOwner = try container.decodeIfPresent(ProxyRelayPendingOwnerFence.self, forKey: .pendingRelayOwner)
        if let pendingRelayOwner {
            guard schemaVersion == 3, phase == .starting, pid == 0, relay == nil else { throw ProfileProcessBusyError() }
            try pendingRelayOwner.validate(ownerToken: ownerToken)
        }
        if let relay {
            guard schemaVersion == 3 else { throw ProfileProcessBusyError() }
            try relay.validate(ownerToken: ownerToken)
        }
    }
}

enum BrowserProcessIdentityInspection: Equatable, Sendable {
    case expected
    case unrelated
    case unknown
}

enum BrowserDataProcessInspection: Equatable, Sendable {
    case found
    case absent
    case unknown
}

enum BrowserProfileDeletionBlockReason: Equatable, Sendable {
    case managedProcess
    case leasePresent
    case unsafeLease
    case browserDataInUse
    case inspectionUnavailable
}

struct BrowserProfileDeletionBlockedError: LocalizedError, Equatable {
    let reason: BrowserProfileDeletionBlockReason

    var errorDescription: String? {
        switch reason {
        case .managedProcess:
            NSLocalizedString("userError.010", tableName: "Errors", bundle: .main, value: "Нельзя удалить профиль, пока его браузер запущен.", comment: "")
        case .leasePresent:
            NSLocalizedString("userError.011", tableName: "Errors", bundle: .main, value: "Профиль используется другим экземпляром NeAntik. Закрой браузер и повтори удаление.", comment: "")
        case .unsafeLease:
            NSLocalizedString("userError.012", tableName: "Errors", bundle: .main, value: "Файл состояния запуска не прошёл проверку безопасности. Данные профиля не изменены.", comment: "")
        case .browserDataInUse:
            NSLocalizedString("userError.013", tableName: "Errors", bundle: .main, value: "Данные профиля сейчас используются браузером. Закрой его окно и повтори удаление.", comment: "")
        case .inspectionUnavailable:
            NSLocalizedString("userError.014", tableName: "Errors", bundle: .main, value: "NeAntik не смог доказать, что данные профиля свободны. Удаление безопасно отменено.", comment: "")
        }
    }
}

struct BrowserProfileDeletedError: LocalizedError, Equatable {
    var errorDescription: String? {
        NSLocalizedString("userError.015", tableName: "Errors", bundle: .main, value: "Этот профиль уже удалён другим экземпляром NeAntik. Обнови список профилей.", comment: "")
    }
}

struct BrowserStartLeaseSupersededError: LocalizedError, Equatable {
    enum Reason: String, Equatable {
        case invalidStartingLease = "invalid-starting-lease"
        case missingLease = "starting-lease-missing"
        case changedOwner = "starting-lease-owner-changed"
        case changedPhase = "starting-lease-phase-changed"
        case changedPID = "starting-lease-pid-changed"
        case changedManager = "starting-lease-manager-changed"
        case changedExecutablePath = "starting-lease-executable-changed"
        case changedBrowserDataPath = "starting-lease-data-path-changed"
        case changedSchema = "starting-lease-schema-changed"
        case changedRelay = "starting-lease-relay-changed"
        case changedPendingRelayOwner = "starting-lease-relay-owner-changed"
        case changedCreatedAt = "starting-lease-created-at-changed"
        case changedEncoding = "starting-lease-encoding-changed"
        case unsafeLease = "starting-lease-unsafe"
        case unreadableLease = "starting-lease-unreadable"
        case childExited = "child-exited-before-lease-commit"
    }

    let reason: Reason

    init(reason: Reason = .changedEncoding) {
        self.reason = reason
    }

    var errorDescription: String? {
        if reason == .childExited {
            return NSLocalizedString("userError.016", tableName: "Errors", bundle: .main, value: "Chromium завершился сразу после запуска. Проверь состояние браузера и повтори запуск профиля.", comment: "")
        }
        return NSLocalizedString("userError.017", tableName: "Errors", bundle: .main, value: "Пока браузер готовился, состояние профиля изменилось. Дождись завершения проверки профиля и нажми «Запустить» ещё раз.", comment: "")
    }
}

private struct BrowserProfileLeaseUnavailableError: LocalizedError {
    let inspection: BrowserDataProcessInspection

    var errorDescription: String? {
        switch inspection {
        case .found:
            NSLocalizedString("userError.018", tableName: "Errors", bundle: .main, value: "Данные профиля уже используются браузером без файла состояния. Закрой окно браузера вручную.", comment: "")
        case .unknown:
            NSLocalizedString("userError.019", tableName: "Errors", bundle: .main, value: "NeAntik не смог доказать, что данные профиля свободны. Запуск безопасно отменён.", comment: "")
        case .absent:
            nil
        }
    }
}

enum BrowserProfileProcessState: Equatable, Sendable {
    case stopped
    case checking
    case closing
    case managed
    case externalVerified
    case externalManualOnly
    case externalUnverified
    case recoveryRequired

    var isRunning: Bool {
        self != .stopped
    }

    var canRequestStop: Bool {
        self != .checking &&
            self != .closing &&
            self != .externalManualOnly &&
            self != .externalUnverified &&
            self != .recoveryRequired
    }

    var title: String {
        switch self {
        case .stopped:
            "Остановлен"
        case .checking:
            "Подготовка…"
        case .closing:
            "Закрывается…"
        case .managed:
            "Запущен"
        case .externalVerified:
            "Запущен другим NeAntik"
        case .externalManualOnly:
            "Запущен другим NeAntik"
        case .externalUnverified:
            "Требуется закрыть вручную"
        case .recoveryRequired:
            "Профиль заблокирован для защиты данных"
        }
    }

    var guidance: String? {
        switch self {
        case .stopped, .managed:
            nil
        case .checking:
            "NeAntik подготавливает данные профиля. Это займёт несколько секунд."
        case .closing:
            "NeAntik завершает браузер и прокси. Повторный запуск станет доступен после проверки."
        case .externalVerified:
            "Профиль запущен другим экземпляром NeAntik. Его можно безопасно остановить здесь."
        case .externalManualOnly:
            "Профиль запущен другим экземпляром NeAntik. Закрой окно браузера вручную; профиль разблокируется автоматически."
        case .externalUnverified:
            "NeAntik видит работающий процесс, но не может безопасно подтвердить его. Закрой окно браузера вручную; профиль разблокируется автоматически."
        case .recoveryRequired:
            "NeAntik не может подтвердить состояние профиля. Если окно браузера открыто, закрой его вручную. Не удаляй файлы профиля вручную."
        }
    }
}

enum BrowserLaunchPurpose: Equatable, Sendable {
    case normal
    case fingerprintAudit(httpLoopbackPort: UInt16)
    case loopbackQA(httpProxyPort: UInt16)

    var isLoopbackQA: Bool {
        if case .loopbackQA = self { return true }
        return false
    }
}

/// Opaque, single-use reservation for the diagnostic browser path. It binds
/// the temporary data directory to one exact loopback page and port so an
/// ordinary caller cannot relabel an external navigation as an audit launch.
struct FingerprintAuditLaunchReservation: Equatable, Sendable {
    fileprivate let id: UUID
    let dataDirectory: URL
    fileprivate let startURL: URL
    fileprivate let httpLoopbackPort: UInt16

    fileprivate init(
        id: UUID,
        dataDirectory: URL,
        startURL: URL,
        httpLoopbackPort: UInt16
    ) {
        self.id = id
        self.dataDirectory = dataDirectory
        self.startURL = startURL
        self.httpLoopbackPort = httpLoopbackPort
    }
}

enum BrowserLaunchBuilder {
    static func restoresSession(profile: BrowserProfile, startURLOverride: URL? = nil,
                                purpose: BrowserLaunchPurpose = .normal) -> Bool {
        purpose == .normal && startURLOverride == nil &&
            profile.privacyPolicy.retention != .ephemeral &&
            profile.startupMode == .restoreSession && profile.lastLaunchedAt != nil
    }
    private static let allowedInheritedEnvironmentKeys: Set<String> = [
        "HOME",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "LOGNAME",
        "PATH",
        "SHELL",
        "TMPDIR",
        "USER",
        "XPC_FLAGS",
        "XPC_SERVICE_NAME",
        "__CFBundleIdentifier"
    ]

    private static let protectedAdditionalArgumentPrefixes = [
        "--user-data-dir",
        "--restore-last-session",
        "--new-window",
        "--proxy-server",
        "--no-proxy-server",
        "--proxy-auto-detect",
        "--proxy-pac-url",
        "--proxy-bypass-list",
        "--host-resolver-rules",
        "--webrtc-ip-handling-policy",
        "--force-webrtc-ip-handling-policy",
        "--disable-quic",
        "--fingerprint",
        "--fingerprint-platform",
        "--fingerprint-timezone",
        "--fingerprint-locale",
        "--fingerprinting-client-rects-noise",
        "--fingerprinting-canvas-measuretext-noise",
        "--fingerprinting-canvas-image-data-noise",
        "--timezone",
        "--lang",
        "--accept-lang",
        "--disable-features", "--enable-features", "--enable-blink-features", "--disable-blink-features",
        "--force-fieldtrials", "--force-fieldtrial-params", "--enable-quic",
        "--load-extension", "--disable-extensions", "--disable-extensions-except"
    ]

    static func arguments(
        profile: BrowserProfile,
        browserDataDirectory: URL,
        runtimeCapabilities: BrowserRuntimeCapabilities = [],
        additionalArguments: [String] = [],
        startURLOverride: URL? = nil,
        proxyTransportOverride: UInt16? = nil,
        siteProtectionDirectory: URL? = nil,
        now: Date = Date(),
        purpose: BrowserLaunchPurpose = .normal
    ) -> [String] {
        let policy = BrowserLaunchPolicy.resolve(
            profile: profile,
            runtimeCapabilities: runtimeCapabilities,
            now: now
        )
        // Never mix restoration with an explicit URL: Chromium adds that URL
        // again on every launch. Audit/management targets remain fresh windows.
        let restoresSession = Self.restoresSession(profile: profile, startURLOverride: startURLOverride, purpose: purpose)
        var arguments = [
            "--user-data-dir=\(browserDataDirectory.path)",
            "--no-first-run",
            "--no-default-browser-check",
            restoresSession ? "--restore-last-session" : "--new-window"
        ]
        if purpose.isLoopbackQA {
            // The QA harness binds its CDP client to this ephemeral IPv4
            // loopback port; ordinary/profile starts never expose CDP.
            arguments += ["--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0",
                          "--password-store=basic", "--use-mock-keychain"]
        }
        let disabledFeatures = policy.disabledFeatures

        // Native Canvas, layout and text operations preserve their mathematical
        // semantics. Profile identity and storage isolation are separate from
        // perturbing pixels, CSS coordinates or shaped text metrics.
        if let locale = policy.appliedLocaleIdentifier {
            arguments.append("--lang=\(locale)")
            arguments.append("--accept-lang=\(locale)")
        }

        if let proxy = profile.proxy {
            let transportHost = proxyTransportOverride == nil ? proxy.host : "127.0.0.1"
            let transportServer = proxyTransportOverride.map { "socks5://127.0.0.1:\($0)" } ?? proxy.chromiumServer
            precondition(proxyTransportOverride != 0)
            arguments.append("--proxy-server=\(transportServer)")
            arguments.append(
                "--webrtc-ip-handling-policy=disable_non_proxied_udp"
            )
            arguments.append("--disable-quic")
            // Resolver rules are the primary fail-closed control. Disabling
            // Chromium's asynchronous resolver and automatic DoH upgrade add
            // defense in depth so a future resolver path cannot silently
            // bypass them.
            arguments.append(
                "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE \(transportHost)"
            )
            let bypass: String
            switch purpose {
            case .normal:
                bypass = "<-loopback>"
            case let .fingerprintAudit(httpLoopbackPort):
                precondition(httpLoopbackPort != 0)
                bypass =
                    "<-loopback>;http://127.0.0.1:" +
                    String(httpLoopbackPort)
            case .loopbackQA:
                bypass = "<-loopback>"
            }
            arguments.append("--proxy-bypass-list=\(bypass)")
        } else {
            // "Direct" is an explicit product route. Do not silently inherit
            // a macOS system proxy, PAC file or auto-detection setting.
            arguments.append("--no-proxy-server")
            // Direct profiles still avoid exposing every local interface to
            // WebRTC while retaining ordinary calls over the public route.
            arguments.append(
                "--webrtc-ip-handling-policy=default_public_interface_only"
            )
        }

        if !disabledFeatures.isEmpty {
            arguments.append(
                "--disable-features=\(disabledFeatures.sorted().joined(separator: ","))"
            )
        }

        let privacy = runtimeCapabilities.contains(.profilePrivacyV1) && profile.privacyPolicy != .legacy
        var enabledPrivacyFeatures: [String] = []
        if privacy && profile.privacyPolicy.localNetwork == .deny {
            enabledPrivacyFeatures += ["LocalNetworkAccessChecks", "LocalNetworkAccessChecksWebRTC", "LocalNetworkAccessChecksWebSockets", "LocalNetworkAccessChecksWebTransport"]
        }
        if privacy && profile.privacyPolicy.trackingParameterCleanup { enabledPrivacyFeatures.append("DIPS") }
        if !enabledPrivacyFeatures.isEmpty { arguments.append("--enable-features=" + enabledPrivacyFeatures.sorted().joined(separator: ",")) }
        if privacy && profile.privacyPolicy.disableSyncAndAutofill { arguments.append("--disable-sync") }
        if purpose != .normal {
            arguments.append("--disable-extensions")
        } else if runtimeCapabilities.contains(.profilePrivacyV1), let directory = siteProtectionDirectory {
            // Only a verified manager-owned path may reach this argument. The
            // launch boundary provisions it after the exclusive profile lease.
            precondition(directory.isFileURL && !directory.path.contains(","))
            arguments.append("--load-extension=" + directory.path)
            if profile.proxy != nil || profile.privacyPolicy.restrictsUserExtensions { arguments.append("--disable-extensions-except=" + directory.path) }
        } else if profile.proxy != nil {
            // Extension-controlled proxy prefs outrank command-line prefs.
            // Exclude both active and persisted third-party overrides.
            arguments.append("--disable-extensions")
        }
        arguments.append(
            contentsOf: sanitizedAdditionalArguments(additionalArguments)
        )
        let startURL =
            startURLOverride ?? normalizedStartURL(profile.startURL)
        if !restoresSession { arguments.append(startURL.absoluteString) }
        return arguments
    }

    static func environment(
        profile: BrowserProfile,
        runtimeCapabilities: BrowserRuntimeCapabilities = [],
        inherited: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date(),
        purpose: BrowserLaunchPurpose = .normal
    ) -> [String: String] {
        let policy = BrowserLaunchPolicy.resolve(
            profile: profile,
            runtimeCapabilities: runtimeCapabilities,
            now: now
        )
        var environment = inherited.filter {
            allowedInheritedEnvironmentKeys.contains($0.key)
        }

        if runtimeCapabilities.contains(.profilePrivacyV1), profile.proxy != nil,
           (purpose == .normal || purpose.isLoopbackQA) {
            environment["NEANTIK_PROFILE_PROXY_REQUIRED"] = "1"
        }
        if runtimeCapabilities.contains(.profilePrivacyV1), profile.privacyPolicy != .legacy {
            let privacy = profile.privacyPolicy
            if privacy.rtc == .off || (privacy.rtc == .proxyOnly && profile.proxy == nil) {
                environment["NEANTIK_PROFILE_RTC"] = "off"
            }
            if privacy.localNetwork == .deny { environment["NEANTIK_PROFILE_LAN"] = "deny" }
            if privacy.media == .deny { environment["NEANTIK_PROFILE_MEDIA"] = "deny" }
            environment["NEANTIK_PROFILE_GRAPHICS"] = "minimal"
            if privacy.viewport == .standard { environment["NEANTIK_PROFILE_VIEWPORT"] = "standard" }
            if privacy.disableSyncAndAutofill { environment["NEANTIK_PROFILE_AUTOFILL"] = "off" }
            if privacy.retention == .ephemeral { environment["NEANTIK_PROFILE_EPHEMERAL"] = "1" }
            if privacy.siteProtection && purpose == .normal {
                environment["NEANTIK_PROFILE_PRIVACY_EXTENSION_ID"] = SiteProtectionBundle.extensionID
                environment["NEANTIK_PROFILE_PRIVACY_BASELINE_RULES"] = String(SiteProtectionBundle.baselineRuleCount)
                if privacy.trackingParameterCleanup { environment["NEANTIK_PROFILE_QUERY_CLEANUP"] = "1" }
            }
        }
        guard policy.fingerprintSeedConfigured else {
            return environment
        }
        environment["NEANTIK_PROFILE_SEED"] =
            String(profile.identity.runtimeSeed)
        if profile.engine == .chromium, profile.fontPolicy == .systemV1,
           runtimeCapabilities.contains(.fingerprintIdentity),
           runtimeCapabilities.contains(.systemFontPolicy) {
            environment["NEANTIK_FONT_POLICY"] = "system-v1"
        }

        if let timezone = policy.appliedTimezoneIdentifier {
            environment["NEANTIK_PROFILE_TIMEZONE"] = timezone
        }
        return environment
    }

    static func sanitizedAdditionalArguments(
        _ arguments: [String]
    ) -> [String] {
        arguments.filter { argument in
            let trimmed = argument.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard trimmed == argument, !trimmed.isEmpty else {
                return false
            }
            return !protectedAdditionalArgumentPrefixes.contains { prefix in
                trimmed == prefix || trimmed.hasPrefix("\(prefix)=")
            }
        }
    }

    static func normalizedStartURL(_ value: String) -> URL {
        validatedStartURL(value) ??
            URL(string: "about:blank")!
    }

    static func validatedStartURL(_ value: String) -> URL? {
        BrowserStartURL.validate(value)
    }

}

private enum BrowserLeaseCleanupAuthority: Equatable, Sendable {
    case managedOwner(UUID)
    case external(BrowserProcessLock)

    func matches(_ lock: BrowserProcessLock) -> Bool {
        switch self {
        case let .managedOwner(owner): return lock.ownerToken == owner
        case let .external(expected): return lock == expected
        }
    }
}

private enum BrowserLeaseCleanupOutcome {
    case removedOrMissing
    case replacementPresent
    case retryRequired
}

private struct BrowserProcessRecoveryRecord: Equatable, Sendable {
    let lockURL: URL
    let expectedBrowserDataDirectory: URL
    let removableSnapshot: Data?
    let blockingManagerPID: pid_t?
    let startingCreatedAt: Date?
    let message: String
    let entryIdentity: PrivateFileEntryIdentity?
    let cleanupAuthority: BrowserLeaseCleanupAuthority?
}

/// Presentation only. Cleanup authority remains with the existing lease and
/// process inventory checks; a requested Stop never proves that data is free.
private struct ManagedBrowserClosingIntent: Equatable {
    let process: ObjectIdentifier
    let owner: UUID
    let browserDataDirectory: URL
    let lease: Data
    let entryIdentity: PrivateFileEntryIdentity
    let requestedAt: Date
}

struct LoopbackQALaunchGrant: Equatable, Sendable {
    fileprivate let id: UUID
    fileprivate let profileID: UUID
    fileprivate let profileRevision: UInt64
    fileprivate let proxyPort: UInt16
}

private enum BrowserLeaseEntrySnapshot: Sendable {
    case missing
    case unsafe
    case unreadable
    case data(Data)
}

private enum BrowserRecoveryEntryChange: Equatable, Sendable {
    case unchanged
    case missing
    case changed
    case unsafe
    case unavailable
}

private struct BrowserLeaseReadResult: Sendable {
    let entry: BrowserLeaseEntrySnapshot
    let identity: PrivateFileEntryIdentity?
}

private enum BrowserLeaseEntryInventoryAnchor: Equatable, Sendable {
    case missing
    case present(PrivateFileEntryIdentity)
    case unavailable
    case busy
}

private enum BrowserStartingOwnerInventoryAnchor:
    Equatable, Sendable
{
    case notApplicable
    case alive(pid_t)
    case dead(pid_t)
    case unavailable
}

private struct BrowserLeaseInventoryAnchor: Equatable, Sendable {
    let entry: BrowserLeaseEntryInventoryAnchor
    let startingOwner: BrowserStartingOwnerInventoryAnchor

    static let unavailable = BrowserLeaseInventoryAnchor(
        entry: .unavailable,
        startingOwner: .unavailable
    )
    static let busy = BrowserLeaseInventoryAnchor(
        entry: .busy,
        startingOwner: .unavailable
    )
}

private struct BrowserProcessReconcileEvidence: Sendable {
    let leaseAnchors: [UUID: BrowserLeaseInventoryAnchor]
    let inventory: BrowserProcessInventory
}

private struct BrowserLeaseAnchorValidation {
    var matchingProfileIDs = Set<UUID>()
    var changedProfileIDs = Set<UUID>()
    var unavailableProfileIDs = Set<UUID>()
    var busyProfileIDs = Set<UUID>()

    var isClean: Bool {
        changedProfileIDs.isEmpty &&
            unavailableProfileIDs.isEmpty && busyProfileIDs.isEmpty
    }
}

private struct QueuedBrowserReconcile {
    let profiles: [BrowserProfile]
    let retryCount: Int
}

private enum BrowserLaunchDiagnosticStage: String {
    case preparation = "launch-preparation"
    case siteProtection = "site-protection-preparation"
    case processStart = "chromium-start"
    case sessionRegistration = "session-registration"
}

@MainActor
final class BrowserProcessManager: ObservableObject {
    @Published private(set) var runningProfileIDs = Set<UUID>()
    @Published var lastError: String?

    private var webKitBrowsers: [UUID: WebKitProfileBrowser] = [:]
    private var temporaryWebKitWindows: [UUID: WebKitProfileBrowser] = [:]
    private var webKitHostClients: [UUID: WebKitHostClient] = [:]
    #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
    private var webKitQAPreviews: [UUID: WebKitQAPreviewWindow] = [:]
    #endif
    #if NEANTIK_WEBKIT_PROXY_PRODUCTION
    private var webKitPresenters: [UUID: WebKitDetachedPresenter] = [:]
    #endif
    private var webKitHostBrokers: [UUID: WebKitLoopbackBroker] = [:]
    private let webKitLoopbackBrokerPool = WebKitLoopbackBrokerPool()
    private var webKitHostStartingProfileIDs = Set<UUID>()
    private var webKitHostGenerations: [UUID: UUID] = [:]
    private var webKitHostUnexpectedExitGenerations: [UUID: UUID] = [:]
    @Published private var webKitHostStopTasks: [UUID: Task<Void, Never>] = [:]
    private var webKitHostSaveFailureProfileIDs = Set<UUID>()
    /// GUI lifecycle only. Emitted after session writes and downloads settle.
    var webKitDidClose: ((UUID, UUID) -> Void)?
    func webKitGeneration(profileID: UUID) -> UUID? {
        webKitBrowsers[profileID]?.sessionGeneration ?? webKitHostClients[profileID]?.session.generation ?? webKitHostGenerations[profileID]
    }
    func webKitSaveFailed(profileID: UUID) -> Bool {
        webKitBrowsers[profileID]?.sessionWriteFailed == true || webKitHostSaveFailureProfileIDs.contains(profileID)
    }
    private var webKitQuitPending = false
    @Published private(set) var webKitMaintenanceProfileIDs = Set<UUID>()
    var hasPendingWebKitWork: Bool { hasOpenWebKitProfiles || !webKitMaintenanceProfileIDs.isEmpty || !webKitHostStopTasks.isEmpty }
    var hasActiveWebKitDownloads: Bool {
        webKitBrowsers.values.contains { $0.downloads.activeCount > 0 } ||
        temporaryWebKitWindows.values.contains { $0.downloads.activeCount > 0 }
    }
    var hasOpenWebKitProfiles: Bool { !temporaryWebKitWindows.isEmpty || !webKitBrowsers.isEmpty || !webKitHostClients.isEmpty || !webKitHostStartingProfileIDs.isEmpty }
    var hasFailedWebKitSessionSave: Bool { webKitBrowsers.values.contains { $0.sessionWriteFailed } || !webKitHostSaveFailureProfileIDs.isEmpty }
    #if DEBUG
    /// In-process owned-fixture observation only; absent from release builds
    /// and never exposed by MCP, environment variables or a debug socket.
    func webKitBrowserForTesting(profileID: UUID) -> WebKitProfileBrowser? { webKitBrowsers[profileID] }
    func temporaryWebKitBrowserForTesting(id: UUID) -> WebKitProfileBrowser? { temporaryWebKitWindows[id] }
    #endif
    private static let webKitSessionSaveFailureMessage = "Не удалось сохранить список вкладок. Профиль остаётся занят: проверь свободное место и доступ к папке данных, затем нажми «Остановить» ещё раз. Прежний список не заменён незавершённым файлом."
    private var webKitTerminationObservation: AnyCancellable?
    private let paths: AppPaths
    private let loopbackQALoopbackProxyPort: UInt16?
    private var loopbackQALaunchGrants: [UUID: LoopbackQALaunchGrant] = [:]
    private var releaseAuditBrowserIsolation: ReleaseAuditBrowserIsolation?
    private let validatesPersistedProfiles: Bool
    private let processIdentityInspector:
        (BrowserProcessLock) -> BrowserProcessIdentityInspection
    private let processLivenessValidator: (pid_t) -> Bool
    private let browserDataProcessInspector:
        (URL) -> BrowserDataProcessInspection
    private let processInventoryProvider:
        (@Sendable () -> BrowserProcessInventory)?
    private let potentialRelayOwnerInspector: () -> BrowserDataProcessInspection
    private let processSignaler: (pid_t, Int32) -> Int32
    private let managedProcessTerminator: (Process) -> Bool
    private let allowsExternalProcessSignaling: Bool
    private let launchAdmission: ManagerLaunchAdmission
    private let observationIntervalNanoseconds: UInt64
    private let startingLeaseTimeout: TimeInterval
    private let now: () -> Date
    private var processes: [UUID: Process] = [:]
    private var managedLeaseOwners: [UUID: UUID] = [:]
    private var managedBrowserDataDirectories: [UUID: URL] = [:]
    private var managedSessionReceipts: [UUID: ManagedBrowserSessionReceipt] = [:]
    private struct PreparedRelayLaunch {
        let profile: BrowserProfile
        let executableURL: URL
        let lock: BrowserProcessLock
        let port: UInt16
        var routePolicySHA256: String? = nil
    }
    private var preparedRelayLaunches: [UUID: PreparedRelayLaunch] = [:]
    private var pendingRelayLaunchTokens: [UUID: UUID] = [:]
    // A failed durable write must not make an unconfirmed child disappear
    // from this manager's cleanup authority. Cleared only on proven absence.
    private var unconfirmedRelayOwnerFences: [UUID: ProxyRelayPendingOwnerFence] = [:]
    private var activeRelayOwners: [UUID: ProxyRelayOwnerClient] = [:]
    private var transientEmptyProfileDirectoryIDs = Set<UUID>()
    private var externalLocks: [UUID: BrowserProcessLock] = [:]
    private var externalUnverifiedProfileIDs = Set<UUID>()
    private var recoveryProfileIDs = Set<UUID>()
    private var recoveryRecords: [UUID: BrowserProcessRecoveryRecord] = [:]
    @Published private(set) var ephemeralCleanupFailures = Set<UUID>()
    @Published private(set) var ephemeralCleanupPending = Set<UUID>()
    private var ephemeralCleanupTasks: [UUID: Task<Void, Never>] = [:]
    private var ephemeralStartupInspected = Set<UUID>()
    private var ephemeralQuitPending = false
    private var managedEphemeralProfiles: [UUID: BrowserProfile] = [:]
    private var managedStopRequests: [UUID: ObjectIdentifier] = [:]
    @Published private var managedClosingIntents: [UUID: ManagedBrowserClosingIntent] = [:]
    private var managedStopWarnings: [UUID: Task<Void, Never>] = [:]
    private var externalStopTasks: [UUID: Task<Void, Never>] = [:]
    private var externalObservationTasks: [UUID: Task<Void, Never>] = [:]
    private var recoveryObservationTasks: [UUID: Task<Void, Never>] = [:]
    private var tombstoneObservationTasks: [UUID: Task<Void, Never>] = [:]
    private var tombstoneRecoveryMessages: [UUID: String] = [:]
    private var passiveObservationsEnabled = true
    private var reconcileTask: Task<Void, Never>?
    private let keychain: KeychainStore
    private let siteProtectionResourceURL: URL?
    private var reconcileGeneration: UInt64 = 0
    private var queuedReconcile: QueuedBrowserReconcile?
    private var lastReconciledProfiles: [BrowserProfile] = []
    private var pendingReconciliationProfileIDs = Set<UUID>()
    private var passiveInventoryObservationTask: Task<Void, Never>?
    private var fingerprintAuditReservations:
        [UUID: FingerprintAuditLaunchReservation] = [:]
    private var fingerprintAuditDirectoryCustody: [UUID: FingerprintAuditDirectoryCustody] = [:]
    private struct FingerprintAuditSettlementPermit {
        let reservation: FingerprintAuditLaunchReservation
        let profileID: UUID
        let ownerToken: UUID
        let custody: FingerprintAuditDirectoryCustody
    }
    // Launch admission remains single-use; this separate permit only authorizes
    // completion of the exact process/lease created by that successful launch.
    private var fingerprintAuditSettlementPermits: [UUID: FingerprintAuditSettlementPermit] = [:]
    private var consumedProxyPreparationKeys =
        Set<BrowserLaunchPreparationConsumptionKey>()

    /// Local busy evidence is only an initial refusal. The owner still checks
    /// a fresh full-UID kernel inventory before launch and after manager exit.
    var hasWorkPreventingUpdate: Bool {
        !ephemeralCleanupPending.isEmpty || !ephemeralCleanupFailures.isEmpty ||
        !webKitMaintenanceProfileIDs.isEmpty || !temporaryWebKitWindows.isEmpty || !runningProfileIDs.isEmpty || !processes.isEmpty ||
        !webKitHostClients.isEmpty || !webKitHostStartingProfileIDs.isEmpty || !webKitHostStopTasks.isEmpty ||
        !preparedRelayLaunches.isEmpty || !pendingRelayLaunchTokens.isEmpty ||
        !unconfirmedRelayOwnerFences.isEmpty || !activeRelayOwners.isEmpty ||
        !externalLocks.isEmpty || !externalUnverifiedProfileIDs.isEmpty ||
        !recoveryProfileIDs.isEmpty || !recoveryRecords.isEmpty ||
        !managedStopRequests.isEmpty || !managedClosingIntents.isEmpty || !externalStopTasks.isEmpty ||
        !tombstoneRecoveryMessages.isEmpty || !fingerprintAuditReservations.isEmpty || !fingerprintAuditSettlementPermits.isEmpty ||
        !pendingReconciliationProfileIDs.isEmpty || reconcileTask != nil || queuedReconcile != nil
    }

    init(paths: AppPaths, releaseAuditBrowserIsolation: ReleaseAuditBrowserIsolation? = nil,
         keychain: KeychainStore = KeychainStore(),
         siteProtectionResourceURL: URL? = nil,
         loopbackQALoopbackProxyPort: UInt16? = nil) {
        self.paths = paths
        self.loopbackQALoopbackProxyPort = loopbackQALoopbackProxyPort
        self.keychain = keychain
        self.siteProtectionResourceURL = siteProtectionResourceURL ??
            Bundle.main.resourceURL?.appendingPathComponent("SiteProtection", isDirectory: true)
        self.launchAdmission = .shared
        self.releaseAuditBrowserIsolation = releaseAuditBrowserIsolation
        self.validatesPersistedProfiles = true
        self.processIdentityInspector = {
            BrowserProcessManager.inspectProcess($0)
        }
        self.processLivenessValidator = {
            BrowserProcessManager.isProcessAlive($0)
        }
        self.browserDataProcessInspector = {
            BrowserProcessManager.inspectBrowserDataProcess($0)
        }
        let provider = DarwinBrowserProcessInventoryProvider()
        let coordinator = BrowserProcessInventoryCaptureCoordinator {
            provider.capture()
        }
        self.processInventoryProvider = {
            coordinator.capture()
        }
        self.potentialRelayOwnerInspector = { .unknown }
        self.processSignaler = { Darwin.kill($0, $1) }
        self.managedProcessTerminator = Self.requestGracefulQuit
        self.allowsExternalProcessSignaling = false
        self.observationIntervalNanoseconds = 1_000_000_000
        self.startingLeaseTimeout = 30
        self.now = Date.init
    }

    init(
        launchAdmission: ManagerLaunchAdmission? = nil,
        paths: AppPaths,
        processIdentityValidator: @escaping (BrowserProcessLock) -> Bool,
        releaseAuditBrowserIsolation: ReleaseAuditBrowserIsolation? = nil,
        processLivenessValidator: @escaping (pid_t) -> Bool = {
            BrowserProcessManager.isProcessAlive($0)
        },
        processSignaler: @escaping (pid_t, Int32) -> Int32 = {
            Darwin.kill($0, $1)
        },
        managedProcessTerminator: @escaping (Process) -> Bool = {
            $0.terminate()
            return true
        },
        observationIntervalNanoseconds: UInt64 = 1_000_000_000,
        browserDataProcessInspector: @escaping
            (URL) -> BrowserDataProcessInspection = {
                BrowserProcessManager.inspectBrowserDataProcess($0)
            },
        potentialRelayOwnerInspector: @escaping () -> BrowserDataProcessInspection = { .unknown },
        allowsExternalProcessSignaling: Bool = true,
        startingLeaseTimeout: TimeInterval = 30,
        validatesPersistedProfiles: Bool = false,
        now: @escaping () -> Date = Date.init,
        keychain: KeychainStore = KeychainStore(),
        siteProtectionResourceURL: URL? = nil
    ) {
        self.paths = paths
        self.loopbackQALoopbackProxyPort = nil
        self.keychain = keychain
        self.siteProtectionResourceURL = siteProtectionResourceURL ??
            Bundle.main.resourceURL?.appendingPathComponent("SiteProtection", isDirectory: true)
        self.launchAdmission = launchAdmission ?? .shared
        self.releaseAuditBrowserIsolation = releaseAuditBrowserIsolation
        self.validatesPersistedProfiles = validatesPersistedProfiles
        self.processIdentityInspector = {
            processIdentityValidator($0) ? .expected : .unrelated
        }
        self.processLivenessValidator = processLivenessValidator
        self.browserDataProcessInspector = browserDataProcessInspector
        self.processInventoryProvider = nil
        self.potentialRelayOwnerInspector = potentialRelayOwnerInspector
        self.processSignaler = processSignaler
        self.managedProcessTerminator = managedProcessTerminator
        self.allowsExternalProcessSignaling =
            allowsExternalProcessSignaling
        self.observationIntervalNanoseconds =
            observationIntervalNanoseconds
        self.startingLeaseTimeout = max(0, startingLeaseTimeout)
        self.now = now
    }

    init(
        launchAdmission: ManagerLaunchAdmission? = nil,
        paths: AppPaths,
        processIdentityInspector: @escaping
            (BrowserProcessLock) -> BrowserProcessIdentityInspection,
        processLivenessValidator: @escaping (pid_t) -> Bool,
        processSignaler: @escaping (pid_t, Int32) -> Int32 = {
            Darwin.kill($0, $1)
        },
        managedProcessTerminator: @escaping (Process) -> Bool = {
            $0.terminate()
            return true
        },
        observationIntervalNanoseconds: UInt64 = 1_000_000_000,
        browserDataProcessInspector: @escaping
            (URL) -> BrowserDataProcessInspection = {
                BrowserProcessManager.inspectBrowserDataProcess($0)
            },
        processInventoryProvider:
            (@Sendable () -> BrowserProcessInventory)? = nil,
        potentialRelayOwnerInspector: @escaping () -> BrowserDataProcessInspection = { .unknown },
        allowsExternalProcessSignaling: Bool = true,
        startingLeaseTimeout: TimeInterval = 30,
        validatesPersistedProfiles: Bool = false,
        now: @escaping () -> Date = Date.init,
        keychain: KeychainStore = KeychainStore(),
        siteProtectionResourceURL: URL? = nil
    ) {
        self.paths = paths
        self.loopbackQALoopbackProxyPort = nil
        self.keychain = keychain
        self.siteProtectionResourceURL = siteProtectionResourceURL ??
            Bundle.main.resourceURL?.appendingPathComponent("SiteProtection", isDirectory: true)
        self.launchAdmission = launchAdmission ?? .shared
        self.validatesPersistedProfiles = validatesPersistedProfiles
        self.processIdentityInspector = processIdentityInspector
        self.processLivenessValidator = processLivenessValidator
        self.browserDataProcessInspector = browserDataProcessInspector
        if let processInventoryProvider {
            let coordinator =
                BrowserProcessInventoryCaptureCoordinator(
                    provider: processInventoryProvider
                )
            self.processInventoryProvider = {
                coordinator.capture()
            }
        } else {
            self.processInventoryProvider = nil
        }
        self.potentialRelayOwnerInspector = potentialRelayOwnerInspector
        self.processSignaler = processSignaler
        self.managedProcessTerminator = managedProcessTerminator
        self.allowsExternalProcessSignaling =
            allowsExternalProcessSignaling
        self.observationIntervalNanoseconds =
            observationIntervalNanoseconds
        self.startingLeaseTimeout = max(0, startingLeaseTimeout)
        self.now = now
    }

    /// A supported external launch changes metadata. Observe that change without
    /// briefly presenting every unrelated stopped profile as checking/running.
    /// Unchanged payloads (including folder-only changes) need no process scan.
    func refreshAfterExternalMetadataChange(profiles: [BrowserProfile]) {
        guard passiveObservationsEnabled, profiles != lastReconciledProfiles else { return }
        reconcile(profiles: profiles, preservesKnownStates: true)
    }

    func reconcile(profiles: [BrowserProfile], preservesKnownStates: Bool = false) {
        guard !ApplicationUpdateAdmission.shared.isUpdating else { return }
        lastReconciledProfiles = profiles
        for profile in profiles where profile.privacyPolicy.retention == .ephemeral {
            if ephemeralStartupInspected.insert(profile.id).inserted {
                beginEphemeralCleanupIfNeeded(profile: profile, onlyIfPending: true)
            }
        }
        if profiles.isEmpty {
            reconcileGeneration &+= 1
            reconcileTask?.cancel()
            queuedReconcile = nil
            reconcile(
                profiles: [],
                processIdentityInspector: { _ in .unknown },
                browserDataProcessInspector: { _ in .unknown },
                relayOwnerInspection: potentialRelayOwnerInspector(),
                expectedLeaseAnchors: [:]
            )
            return
        }
        guard let processInventoryProvider else {
            reconcile(
                profiles: profiles,
                processIdentityInspector: processIdentityInspector,
                browserDataProcessInspector: browserDataProcessInspector,
                relayOwnerInspection: potentialRelayOwnerInspector(),
                expectedLeaseAnchors: [:]
            )
            return
        }

        reconcileGeneration &+= 1
        passiveObservationsEnabled = true
        cancelPassiveObservationTasks()
        let profileIDs = Set(profiles.map(\.id))
        if !preservesKnownStates {
            pendingReconciliationProfileIDs.formUnion(profileIDs)
            runningProfileIDs.formUnion(profileIDs)
        }
        if reconcileTask != nil {
            queuedReconcile = QueuedBrowserReconcile(
                profiles: profiles,
                retryCount: 0
            )
            return
        }
        startInventoryReconcile(
            profiles: profiles,
            generation: reconcileGeneration,
            retryCount: 0,
            processInventoryProvider: processInventoryProvider
        )
    }

    func reserveFingerprintAuditLaunch(
        startURL: URL,
        httpLoopbackPort: UInt16
    ) throws -> FingerprintAuditLaunchReservation {
        guard httpLoopbackPort != 0,
              startURL.scheme?.lowercased() == "http",
              startURL.host?.lowercased() == "127.0.0.1",
              startURL.port == Int(httpLoopbackPort),
              startURL.user == nil,
              startURL.password == nil
        else {
            throw NeAntikError.fingerprintAuditFailed(
                "Проверка может открывать только свой локальный адрес."
            )
        }
        let root = try releaseAuditBrowserIsolation?.reservationRoot(paths: paths) ?? FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "app.neantik.fingerprint-audit",
                isDirectory: true
            )
        for _ in 0..<8 {
            let directory = root.appendingPathComponent(
                UUID().uuidString,
                isDirectory: true
            )
            do {
                try paths.createPrivateDirectoryExclusively(directory)
                let custody: FingerprintAuditDirectoryCustody
                do {
                    custody = try FingerprintAuditDirectoryCustody(directory)
                    try custody.validate()
                } catch {
                    _ = rmdir(directory.path)
                    throw error
                }
                let reservation = FingerprintAuditLaunchReservation(
                    id: UUID(),
                    dataDirectory: releaseAuditBrowserIsolation == nil ? directory.standardizedFileURL : directory,
                    startURL: startURL,
                    httpLoopbackPort: httpLoopbackPort
                )
                fingerprintAuditReservations[reservation.id] = reservation
                fingerprintAuditDirectoryCustody[reservation.id] = custody
                return reservation
            } catch let error as POSIXError
                where error.code == .EEXIST
            {
                continue
            }
        }
        throw NeAntikError.fingerprintAuditFailed(
            "Не удалось безопасно подготовить временные данные браузера."
        )
    }

    func retainFingerprintAuditDirectory(_ reservation: FingerprintAuditLaunchReservation) throws -> FingerprintAuditDirectoryCustody {
        guard fingerprintAuditReservations[reservation.id] == reservation,
              let custody = fingerprintAuditDirectoryCustody[reservation.id] else {
            throw NeAntikError.fingerprintAuditFailed("Резерв временных данных проверки недоступен.")
        }
        return custody
    }

    /// Active audit completion is independent of foreground-only passive UI
    /// polling. A retained reservation authorizes observation of its own fresh
    /// directory; only the existing exact lease/custody checks may retire it.
    func settleFingerprintAuditTermination(profileID: UUID, reservation: FingerprintAuditLaunchReservation) async -> Bool {
        guard !Task.isCancelled,
              let permit = fingerprintAuditSettlementPermits[reservation.id],
              permit.reservation == reservation, permit.profileID == profileID,
              (try? permit.custody.validate()) != nil,
              processes[profileID]?.isRunning != true else { return false }
        guard let record = recoveryRecords[profileID] else {
            return processState(for: profileID) == .stopped
        }
        guard record.expectedBrowserDataDirectory == reservation.dataDirectory,
              record.cleanupAuthority == .managedOwner(permit.ownerToken) else { return false }
        let inventory: BrowserProcessInventory?
        if let provider = processInventoryProvider {
            inventory = await Task.detached(priority: .utility) { provider() }.value
        } else { inventory = nil }
        guard !Task.isCancelled,
              let currentPermit = fingerprintAuditSettlementPermits[reservation.id],
              currentPermit.reservation == reservation, currentPermit.profileID == profileID,
              currentPermit.ownerToken == permit.ownerToken, currentPermit.custody === permit.custody,
              (try? permit.custody.validate()) != nil,
              recoveryRecords[profileID] == record,
              processes[profileID]?.isRunning != true else { return false }
        switch recoveryEntryChange(profileID: profileID, record: record) {
        case .unchanged, .missing: break
        case .changed, .unsafe, .unavailable: return false
        }
        _ = resolveRecoveryIfSafe(profileID: profileID, record: record,
            browserDataProcessInspector: inventory.map { value in { value.inspectBrowserDataProcess($0) } } ?? browserDataProcessInspector,
            relayOwnerInspection: inventory?.inspectPotentialRelayOwnerProcesses() ?? potentialRelayOwnerInspector())
        return processState(for: profileID) == .stopped
    }

    /// Releasing admission is independent of filesystem cleanup and idempotent.
    func releaseFingerprintAuditReservation(_ reservation: FingerprintAuditLaunchReservation) {
        if fingerprintAuditSettlementPermits[reservation.id]?.reservation == reservation {
            fingerprintAuditSettlementPermits[reservation.id] = nil
        }
        if fingerprintAuditReservations[reservation.id] == reservation {
            fingerprintAuditReservations[reservation.id] = nil
            fingerprintAuditDirectoryCustody[reservation.id] = nil
        }
    }

    private func startInventoryReconcile(
        profiles: [BrowserProfile],
        generation: UInt64,
        retryCount: Int,
        processInventoryProvider:
            @escaping @Sendable () -> BrowserProcessInventory
    ) {
        guard let updateActivity = try? ApplicationUpdateAdmission.shared.beginActivity() else { return }
        let paths = paths
        let profileIDs = profiles.map(\.id).filter {
            webKitBrowsers[$0] == nil && webKitHostClients[$0] == nil &&
                !webKitHostStartingProfileIDs.contains($0)
        }
        reconcileTask = Task { [weak self] in
            defer { ApplicationUpdateAdmission.shared.finishActivity(updateActivity) }
            let evidence = await Task.detached(priority: .utility) {
                Self.captureReconcileEvidence(
                    paths: paths,
                    profileIDs: profileIDs,
                    processInventoryProvider:
                        processInventoryProvider
                )
            }.value
            guard let self else {
                return
            }
            let anchorValidation =
                leaseAnchorValidation(evidence.leaseAnchors)
            if !Task.isCancelled,
               generation == reconcileGeneration,
               passiveObservationsEnabled,
               anchorValidation.isClean {
                reconcile(
                    profiles: profiles,
                    processIdentityInspector:
                        evidence.inventory.inspectProcess,
                    browserDataProcessInspector:
                        evidence.inventory.inspectBrowserDataProcess,
                    relayOwnerInspection: evidence.inventory.inspectPotentialRelayOwnerProcesses(),
                    expectedLeaseAnchors: evidence.leaseAnchors
                )
            } else if passiveObservationsEnabled,
                      generation == reconcileGeneration {
                if anchorValidation.unavailableProfileIDs.isEmpty,
                   (!anchorValidation.changedProfileIDs.isEmpty ||
                    !anchorValidation.busyProfileIDs.isEmpty),
                   retryCount < 2
                {
                    // A busy lease is temporary evidence unavailability, not
                    // an absent process. Yield before recapturing both the
                    // lease anchors and process inventory; never park the UI.
                    if !anchorValidation.busyProfileIDs.isEmpty {
                        try? await Task.sleep(nanoseconds:
                            retryCount == 0 ? 100_000_000 : 250_000_000)
                    }
                    if !Task.isCancelled,
                       generation == reconcileGeneration,
                       passiveObservationsEnabled {
                        reconcileGeneration &+= 1
                        queuedReconcile = QueuedBrowserReconcile(
                            profiles: profiles,
                            retryCount: retryCount + 1
                        )
                    }
                } else if !anchorValidation.isClean {
                    let stableProfiles = profiles.filter {
                        anchorValidation.matchingProfileIDs
                            .contains($0.id)
                    }
                    reconcile(
                        profiles: stableProfiles,
                        processIdentityInspector:
                            evidence.inventory.inspectProcess,
                        browserDataProcessInspector:
                            evidence.inventory
                                .inspectBrowserDataProcess,
                        relayOwnerInspection: evidence.inventory.inspectPotentialRelayOwnerProcesses(),
                        expectedLeaseAnchors:
                            evidence.leaseAnchors.filter {
                                anchorValidation
                                    .matchingProfileIDs
                                    .contains($0.key)
                            }
                    )
                    let blockedProfileIDs =
                        anchorValidation.changedProfileIDs.union(
                            anchorValidation
                                .unavailableProfileIDs
                        ).union(anchorValidation.busyProfileIDs)
                    markReconciliationUnavailable(
                        profiles: profiles.filter {
                            blockedProfileIDs.contains($0.id)
                        }
                    )
                    if anchorValidation.unavailableProfileIDs.isEmpty,
                       !anchorValidation.busyProfileIDs.isEmpty {
                        lastError = "Другое действие с профилем ещё выполняется. Дождись его завершения и повтори проверку."
                    }
                }
            }
            reconcileTask = nil
            startQueuedInventoryReconcileIfNeeded(
                processInventoryProvider: processInventoryProvider
            )
        }
    }

    private func startQueuedInventoryReconcileIfNeeded(
        processInventoryProvider:
            @escaping @Sendable () -> BrowserProcessInventory
    ) {
        guard reconcileTask == nil,
              passiveObservationsEnabled,
              let queued = queuedReconcile
        else {
            return
        }
        queuedReconcile = nil
        startInventoryReconcile(
            profiles: queued.profiles,
            generation: reconcileGeneration,
            retryCount: queued.retryCount,
            processInventoryProvider: processInventoryProvider
        )
    }

    private func reconcile(
        profiles: [BrowserProfile],
        processIdentityInspector:
            (BrowserProcessLock) -> BrowserProcessIdentityInspection,
        browserDataProcessInspector: @escaping
            (URL) -> BrowserDataProcessInspection,
        relayOwnerInspection: BrowserDataProcessInspection,
        expectedLeaseAnchors:
            [UUID: BrowserLeaseInventoryAnchor]
    ) {
        externalStopTasks.values.forEach { $0.cancel() }
        externalStopTasks.removeAll()
        passiveObservationsEnabled = true
        cancelPassiveObservationTasks()
        if tombstoneRecoveryMessages.values.contains(
            where: { $0 == lastError }
        ) {
            lastError = nil
        }
        tombstoneRecoveryMessages.removeAll()
        externalLocks.removeAll()
        externalUnverifiedProfileIDs.removeAll()
        recoveryProfileIDs.removeAll()
        recoveryRecords.removeAll()
        pendingReconciliationProfileIDs.removeAll()
        runningProfileIDs = Set(
            processes.compactMap { key, process in
                process.isRunning ? key : nil
            }
        ).union(webKitBrowsers.keys).union(webKitHostClients.keys)
            .union(webKitHostStartingProfileIDs)

        for profile in profiles {
            reconcileProfile(
                profileID: profile.id,
                processIdentityInspector: processIdentityInspector,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                expectedLeaseAnchor:
                    expectedLeaseAnchors[profile.id]
            )
        }
    }

    func suspendPassiveObservations() {
        passiveObservationsEnabled = false
        reconcileGeneration &+= 1
        reconcileTask?.cancel()
        queuedReconcile = nil
        cancelPassiveObservationTasks()
    }

    private func cancelPassiveObservationTasks() {
        externalObservationTasks.values.forEach { $0.cancel() }
        externalObservationTasks.removeAll()
        recoveryObservationTasks.values.forEach { $0.cancel() }
        recoveryObservationTasks.removeAll()
        tombstoneObservationTasks.values.forEach { $0.cancel() }
        tombstoneObservationTasks.removeAll()
        passiveInventoryObservationTask?.cancel()
        passiveInventoryObservationTask = nil
    }

    nonisolated private static func captureReconcileEvidence(
        paths: AppPaths,
        profileIDs: [UUID],
        processInventoryProvider:
            @Sendable () -> BrowserProcessInventory
    ) -> BrowserProcessReconcileEvidence {
        var anchors: [UUID: BrowserLeaseInventoryAnchor] = [:]
        anchors.reserveCapacity(profileIDs.count)
        for profileID in profileIDs {
            anchors[profileID] = captureLeaseAnchor(
                paths: paths,
                profileID: profileID
            )
        }
        return BrowserProcessReconcileEvidence(
            leaseAnchors: anchors,
            inventory: processInventoryProvider()
        )
    }

    private func leaseAnchorValidation(
        _ expected: [UUID: BrowserLeaseInventoryAnchor]
    ) -> BrowserLeaseAnchorValidation {
        var validation = BrowserLeaseAnchorValidation()
        for (profileID, anchor) in expected {
            if anchor == .busy {
                validation.busyProfileIDs.insert(profileID)
                continue
            }
            guard anchor != BrowserLeaseInventoryAnchor.unavailable else {
                validation.unavailableProfileIDs.insert(profileID)
                continue
            }
            let current = Self.captureLeaseAnchor(
                paths: paths,
                profileID: profileID
            )
            if current == .busy {
                validation.busyProfileIDs.insert(profileID)
                continue
            }
            guard current != BrowserLeaseInventoryAnchor.unavailable else {
                validation.unavailableProfileIDs.insert(profileID)
                continue
            }
            guard current == anchor else {
                validation.changedProfileIDs.insert(profileID)
                continue
            }
            validation.matchingProfileIDs.insert(profileID)
        }
        return validation
    }

    private func markReconciliationUnavailable(
        profiles: [BrowserProfile]
    ) {
        let profileIDs = Set(profiles.map(\.id))
        pendingReconciliationProfileIDs.subtract(profileIDs)
        recoveryProfileIDs.formUnion(profileIDs)
        runningProfileIDs.formUnion(profileIDs)
        lastError =
            "NeAntik не смог безопасно проверить файлы запуска. Профили остаются заблокированными; проверь доступ к папке данных и повтори попытку."
    }

    nonisolated private static func captureLeaseAnchor(
        paths: AppPaths,
        profileID: UUID
    ) -> BrowserLeaseInventoryAnchor {
        do {
            return try paths.withProcessLockGuard(for: profileID) {
                let lockURL = paths.lockFile(for: profileID)
                let identity = try paths.privateFileEntryIdentity(
                    lockURL
                )
                let entry: BrowserLeaseEntryInventoryAnchor =
                    identity.map { .present($0) } ?? .missing
                guard identity != nil,
                      try paths.privateFileEntryKind(lockURL) == .regular,
                      let data = try? Data(contentsOf: lockURL),
                      let lock = try? decodeLock(data),
                      lock.phase == .starting,
                      let managerPID = lock.managerPID,
                      managerPID > 0
                else {
                    return BrowserLeaseInventoryAnchor(
                        entry: entry,
                        startingOwner: .notApplicable
                    )
                }
                return BrowserLeaseInventoryAnchor(
                    entry: entry,
                    startingOwner:
                        isProcessAlive(managerPID)
                            ? .alive(managerPID)
                            : .dead(managerPID)
                )
            }
        } catch is ProfileProcessBusyError {
            return .busy
        } catch {
            return .unavailable
        }
    }

    func processState(for profileID: UUID) -> BrowserProfileProcessState {
        if ephemeralCleanupPending.contains(profileID) { return .closing }
        if webKitMaintenanceProfileIDs.contains(profileID) { return .checking }
        if webKitHostStartingProfileIDs.contains(profileID) { return .checking }
        if webKitHostStopTasks[profileID] != nil { return .closing }
        if webKitBrowsers[profileID] != nil || webKitHostClients[profileID] != nil { return .managed }
        if let intent = managedClosingIntents[profileID], closingDeadlineIsCurrent(intent) {
            return .closing
        }
        if processes[profileID]?.isRunning == true {
            return .managed
        }
        if ephemeralCleanupFailures.contains(profileID) || recoveryProfileIDs.contains(profileID) {
            return .recoveryRequired
        }
        if externalUnverifiedProfileIDs.contains(profileID) {
            return .externalUnverified
        }
        if pendingReconciliationProfileIDs.contains(profileID) {
            return .checking
        }
        if !allowsExternalProcessSignaling &&
            externalLocks[profileID] != nil
        {
            return .externalManualOnly
        }
        if externalLocks[profileID] != nil {
            return .externalVerified
        }
        return runningProfileIDs.contains(profileID) ? .managed : .stopped
    }

    /// Configuration changes and deletion share the same stopped-process authority.
    func withVerifiedProfileDeletion<T>(profileID: UUID, _ operation: () throws -> T) throws -> T {
        try withVerifiedStoppedProfileOperation(profileID: profileID, operation)
    }

    func withVerifiedStoppedProfileOperation<T>(
        profileID: UUID,
        _ destructiveOperation: () throws -> T
    ) throws -> T {
        if ephemeralCleanupPending.contains(profileID) || ephemeralCleanupFailures.contains(profileID) ||
            webKitBrowsers[profileID] != nil || webKitHostClients[profileID] != nil ||
            webKitHostStartingProfileIDs.contains(profileID) || processes[profileID]?.isRunning == true {
            throw BrowserProfileDeletionBlockedError(
                reason: .managedProcess
            )
        }

        var destructiveOperationStarted = false
        do {
            return try paths.withProcessLockGuard(for: profileID) {
                switch try paths.privateFileEntryKind(
                    paths.profileDeletionTombstone(for: profileID)
                ) {
                case .regular, .unsafe:
                    throw BrowserProfileDeletedError()
                case .missing:
                    break
                }
                switch try paths.privateFileEntryKind(
                    paths.lockFile(for: profileID)
                ) {
                case .regular:
                    throw BrowserProfileDeletionBlockedError(
                        reason: .leasePresent
                    )
                case .unsafe:
                    throw BrowserProfileDeletionBlockedError(
                        reason: .unsafeLease
                    )
                case .missing:
                    break
                }

                switch browserDataProcessInspector(
                    paths.browserDataDirectory(for: profileID)
                ) {
                case .found:
                    throw BrowserProfileDeletionBlockedError(
                        reason: .browserDataInUse
                    )
                case .unknown:
                    throw BrowserProfileDeletionBlockedError(
                        reason: .inspectionUnavailable
                    )
                case .absent:
                    destructiveOperationStarted = true
                    return try destructiveOperation()
                }
            }
        } catch let error as BrowserProfileDeletionBlockedError {
            throw error
        } catch let error as BrowserProfileDeletedError {
            throw error
        } catch let error as ProfileProcessBusyError {
            throw error
        } catch {
            if destructiveOperationStarted {
                throw error
            }
            throw BrowserProfileDeletionBlockedError(
                reason: .inspectionUnavailable
            )
        }
    }

    /// System WebKit maintenance has UUID-store authority, not Chromium path
    /// inventory. Both cooperating-manager fences live through the native
    /// callback. Cancellation is effective only before dispatch.
    func clearWebKitCache(
        profile: BrowserProfile,
        operation: @escaping @MainActor (UUID) async -> Void = WebKitCacheMaintenance.clear
    ) async throws {
        guard profile.engine == .webkit else { throw WebKitCacheMaintenanceError.wrongEngine }
        guard !webKitQuitPending, processState(for: profile.id) == .stopped else {
            throw BrowserProfileDeletionBlockedError(reason: .managedProcess)
        }
        let activity = try ApplicationUpdateAdmission.shared.beginActivity()
        defer { ApplicationUpdateAdmission.shared.finishActivity(activity) }
        webKitMaintenanceProfileIDs.insert(profile.id)
        defer { webKitMaintenanceProfileIDs.remove(profile.id) }
        let savedPaths = paths
        let acquire = Task.detached(priority: .utility) {
            let process = try savedPaths.acquireProcessMaintenanceGuard(for: profile.id)
            do {
                try Task.checkCancellation()
                return (process, try savedPaths.acquireWebKitMetadataGuard(for: profile.id))
            } catch { process.release(); throw error }
        }
        let (process, metadata) = try await withTaskCancellationHandler {
            try await acquire.value
        } onCancel: { acquire.cancel() }
        defer { metadata.release(); process.release() }
        try Task.checkCancellation()
        guard webKitBrowsers[profile.id] == nil, webKitHostClients[profile.id] == nil,
              !webKitHostStartingProfileIDs.contains(profile.id), processes[profile.id]?.isRunning != true else {
            throw BrowserProfileDeletionBlockedError(reason: .managedProcess)
        }
        // No await between the final revision/authority check and dispatch.
        try ProfileStore.withValidatedLaunchSnapshot(profile, paths: paths) {
            try process.validateHeldFile(at: paths.lockGuardFile(for: profile.id))
            try metadata.validateHeldFile(at: paths.lockGuardFile(for: profile.id).appendingPathExtension("webkit"))
            switch try paths.privateFileEntryKind(paths.profileDeletionTombstone(for: profile.id)) {
            case .missing: break
            case .regular, .unsafe: throw BrowserProfileDeletedError()
            }
            switch try paths.privateFileEntryKind(paths.lockFile(for: profile.id)) {
            case .missing: break
            case .regular: throw BrowserProfileDeletionBlockedError(reason: .leasePresent)
            case .unsafe: throw BrowserProfileDeletionBlockedError(reason: .unsafeLease)
            }
        }
        try Task.checkCancellation()
        await operation(profile.id)
        // Never throw CancellationError here: the native API may have removed
        // caches already. It must finish before either fence can be released.
        do {
            try process.validateHeldFile(at: paths.lockGuardFile(for: profile.id))
            try metadata.validateHeldFile(at: paths.lockGuardFile(for: profile.id).appendingPathExtension("webkit"))
        } catch { throw WebKitCacheMaintenanceError.authorityChangedAfterCompletion }
    }

    /// UUID-store authority is distinct from Chromium BrowserData inventory.
    /// Cancellation can stop admission; after intent/native dispatch, retain
    /// both fences through the real callback and resumable finalization.
    func deleteClosedWebKitProfile(
        profileID: UUID, expected: BrowserProfile?, store: ProfileStore,
        operation: @escaping @MainActor (UUID) async throws -> Void = WebKitDataStoreRemoval.remove,
        afterNative: () throws -> Void = {},
        afterCommit: (UUID) throws -> Void
    ) async throws {
        guard expected == nil || expected?.engine == .webkit else { throw WebKitProfileDeletionError.wrongEngine }
        guard store.paths.rootDirectory.resolvingSymlinksInPath() == paths.rootDirectory.resolvingSymlinksInPath(),
              !webKitQuitPending, webKitBrowsers[profileID] == nil, webKitHostClients[profileID] == nil,
              !webKitHostStartingProfileIDs.contains(profileID), processes[profileID]?.isRunning != true,
              !webKitMaintenanceProfileIDs.contains(profileID) else { throw BrowserProfileDeletionBlockedError(reason: .managedProcess) }
        let activity = try ApplicationUpdateAdmission.shared.beginActivity()
        defer { ApplicationUpdateAdmission.shared.finishActivity(activity) }
        webKitMaintenanceProfileIDs.insert(profileID)
        defer { webKitMaintenanceProfileIDs.remove(profileID) }
        let savedPaths = paths
        let acquire = Task.detached(priority: .utility) {
            let process = try savedPaths.acquireProcessMaintenanceGuard(for: profileID)
            do {
                try Task.checkCancellation()
                return (process, try savedPaths.acquireWebKitMetadataGuard(for: profileID))
            } catch { process.release(); throw error }
        }
        let (process, metadata) = try await withTaskCancellationHandler { try await acquire.value } onCancel: { acquire.cancel() }
        defer { metadata.release(); process.release() }
        try Task.checkCancellation()
        func validateAuthority() throws {
            try process.validateHeldFile(at: paths.lockGuardFile(for: profileID))
            try metadata.validateHeldFile(at: paths.lockGuardFile(for: profileID).appendingPathExtension("webkit"))
            guard webKitBrowsers[profileID] == nil, webKitHostClients[profileID] == nil,
                  !webKitHostStartingProfileIDs.contains(profileID), processes[profileID]?.isRunning != true else {
                throw BrowserProfileDeletionBlockedError(reason: .managedProcess)
            }
            switch try paths.privateFileEntryKind(paths.lockFile(for: profileID)) {
            case .missing: break
            case .regular: throw BrowserProfileDeletionBlockedError(reason: .leasePresent)
            case .unsafe: throw BrowserProfileDeletionBlockedError(reason: .unsafeLease)
            }
        }
        try validateAuthority()
        var record = try store.prepareWebKitDeletion(profileID: profileID, expected: expected)
        let journal = WebKitProfileDeletionJournal(paths: paths)
        if record.stage == .prepared {
            // No await after the durable intent and before native dispatch.
            // A cancellation arriving now does not erase the irreversible fence.
            try validateAuthority()
            try journal.validateProfileDirectory(record)
            do { try await operation(profileID) }
            catch let error as WebKitProfileDeletionError { throw error }
            catch { throw WebKitProfileDeletionError.nativeFailed }
            do {
                try validateAuthority()
                record = try journal.advance(record, to: .dataRemoved)
            } catch { throw WebKitProfileDeletionError.changed }
            do { try afterNative() } catch { throw WebKitProfileDeletionError.interrupted }
        }
        try validateAuthority()
        do { try store.finalizeWebKitDeletion(record) }
        catch { throw WebKitProfileDeletionError.interrupted }
        do {
            try afterCommit(profileID)
            try paths.removeCredentialCleanupMarker(for: profileID)
        } catch { throw ProfileCredentialCleanupPendingError(cleanupError: error) }
    }

    /// Disk maintenance keeps process authority across awaits. Production
    /// inventory and the worker run off-main; unknown process evidence refuses
    /// admission. A UI snapshot is checked again before the worker starts.
    func withVerifiedStoppedProfileMaintenance<Result: Sendable>(
        profile: BrowserProfile,
        operation: @escaping @Sendable (StoppedProfileMaintenanceAuthority) throws -> Result
    ) async throws -> Result {
        let activity = try ApplicationUpdateAdmission.shared.beginActivity()
        defer { ApplicationUpdateAdmission.shared.finishActivity(activity) }
        guard processes[profile.id]?.isRunning != true else {
            throw BrowserProfileDeletionBlockedError(reason: .managedProcess)
        }
        let savedPaths = paths
        let acquire = Task.detached(priority: .utility) {
            try savedPaths.acquireProcessMaintenanceGuard(for: profile.id)
        }
        let lease = try await withTaskCancellationHandler { try await acquire.value } onCancel: { acquire.cancel() }
        defer { lease.release() }
        try Task.checkCancellation()
        guard processes[profile.id]?.isRunning != true else {
            throw BrowserProfileDeletionBlockedError(reason: .managedProcess)
        }
        let inspection: BrowserDataProcessInspection
        if let provider = processInventoryProvider {
            inspection = await Task.detached(priority: .utility) {
                provider().inspectBrowserDataProcess(savedPaths.browserDataDirectory(for: profile.id))
            }.value
        } else {
            // Only injected test managers omit the production inventory.
            inspection = browserDataProcessInspector(paths.browserDataDirectory(for: profile.id))
        }
        switch inspection {
        case .found: throw BrowserProfileDeletionBlockedError(reason: .browserDataInUse)
        case .unknown: throw BrowserProfileDeletionBlockedError(reason: .inspectionUnavailable)
        case .absent: break
        }
        let check = Task.detached(priority: .utility) {
            switch try savedPaths.privateFileEntryKind(savedPaths.profileDeletionTombstone(for: profile.id)) {
            case .missing: break
            case .regular, .unsafe: throw BrowserProfileDeletedError()
            }
            switch try savedPaths.privateFileEntryKind(savedPaths.lockFile(for: profile.id)) {
            case .missing: break
            case .regular: throw BrowserProfileDeletionBlockedError(reason: .leasePresent)
            case .unsafe: throw BrowserProfileDeletionBlockedError(reason: .unsafeLease)
            }
        }
        try await check.value
        try Task.checkCancellation()
        if validatesPersistedProfiles {
            try ProfileStore.withValidatedLaunchSnapshot(profile, paths: paths) {}
        }
        let provider = processInventoryProvider
        let authority = StoppedProfileMaintenanceAuthority(browserData: savedPaths.browserDataDirectory(for: profile.id)) {
            try lease.validateHeldFile(at: savedPaths.lockGuardFile(for: profile.id))
            if let provider {
                switch provider().inspectBrowserDataProcess(savedPaths.browserDataDirectory(for: profile.id)) {
                case .found: throw BrowserProfileDeletionBlockedError(reason: .browserDataInUse)
                case .unknown: throw BrowserProfileDeletionBlockedError(reason: .inspectionUnavailable)
                case .absent: break
                }
            }
            switch try savedPaths.privateFileEntryKind(savedPaths.profileDeletionTombstone(for: profile.id)) {
            case .missing: break
            case .regular, .unsafe: throw BrowserProfileDeletedError()
            }
            switch try savedPaths.privateFileEntryKind(savedPaths.lockFile(for: profile.id)) {
            case .missing: break
            case .regular: throw BrowserProfileDeletionBlockedError(reason: .leasePresent)
            case .unsafe: throw BrowserProfileDeletionBlockedError(reason: .unsafeLease)
            }
        }
        defer { authority.invalidate() }
        let worker = Task.detached(priority: .utility) {
            try authority.validate(browserData: savedPaths.browserDataDirectory(for: profile.id))
            return try operation(authority)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    /// Recovery deliberately does not decode pending metadata. It acquires
    /// process authority first and checks both journal-bound directory names.
    /// The transaction then revalidates its immutable intent under metadata
    /// guard. A found or unknown process, tombstone or lease refuses admission.
    func withVerifiedStoppedProfileRestore<Result: Sendable>(
        profileID: UUID, retainedTree: URL,
        operation: @escaping @Sendable (StoppedProfileRestoreAuthority) throws -> Result
    ) async throws -> Result {
        let activity = try ApplicationUpdateAdmission.shared.beginActivity()
        defer { ApplicationUpdateAdmission.shared.finishActivity(activity) }
        let savedPaths = paths
        let parent = savedPaths.profileDirectory(for: profileID)
        guard retainedTree.deletingLastPathComponent() == parent,
              retainedTree.lastPathComponent.hasPrefix(".neantik-backup-restore-"),
              !retainedTree.lastPathComponent.contains("/") else { throw BrowserDataRestoreError.authorityRequired }
        guard processes[profileID]?.isRunning != true else { throw BrowserProfileDeletionBlockedError(reason: .managedProcess) }
        let acquire = Task.detached(priority: .utility) { try savedPaths.acquireProcessMaintenanceGuard(for: profileID) }
        let lease = try await withTaskCancellationHandler { try await acquire.value } onCancel: { acquire.cancel() }
        var transferred = false
        defer { if !transferred { lease.release() } }
        try Task.checkCancellation()
        guard processes[profileID]?.isRunning != true else { throw BrowserProfileDeletionBlockedError(reason: .managedProcess) }
        guard let provider = processInventoryProvider else { throw BrowserProfileDeletionBlockedError(reason: .inspectionUnavailable) }
        let inspect: @Sendable () throws -> Void = {
            try lease.validateHeldFile(at: savedPaths.lockGuardFile(for: profileID))
            let inventory = provider()
            switch inventory.inspectOtherManagerProcesses() {
            case .found: throw BrowserDataRestoreError.authorityRequired
            case .unknown: throw BrowserProfileDeletionBlockedError(reason: .inspectionUnavailable)
            case .absent: break
            }
            for root in [savedPaths.browserDataDirectory(for: profileID), retainedTree] {
                let state = inventory.inspectBrowserDataProcess(root)
                switch state {
                case .found: throw BrowserProfileDeletionBlockedError(reason: .browserDataInUse)
                case .unknown: throw BrowserProfileDeletionBlockedError(reason: .inspectionUnavailable)
                case .absent: break
                }
            }
            switch try savedPaths.privateFileEntryKind(savedPaths.profileDeletionTombstone(for: profileID)) {
            case .missing: break
            case .regular, .unsafe: throw BrowserProfileDeletedError()
            }
            switch try savedPaths.privateFileEntryKind(savedPaths.lockFile(for: profileID)) {
            case .missing: break
            case .regular: throw BrowserProfileDeletionBlockedError(reason: .leasePresent)
            case .unsafe: throw BrowserProfileDeletionBlockedError(reason: .unsafeLease)
            }
        }
        let authority = StoppedProfileRestoreAuthority(profileID: profileID, retainedTree: retainedTree, paths: savedPaths, lease: lease, inspection: inspect)
        transferred = true
        defer { authority.invalidate() }
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            try authority.validate(paths: savedPaths)
            return try operation(authority)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private func reconcileProfile(profileID: UUID) {
        reconcileProfile(
            profileID: profileID,
            processIdentityInspector: processIdentityInspector,
            browserDataProcessInspector: browserDataProcessInspector,
            relayOwnerInspection: potentialRelayOwnerInspector(),
            expectedLeaseAnchor: nil
        )
    }

    private func reconcileProfile(
        profileID: UUID,
        processIdentityInspector:
            (BrowserProcessLock) -> BrowserProcessIdentityInspection,
        browserDataProcessInspector: @escaping
            (URL) -> BrowserDataProcessInspection,
        relayOwnerInspection: BrowserDataProcessInspection,
        expectedLeaseAnchor: BrowserLeaseInventoryAnchor?
    ) {
        defer { refreshManagedClosingIntent(profileID: profileID) }
        if webKitHostClients[profileID] != nil || webKitHostStartingProfileIDs.contains(profileID) {
            pendingReconciliationProfileIDs.remove(profileID)
            runningProfileIDs.insert(profileID)
            return
        }
        if webKitBrowsers[profileID] != nil {
            pendingReconciliationProfileIDs.remove(profileID)
            runningProfileIDs.insert(profileID)
            return
        }
        // An async relay preparation owns a durable starting lease before
        // creating Process. Passive reconciliation must not adopt it as an
        // external recovery session while its own task is still responsible.
        if let token = pendingRelayLaunchTokens[profileID],
           managedLeaseOwners[profileID] == token, processes[profileID] == nil { return }
        if !unconfirmedRelayOwnersAreAbsent(profileID: profileID) {
            registerRecovery(profileID: profileID, lockURL: paths.lockFile(for: profileID),
                expectedBrowserDataDirectory: paths.browserDataDirectory(for: profileID),
                removableSnapshot: try? Data(contentsOf: paths.lockFile(for: profileID)),
                blockingManagerPID: nil, deferInitialResolution: true,
                message: "Не удалось подтвердить остановку прокси. Повторный запуск заблокирован до безопасной проверки.")
            return
        }
        tombstoneObservationTasks[profileID]?.cancel()
        tombstoneObservationTasks.removeValue(forKey: profileID)
        if let message = tombstoneRecoveryMessages.removeValue(
            forKey: profileID
        ), lastError == message {
            lastError = nil
        }
        externalStopTasks[profileID]?.cancel()
        externalStopTasks.removeValue(forKey: profileID)
        externalObservationTasks[profileID]?.cancel()
        externalObservationTasks.removeValue(forKey: profileID)
        recoveryObservationTasks[profileID]?.cancel()
        recoveryObservationTasks.removeValue(forKey: profileID)
        externalLocks.removeValue(forKey: profileID)
        externalUnverifiedProfileIDs.remove(profileID)
        recoveryProfileIDs.remove(profileID)
        recoveryRecords.removeValue(forKey: profileID)
        if processes[profileID]?.isRunning != true {
            runningProfileIDs.remove(profileID)
        }

        let profileDirectory = paths.profileDirectory(for: profileID)
        let browserDataDirectory = paths.browserDataDirectory(for: profileID)
        let lockURL = paths.lockFile(for: profileID)
        do {
            let tombstoneKind = try paths.withProcessLockGuard(
                for: profileID
            ) {
                try paths.privateFileEntryKind(
                    paths.profileDeletionTombstone(for: profileID)
                )
            }
            if tombstoneKind != .missing {
                let webKitDeletion = (try? WebKitProfileDeletionJournal(paths: paths).load(for: profileID)) != nil
                let message = webKitDeletion
                    ? "Удаление WebKit ещё не завершено. Запуск заблокирован; открой восстановление удаления в менеджере. Данные сайтов уже могли быть удалены."
                    : "Удаление этого профиля не было завершено безопасно. Запуск заблокирован; проверь Корзину macOS или обратись в поддержку."
                recoveryProfileIDs.insert(profileID)
                runningProfileIDs.insert(profileID)
                tombstoneRecoveryMessages[profileID] = message
                lastError = message
                observeDeletionTombstone(profileID: profileID)
                return
            }
        } catch {
            let message =
                "Не удалось проверить состояние удаления профиля. Запуск заблокирован для защиты данных."
            recoveryProfileIDs.insert(profileID)
            runningProfileIDs.insert(profileID)
            tombstoneRecoveryMessages[profileID] = message
            lastError = message
            observeDeletionTombstone(profileID: profileID)
            return
        }

        do {
            try paths.validatePrivateDirectory(profileDirectory)
        } catch {
            guard !Self.isMissingPathError(error) else {
                return
            }
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: nil,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Папка данных профиля не прошла проверку безопасности. Профиль заблокирован, чтобы не повредить данные браузера."
            )
            return
        }

        let readResult: BrowserLeaseReadResult
        do {
            readResult = try readLeaseEntry(
                profileID: profileID,
                lockURL: lockURL
            )
        } catch {
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: nil,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Файл состояния запуска недоступен. Профиль заблокирован до безопасной проверки."
            )
            return
        }
        if let expectedLeaseAnchor {
            let observedEntry = readResult.identity.map {
                BrowserLeaseEntryInventoryAnchor.present($0)
            } ?? .missing
            guard observedEntry == expectedLeaseAnchor.entry else {
                recoveryProfileIDs.insert(profileID)
                runningProfileIDs.insert(profileID)
                lastError =
                    "Файл состояния запуска изменился во время проверки. Повторный запуск заблокирован; вернись в NeAntik и повтори проверку."
                return
            }
        }

        let data: Data
        switch readResult.entry {
        case .missing:
            return
        case .unsafe:
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: nil,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Файл состояния запуска имеет небезопасный тип. NeAntik не будет запускать этот профиль повторно."
            )
            return
        case .unreadable:
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: nil,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Файл состояния запуска нельзя прочитать. Профиль заблокирован до безопасной проверки."
            )
            return
        case let .data(value):
            data = value
        }

        let lock: BrowserProcessLock
        do {
            lock = try Self.decodeLock(data)
        } catch {
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: data,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Файл состояния запуска повреждён. NeAntik проверяет, закрыт ли браузер, прежде чем разблокировать профиль."
            )
            return
        }

        let expectedPath =
            browserDataDirectory.standardizedFileURL.path
        guard lock.schemaVersion >= 1,
              lock.schemaVersion <= BrowserProcessLock.currentSchemaVersion,
              lock.relay == nil || lock.relay?.profileID == profileID,
              lock.pendingRelayOwner == nil || lock.pendingRelayOwner?.profileID == profileID,
              URL(fileURLWithPath: lock.browserDataPath)
                .standardizedFileURL.path == expectedPath
        else {
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: data,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Файл состояния запуска не соответствует этому профилю. Профиль остаётся заблокированным для защиты данных."
            )
            return
        }

        if lock.phase == .starting {
            if case .alive = expectedLeaseAnchor?.startingOwner {
                registerRecovery(
                    profileID: profileID,
                    lockURL: lockURL,
                    expectedBrowserDataDirectory:
                        browserDataDirectory,
                    removableSnapshot: data,
                    blockingManagerPID: lock.managerPID,
                    startingCreatedAt: lock.createdAt,
                    browserDataProcessInspector:
                        browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                    deferInitialResolution: true,
                    message:
                        "Другой экземпляр NeAntik начал запуск этого профиля. NeAntik проверяет браузер и прокси; профиль разблокируется автоматически после проверки."
                )
                return
            }
            let blockingManagerPID: pid_t?
            if let managerPID = lock.managerPID,
               processLivenessValidator(managerPID)
            {
                blockingManagerPID = managerPID
            } else {
                blockingManagerPID = nil
            }
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: data,
                blockingManagerPID: blockingManagerPID,
                startingCreatedAt: lock.createdAt,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Другой экземпляр NeAntik начал запуск этого профиля. NeAntik проверяет браузер и прокси; профиль разблокируется автоматически после проверки."
            )
            return
        }

        guard lock.pid > 0 else {
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: data,
                blockingManagerPID: nil,
                browserDataProcessInspector:
                    browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                message:
                    "Файл состояния запуска содержит неверный процесс. Профиль остаётся заблокированным до безопасной проверки."
            )
            return
        }

        switch processIdentityInspector(lock) {
        case .expected:
            externalLocks[profileID] = lock
            runningProfileIDs.insert(profileID)
            observeExternalProcess(
                profileID: profileID,
                lock: lock
            )
        case .unknown:
            externalLocks[profileID] = lock
            externalUnverifiedProfileIDs.insert(profileID)
            runningProfileIDs.insert(profileID)
            lastError =
                "NeAntik не смог безопасно проверить уже запущенный браузер. Профиль остаётся заблокированным до завершения процесса."
            observeExternalProcess(
                profileID: profileID,
                lock: lock
            )
        case .unrelated:
            switch browserDataProcessInspector(browserDataDirectory) {
            case .absent:
                if !removeLockIfSnapshotMatches(
                    profileID: profileID,
                    lockURL: lockURL,
                    snapshot: data,
                    expectedIdentity: readResult.identity
                ) {
                    registerRecovery(
                        profileID: profileID,
                        lockURL: lockURL,
                        expectedBrowserDataDirectory: browserDataDirectory,
                        removableSnapshot: data,
                        blockingManagerPID: nil,
                        browserDataProcessInspector:
                            browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                        message:
                            "Файл состояния запуска изменился во время проверки. Профиль остаётся заблокированным."
                    )
                }
            case .found, .unknown:
                registerRecovery(
                    profileID: profileID,
                    lockURL: lockURL,
                    expectedBrowserDataDirectory: browserDataDirectory,
                    removableSnapshot: data,
                    blockingManagerPID: nil,
                    browserDataProcessInspector:
                        browserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection,
                    message:
                        "NeAntik не может доказать, что данные профиля свободны. Повторный запуск заблокирован."
                )
            }
        }
    }

    /// UI and MCP share one authenticated relay path for all proxy protocols.
    /// HTTPS upstream uses macOS default TLS trust before any credentials are
    /// enqueued; a trust/auth failure never retries as plaintext or Direct.
    func launchUserProfile(profile: BrowserProfile, runtime: BrowserRuntime,
                           preparationReceipt: BrowserLaunchPreparationReceipt?, keychain: KeychainStore,
                           target: BrowserUserLaunchTarget = .profileStart,
                           purpose: BrowserLaunchPurpose = .normal,
                           loopbackQAGrant: LoopbackQALaunchGrant? = nil) async throws {
        if case let .loopbackQA(httpProxyPort) = purpose {
            guard let loopbackQAGrant,
                  loopbackQALaunchGrants[loopbackQAGrant.id] == loopbackQAGrant,
                  loopbackQAGrant.profileID == profile.id,
                  loopbackQAGrant.profileRevision == profile.revision,
                  loopbackQAGrant.proxyPort == httpProxyPort,
                  loopbackQALoopbackProxyPort == httpProxyPort,
                  httpProxyPort != 0,
                  let proxy = profile.proxy, proxy.kind == .http,
                  proxy.host == "127.0.0.1", UInt16(exactly: proxy.port) == httpProxyPort,
                  proxy.username.isEmpty, profile.engine == .chromium,
                  profile.startURL == "about:blank", target == .profileStart,
                  preparationReceipt == nil else { throw NeAntikError.invalidProxy }
            loopbackQALaunchGrants[loopbackQAGrant.id] = nil
            try launch(profile: profile, runtime: runtime, startURLOverride: URL(string: "about:blank"), purpose: purpose)
            return
        }
        guard loopbackQAGrant == nil else { throw NeAntikError.invalidProxy }
        if let plan = target.routeProbePlan {
            try plan.validate()
            guard let proxy = profile.proxy, !proxy.username.isEmpty else {
                throw NeAntikError.runtimeValidationFailed("Проверка маршрута пока доступна только для прокси с авторизацией через локальный relay.")
            }
        }
        if let proxy = profile.proxy, !proxy.username.isEmpty {
            guard let preparationReceipt else { throw NeAntikError.proxyPreparationRequired }
            try await launchWithAuthenticatedRelay(profile: profile, runtime: runtime,
                                                   preparationReceipt: preparationReceipt, keychain: keychain, target: target)
        } else {
            try launch(profile: profile, runtime: runtime, preparationReceipt: preparationReceipt, startURLOverride: target.startURLOverride)
        }
    }

    func issueLoopbackQALaunchGrant(for profile: BrowserProfile) throws -> LoopbackQALaunchGrant {
        guard let port = loopbackQALoopbackProxyPort,
              let proxy = profile.proxy, proxy.kind == .http,
              proxy.host == "127.0.0.1", UInt16(exactly: proxy.port) == port,
              proxy.username.isEmpty, profile.engine == .chromium,
              profile.startURL == "about:blank", !profile.isArchived else {
            throw NeAntikError.invalidProxy
        }
        let grant = LoopbackQALaunchGrant(id: UUID(), profileID: profile.id,
            profileRevision: profile.revision, proxyPort: port)
        loopbackQALaunchGrants[grant.id] = grant
        return grant
    }

    /// Starting ownership is
    /// acquired before either Keychain/IPC await. Browser sockets remain held
    /// until the running lease is durable and the parent commits activation.
    func launchWithAuthenticatedRelay(
        profile: BrowserProfile, runtime: BrowserRuntime,
        preparationReceipt: BrowserLaunchPreparationReceipt,
        keychain: KeychainStore, target: BrowserUserLaunchTarget = .profileStart
    ) async throws {
        try BrowserLaunchPolicy.validatePrivacyPolicy(profile, runtime: runtime)
        try BrowserLaunchPolicy.validateFontPolicy(profile, runtime: runtime)
        try target.routeProbePlan?.validate()
        try launchAdmission.requireSafePressure()
        guard let proxy = profile.proxy, proxy.isValid, !proxy.username.isEmpty,
              !profile.isArchived, !runningProfileIDs.contains(profile.id),
              preparedRelayLaunches[profile.id] == nil,
              preparationReceipt.authorizes(profile), let managerExecutable = Bundle.main.executableURL
        else { throw NeAntikError.invalidProxy }
        let inspectionTask = Task.detached(priority: .utility) {
            BrowserRuntimeInspector.inspect(executableURL: runtime.executableURL)
        }
        let inspection = await withTaskCancellationHandler(operation: { await inspectionTask.value }, onCancel: { inspectionTask.cancel() })
        try Task.checkCancellation()
        guard inspection.codeSignatureValid == true, inspection.supportsAppleSilicon,
              inspection.version == runtime.inspection.version, let version = inspection.version,
              let executableHash = inspection.executableSHA256, let frameworkHash = inspection.frameworkSHA256
        else { throw NeAntikError.runtimeValidationFailed("Не удалось подтвердить движок для прокси.") }
        let dataDirectory = paths.browserDataDirectory(for: profile.id), token = UUID()
        let provisional = BrowserProcessLock(pid: 0, executablePath: runtime.executableURL.standardizedFileURL.path,
            browserDataPath: dataDirectory.standardizedFileURL.path, createdAt: Date(),
            schemaVersion: BrowserProcessLock.currentSchemaVersion, ownerToken: token, managerPID: getpid(), phase: .starting)
        do {
            try acquireLease(provisional, profileID: profile.id, at: paths.lockFile(for: profile.id),
                browserDataDirectory: dataDirectory, expectedProfile: validatesPersistedProfiles ? profile : nil)
        } catch where Self.isExistingPathError(error) {
            reconcileProfile(profileID: profile.id)
            guard !runningProfileIDs.contains(profile.id) else { throw NeAntikError.profileAlreadyRunning }
            try acquireLease(provisional, profileID: profile.id, at: paths.lockFile(for: profile.id),
                browserDataDirectory: dataDirectory, expectedProfile: validatesPersistedProfiles ? profile : nil)
        }
        managedLeaseOwners[profile.id] = token; managedBrowserDataDirectories[profile.id] = dataDirectory
        pendingRelayLaunchTokens[profile.id] = token
        var owner: ProxyRelayOwnerClient?
        defer {
            if pendingRelayLaunchTokens[profile.id] == token { pendingRelayLaunchTokens[profile.id] = nil }
            if preparedRelayLaunches[profile.id]?.lock.ownerToken == token { preparedRelayLaunches[profile.id] = nil }
        }
        do {
            let passwordTask = Task.detached(priority: .utility) { try keychain.proxyPassword(profileID: profile.id) }
            let savedPassword = try await withTaskCancellationHandler(operation: { try await passwordTask.value }, onCancel: { passwordTask.cancel() })
            try Task.checkCancellation()
            guard let password = savedPassword else { throw NeAntikError.invalidProxy }
            var bootstrap = ProxyRelayOwnerProtocol.Bootstrap(schemaVersion: 1, nonce: UUID(), profileID: profile.id,
                sessionGeneration: token, profileRevision: profile.revision, kind: proxy.kind, host: proxy.host, port: proxy.port,
                username: proxy.username, password: password, runtimeVersion: version,
                runtimeExecutableSHA256: executableHash, runtimeFrameworkSHA256: frameworkHash,
                configurationSHA256: ProxyRelayOwnerProtocol.Bootstrap.configurationDigest(profileID: profile.id,
                    revision: profile.revision, kind: proxy.kind, host: proxy.host, port: proxy.port, username: proxy.username))
            bootstrap.routeProbe = target.routeProbePlan
            #if DEBUG
            if let anchor = relayQualificationAnchorDER {
                guard Bundle.main.bundleIdentifier == "app.neantik.desktop.relay-qualification",
                      proxy.kind == .https, proxy.host == "localhost"
                else { throw ProxyRelayOwnerProtocol.Failure.invalidBootstrap }
                bootstrap.qualificationAnchorDER = anchor
            }
            #endif
            let relayPaths = paths
            let prepared = try await ProxyRelayOwnerClient.prepare(executable: managerExecutable, bootstrap: bootstrap,
                registerChild: { fence in try fence.persist(paths: relayPaths, expected: provisional) })
            owner = prepared; try Task.checkCancellation()
            let relayReceipt = ProxyRelayLeaseReceipt(profileID: profile.id, sessionGeneration: token, ownerPID: prepared.processID,
                ownerStartSeconds: prepared.processIdentity.generation.startSeconds,
                ownerStartMicroseconds: prepared.processIdentity.generation.startMicroseconds, ownerUID: prepared.processIdentity.userID,
                loopbackPort: prepared.port, runtimeExecutableSHA256: executableHash,
                runtimeFrameworkSHA256: frameworkHash, configurationSHA256: bootstrap.configurationSHA256)
            try relayReceipt.validate(ownerToken: token)
            let ownedStarting = BrowserProcessLock(pid: 0, executablePath: provisional.executablePath,
                browserDataPath: provisional.browserDataPath, createdAt: provisional.createdAt,
                schemaVersion: 3, ownerToken: token, managerPID: getpid(), phase: .starting, relay: relayReceipt)
            try writeOwnedLease(ownedStarting, profileID: profile.id, ownerToken: token, at: paths.lockFile(for: profile.id))
            preparedRelayLaunches[profile.id] = PreparedRelayLaunch(profile: profile, executableURL: runtime.executableURL,
                lock: try Self.decodeLock(Self.encodeLock(ownedStarting)), port: prepared.port,
                routePolicySHA256: target.routeProbePlan?.policySHA256)
            #if DEBUG
            let fixtureArguments = ProxyRelayOwnerQualification.browserArguments(paths: paths)
            #else
            let fixtureArguments: [String] = []
            #endif
            try launch(profile: profile, runtime: runtime, preparationReceipt: preparationReceipt, additionalArguments: fixtureArguments, startURLOverride: try target.startURLOverride(relayPort: prepared.port))
            guard let process = processes[profile.id], process.isRunning else { throw NeAntikError.processLaunchFailed("") }
            try await prepared.bind(browserPID: process.processIdentifier)
            try Task.checkCancellation()
            // launch() has already committed its running lease. Recheck that
            // no termination/reconcile replaced it across the binding await.
            guard let receipt = managedSessionReceipts[profile.id], receipt.generation == token,
                  receipt.matches(try ManagedSessionLeaseReader.read(paths: paths, profileID: profile.id)), process.isRunning
            else { throw NeAntikError.processLaunchFailed("") }
            #if DEBUG
            try await ProxyRelayOwnerQualification.pauseBeforeActivationIfRequested(process: process, owner: prepared, runtime: inspection, paths: paths)
            try ProxyRelayOwnerQualification.mutateBeforeActivationIfRequested(profile: profile, paths: paths)
            #endif
            guard preparationReceipt.authorizes(profile) else { throw NeAntikError.invalidProxy }
            try await prepared.activate(profile: validatesPersistedProfiles ? profile : nil,
                                        paths: validatesPersistedProfiles ? paths : nil,
                                        expectedLease: validatesPersistedProfiles ? receipt.lock : nil)
            try Task.checkCancellation()
            #if DEBUG
            try await ProxyRelayOwnerQualification.terminateAfterActivationIfRequested(process: process, paths: paths)
            #endif
            // The activation await can resume after stop/termination consumed
            // this session. Never publish success or retain a stale owner then.
            guard process.isRunning, processes[profile.id] === process,
                  managedLeaseOwners[profile.id] == token,
                  let currentReceipt = managedSessionReceipts[profile.id], currentReceipt.generation == token,
                  currentReceipt.lock == receipt.lock else { throw NeAntikError.processLaunchFailed("") }
            try paths.withProcessLockGuard(for: profile.id) {
                guard currentReceipt.matches(try ManagedSessionLeaseReader.read(paths: paths, profileID: profile.id))
                else { throw NeAntikError.processLaunchFailed("") }
            }
            activeRelayOwners[profile.id] = prepared
        } catch {
            let cleanupConfirmed: Bool
            if let owner { cleanupConfirmed = await owner.abandon() }
            else { cleanupConfirmed = (error as? ProxyRelayOwnerClient.Failure)?.requiresCleanupRecovery != true }
            if !cleanupConfirmed, let owner { activeRelayOwners[profile.id] = owner }
            if managedLeaseOwners[profile.id] == token {
                if processes[profile.id]?.isRunning == true { stop(profileID: profile.id) }
                else if cleanupConfirmed {
                    removeLockIfOwned(profileID: profile.id, ownerToken: token)
                    managedLeaseOwners[profile.id] = nil; managedBrowserDataDirectories[profile.id] = nil
                }
            }
            guard cleanupConfirmed else {
                if let fence = (error as? ProxyRelayOwnerClient.Failure)?.pendingFence {
                    await retainUnconfirmedRelayStartup(fence, expectedLease: provisional)
                }
                let message = "Не удалось подтвердить остановку прокси. Профиль заблокирован; закрой его браузер и перезапусти NeAntik."
                registerRecovery(profileID: profile.id, lockURL: paths.lockFile(for: profile.id),
                    expectedBrowserDataDirectory: dataDirectory,
                    removableSnapshot: currentLeaseSnapshot(profileID: profile.id, managedOwner: token, externalLock: nil),
                    blockingManagerPID: nil, cleanupAuthority: .managedOwner(token),
                    deferInitialResolution: true, message: message)
                throw ProxyRelayOwnerClient.Failure.cleanupUnconfirmed((error as? ProxyRelayOwnerClient.Failure)?.pendingFence)
            }
            if error is CancellationError { throw CancellationError() }
            if error is BrowserStartLeaseSupersededError { throw error }
            throw NeAntikError.processLaunchFailed("")
        }
    }

    private func unconfirmedRelayOwnersAreAbsent(profileID: UUID) -> Bool {
        let owned = unconfirmedRelayOwnerFences.filter { $0.value.profileID == profileID }
        guard owned.values.allSatisfy({ $0.ownerIsAbsent(inspect: ProxyRelaySocketOwnerInspector.processIdentity,
                                                      isAlive: processLivenessValidator) }) else { return false }
        for token in owned.keys { unconfirmedRelayOwnerFences[token] = nil }
        return true
    }

    /// Preserve cleanup ownership even when the pre-secret durable write
    /// fails. A transient failure is retried; recovery never assumes absence.
    func retainUnconfirmedRelayStartup(_ fence: ProxyRelayPendingOwnerFence, expectedLease: BrowserProcessLock) async {
        guard expectedLease.phase == .starting, expectedLease.pid == 0,
              expectedLease.ownerToken == fence.sessionGeneration,
              expectedLease.browserDataPath == paths.browserDataDirectory(for: fence.profileID).standardizedFileURL.path,
              (try? fence.validate(ownerToken: expectedLease.ownerToken)) != nil else { return }
        unconfirmedRelayOwnerFences[fence.sessionGeneration] = fence
        let relayPaths = paths
        _ = try? await Task.detached { try fence.persist(paths: relayPaths, expected: expectedLease) }.value
    }

    #if DEBUG
    private var relayQualificationAnchorDER: Data?
    func relayQualificationSetTLS(anchorDER: Data) throws {
        guard Bundle.main.bundleIdentifier == "app.neantik.desktop.relay-qualification",
              CommandLine.arguments.count == 2, CommandLine.arguments[1] == ProxyRelayOwnerQualification.argument,
              paths.rootDirectory.lastPathComponent.hasPrefix("neantik-relay-owner-qualification-")
        else { throw ProxyRelayOwnerProtocol.Failure.invalidBootstrap }
        _ = try ProxyRelayTLSQualification.Configuration(anchorDER: anchorDER)
        relayQualificationAnchorDER = anchorDER
    }
    func relayQualificationHasAdopted(profileID: UUID) -> Bool {
        Bundle.main.bundleIdentifier == "app.neantik.desktop.relay-qualification" && reconcileTask == nil &&
            externalLocks[profileID] != nil && !externalUnverifiedProfileIDs.contains(profileID) && runningProfileIDs.contains(profileID)
    }
    func relayQualificationReceipt(profileID: UUID) -> (browserPID: pid_t, ownerPID: pid_t, port: UInt16)? {
        guard Bundle.main.bundleIdentifier == "app.neantik.desktop.relay-qualification",
              let browser = processes[profileID], browser.isRunning, let owner = activeRelayOwners[profileID]
        else { return nil }
        return (browser.processIdentifier, owner.processID, owner.port)
    }
    #endif

    func launch(
        profile: BrowserProfile,
        runtime: BrowserRuntime,
        preparationReceipt: BrowserLaunchPreparationReceipt? = nil,
        additionalArguments: [String] = [],
        startURLOverride: URL? = nil,
        browserDataDirectoryOverride: URL? = nil,
        fingerprintAuditReservation:
            FingerprintAuditLaunchReservation? = nil,
        purpose: BrowserLaunchPurpose = .normal
    ) throws {
        guard !ephemeralQuitPending else { throw NeAntikError.processLaunchFailed("") }
        guard profile.engine == .chromium else { throw NeAntikError.invalidProfile }
        try BrowserLaunchPolicy.validatePrivacyPolicy(profile, runtime: runtime)
        try BrowserLaunchPolicy.validateFontPolicy(profile, runtime: runtime)
        try launchAdmission.requireSafePressure()
        guard !runningProfileIDs.contains(profile.id),
              !ephemeralCleanupPending.contains(profile.id),
              !ephemeralCleanupFailures.contains(profile.id) else {
            throw NeAntikError.profileAlreadyRunning
        }
        guard profile.proxy?.isValid != false else {
            throw NeAntikError.invalidProxy
        }
        // Normal authenticated routes require the prepared owned relay.
        // Preserve the existing bounded loopback-target HTTP(S) audit path.
        if profile.proxy?.username.isEmpty == false,
           (purpose == .normal || profile.proxy?.kind == .socks5),
           preparedRelayLaunches[profile.id] == nil { throw NeAntikError.invalidProxy }
        guard !profile.isArchived else {
            throw NeAntikError.profileArchived
        }
        if profile.proxy != nil, purpose == .normal {
            guard let preparationReceipt,
                  preparationReceipt.authorizes(profile),
                  consumedProxyPreparationKeys.insert(
                    preparationReceipt.consumptionKey
                  ).inserted
            else {
                throw NeAntikError.proxyPreparationRequired
            }
        }
        if case let .loopbackQA(httpProxyPort) = purpose {
            guard loopbackQALoopbackProxyPort == httpProxyPort, httpProxyPort != 0,
                  let proxy = profile.proxy, proxy.kind == .http,
                  proxy.host == "127.0.0.1", UInt16(exactly: proxy.port) == httpProxyPort,
                  proxy.username.isEmpty, profile.startURL == "about:blank",
                  startURLOverride?.absoluteString == "about:blank",
                  browserDataDirectoryOverride == nil,
                  fingerprintAuditReservation == nil,
                  additionalArguments.isEmpty else { throw NeAntikError.invalidProxy }
        }
        let browserDataDirectory =
            browserDataDirectoryOverride ??
            paths.browserDataDirectory(for: profile.id)
        let ownsFreshFingerprintAuditDirectory: Bool
        let fingerprintDirectoryCustody: FingerprintAuditDirectoryCustody?
        switch purpose {
        case .normal:
            guard fingerprintAuditReservation == nil else {
                throw NeAntikError.fingerprintAuditFailed(
                    "Резерв проверки нельзя использовать для обычного запуска."
                )
            }
            ownsFreshFingerprintAuditDirectory = false
            fingerprintDirectoryCustody = nil
        case let .loopbackQA(httpProxyPort):
            guard loopbackQALoopbackProxyPort == httpProxyPort, httpProxyPort != 0,
                  browserDataDirectoryOverride == nil,
                  fingerprintAuditReservation == nil,
                  additionalArguments.isEmpty,
                  startURLOverride?.absoluteString == "about:blank",
                  let proxy = profile.proxy, proxy.kind == .http,
                  proxy.host == "127.0.0.1", UInt16(exactly: proxy.port) == httpProxyPort,
                  proxy.username.isEmpty, profile.engine == .chromium,
                  profile.startURL == "about:blank" else { throw NeAntikError.invalidProxy }
            ownsFreshFingerprintAuditDirectory = false
            fingerprintDirectoryCustody = nil
        case let .fingerprintAudit(httpLoopbackPort):
            guard let reservation = fingerprintAuditReservation,
                  let browserDataDirectoryOverride,
                  let startURLOverride,
                  reservation.httpLoopbackPort == httpLoopbackPort,
                  (reservation.dataDirectory == browserDataDirectoryOverride.standardizedFileURL ||
                    (releaseAuditBrowserIsolation != nil && reservation.dataDirectory.standardizedFileURL ==
                        browserDataDirectoryOverride.standardizedFileURL)),
                  reservation.startURL == startURLOverride,
                  fingerprintAuditReservations[reservation.id] == reservation,
                  let custody = fingerprintAuditDirectoryCustody[reservation.id],
                  Self.fingerprintAuditArgumentsAreSafe(
                      additionalArguments
                  )
            else {
                throw NeAntikError.fingerprintAuditFailed(
                    "Локальный запуск проверки не соответствует своему резерву."
                )
            }
            do { try custody.validate() }
            catch { throw NeAntikError.fingerprintAuditFailed("Временный каталог проверки изменился. Повторите проверку.") }
            fingerprintDirectoryCustody = custody
            fingerprintAuditReservations[reservation.id] = nil
            fingerprintAuditDirectoryCustody[reservation.id] = nil
            ownsFreshFingerprintAuditDirectory = true
        }
        let profileDirectoryExistedBeforeLaunch =
            FileManager.default.fileExists(
                atPath: paths.profileDirectory(for: profile.id).path
            )

        let logURL = paths.logFile(for: profile.id)

        let process = Process()
        let launchNow = Date()
        process.executableURL = runtime.executableURL
        let auditStorageArguments = try releaseAuditBrowserIsolation?.arguments(paths: paths, browserDataDirectory: browserDataDirectory)
        let storageArguments = auditStorageArguments ?? KeychainStore.disposableBrowserArguments(
            environment: NeAntikApplicationEnvironment.resolve(bundleIdentifier: Bundle.main.bundleIdentifier,
                environment: ProcessInfo.processInfo.environment), paths: paths)
        process.arguments = BrowserLaunchBuilder.arguments(
            profile: profile,
            browserDataDirectory: browserDataDirectory,
            runtimeCapabilities: runtime.capabilities,
            additionalArguments: additionalArguments,
            startURLOverride: startURLOverride,
            proxyTransportOverride: preparedRelayLaunches[profile.id]?.port,
            now: launchNow,
            purpose: purpose
        ) + storageArguments
        process.environment = BrowserLaunchBuilder.environment(
            profile: profile,
            runtimeCapabilities: runtime.capabilities,
            now: launchNow, purpose: purpose
        )
        process.currentDirectoryURL =
            browserDataDirectoryOverride == nil
                ? paths.profileDirectory(for: profile.id)
                : browserDataDirectory

        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            Task { @MainActor in
                try? self?.appendDiagnostic(
                    "browser_exit reason=\(process.terminationReason.rawValue) status=\(process.terminationStatus)",
                    to: logURL
                )
                self?.handleTermination(profileID: profile.id, process: process)
            }
        }

        let preparedRelay = preparedRelayLaunches[profile.id]
        let ownerToken = preparedRelay?.lock.ownerToken ?? UUID()
        let lockURL = paths.lockFile(for: profile.id)
        let createdAt = preparedRelay?.lock.createdAt ?? Date()
        let provisionalLock = BrowserProcessLock(
            pid: 0,
            executablePath: runtime.executableURL.standardizedFileURL.path,
            browserDataPath: browserDataDirectory.standardizedFileURL.path,
            createdAt: createdAt,
            schemaVersion: BrowserProcessLock.currentSchemaVersion,
            ownerToken: ownerToken,
            managerPID: getpid(),
            phase: .starting,
            relay: preparedRelay?.lock.relay
        )
        do {
            if let preparedRelay {
                guard purpose == .normal, browserDataDirectoryOverride == nil,
                      preparedRelay.profile == profile,
                      preparedRelay.executableURL == runtime.executableURL,
                      managedLeaseOwners[profile.id] == ownerToken,
                      try ManagedSessionLeaseReader.read(paths: paths, profileID: profile.id) == preparedRelay.lock
                else { throw NeAntikError.processLaunchFailed("") }
                if validatesPersistedProfiles {
                    try ProfileStore.withValidatedLaunchSnapshot(profile, paths: paths, operation: {})
                }
            } else {
            try acquireLease(
                provisionalLock,
                profileID: profile.id,
                at: lockURL,
                browserDataDirectory: browserDataDirectory,
                expectedProfile: purpose == .normal && validatesPersistedProfiles ? profile : nil,
                allowsUnknownBrowserDataInspection:
                    ownsFreshFingerprintAuditDirectory
            )
            }
        } catch where Self.isExistingPathError(error) {
            reconcileProfile(profileID: profile.id)
            guard !runningProfileIDs.contains(profile.id) else {
                throw NeAntikError.profileAlreadyRunning
            }
            do {
                try acquireLease(
                    provisionalLock,
                    profileID: profile.id,
                    at: lockURL,
                    browserDataDirectory: browserDataDirectory,
                    expectedProfile: purpose == .normal && validatesPersistedProfiles ? profile : nil,
                    allowsUnknownBrowserDataInspection:
                        ownsFreshFingerprintAuditDirectory
                )
            } catch where Self.isExistingPathError(error) {
                reconcileProfile(profileID: profile.id)
                throw NeAntikError.profileAlreadyRunning
            } catch let error as ProfileProcessBusyError {
                throw error
            } catch {
                // File-system errors can contain absolute paths or other
                // implementation details. Keep them out of the user-facing
                // error channel; the private diagnostic log records only the
                // bounded event below.
                throw NeAntikError.processLaunchFailed("")
            }
        } catch let error as NeAntikError {
            throw error
        } catch let error as ProfileProcessBusyError {
            throw error
        } catch {
            throw NeAntikError.processLaunchFailed("")
        }
        managedLeaseOwners[profile.id] = ownerToken
        managedBrowserDataDirectories[profile.id] = browserDataDirectory
        if browserDataDirectoryOverride != nil &&
            !profileDirectoryExistedBeforeLaunch {
            transientEmptyProfileDirectoryIDs.insert(profile.id)
        }

        var diagnosticStage = BrowserLaunchDiagnosticStage.preparation
        do {
            try prepareDiagnosticLog(logURL)
            try fingerprintDirectoryCustody?.validate()
            let auditDirectoryCustody = try releaseAuditBrowserIsolation?.validateBeforeExec(paths: paths, browserDataDirectory: browserDataDirectory)
            try BrowserLaunchPolicy.validatePrivacyPolicy(profile, runtime: runtime)
            try BrowserLaunchPolicy.validateFontPolicy(profile, runtime: runtime)
            if profile.privacyPolicy.retention == .ephemeral {
                guard purpose == .normal, browserDataDirectoryOverride == nil else {
                    throw EphemeralProfileStorageError()
                }
                managedEphemeralProfiles[profile.id] = profile
                try EphemeralProfileStorage.prepareLaunch(paths: paths, profile: profile)
            }
            if runtime.supportsProfilePrivacy && purpose == .normal {
                diagnosticStage = .siteProtection
                guard let resources = siteProtectionResourceURL else { throw SiteProtectionPreparationError() }
                let protection = try SiteProtectionBundle.prepare(
                    resources: resources,
                    browserData: browserDataDirectory, profile: profile)
                process.arguments = BrowserLaunchBuilder.arguments(profile: profile,
                    browserDataDirectory: browserDataDirectory, runtimeCapabilities: runtime.capabilities,
                    additionalArguments: additionalArguments, startURLOverride: startURLOverride,
                    proxyTransportOverride: preparedRelayLaunches[profile.id]?.port,
                    siteProtectionDirectory: protection.directory, now: launchNow, purpose: purpose) + storageArguments
            }
            let lock = try commitOwnedProcessStart(
                profileID: profile.id,
                startingLease: provisionalLock,
                browserDataDirectory: browserDataDirectory,
                allowsUnknownBrowserDataInspection:
                    ownsFreshFingerprintAuditDirectory,
                at: lockURL
            ) {
                diagnosticStage = .processStart
                try process.run()
                guard process.isRunning, process.processIdentifier > 0 else {
                    throw BrowserStartLeaseSupersededError(reason: .childExited)
                }
                return process.processIdentifier
            }
            diagnosticStage = .sessionRegistration
            withExtendedLifetime((auditDirectoryCustody, fingerprintDirectoryCustody)) {}
            processes[profile.id] = process
            runningProfileIDs.insert(profile.id)
            try? appendDiagnostic(
                "browser_launch version=\(runtime.inspection.version ?? "unknown")",
                to: logURL
            )
            if let reservation = fingerprintAuditReservation, let custody = fingerprintDirectoryCustody {
                fingerprintAuditSettlementPermits[reservation.id] = .init(reservation: reservation,
                    profileID: profile.id, ownerToken: ownerToken, custody: custody)
            }
            let route: BrowserSessionObservation.Route
            switch profile.proxy?.kind {
            case nil: route = .direct
            case .some(.http): route = .httpProxy
            case .some(.https): route = .httpsProxy
            case .some(.socks5): route = .socks5Proxy
            }
            managedSessionReceipts[profile.id] = ManagedBrowserSessionReceipt(
                // Lease JSON uses ISO8601 seconds. Bind to the actual encoded
                // representation, not an in-memory Date with fractional time.
                generation: ownerToken, lock: try Self.decodeLock(Self.encodeLock(lock)),
                runtimeVersion: ManagedBrowserSessionReceipt.safeRuntimeVersion(runtime.inspection.version),
                configuredRoute: route, profileRevision: profile.revision,
                browserIdentity: ProxyRelaySocketOwnerInspector.processIdentity(process.processIdentifier),
                routePolicySHA256: preparedRelay?.routePolicySHA256
            )
        } catch {
            if process.isRunning {
                _ = managedProcessTerminator(process)
            }
            if process.isRunning {
                processes[profile.id] = process
                runningProfileIDs.insert(profile.id)
                throw NeAntikError.processLaunchFailed("")
            }
            processes.removeValue(forKey: profile.id)
            runningProfileIDs.remove(profile.id)
            managedLeaseOwners.removeValue(forKey: profile.id)
            managedBrowserDataDirectories.removeValue(forKey: profile.id)
            managedSessionReceipts.removeValue(forKey: profile.id)
            let leaseCleanup = removeLockIfOwned(
                profileID: profile.id,
                ownerToken: ownerToken
            )
            if leaseCleanup == .removedOrMissing {
                beginEphemeralCleanupIfNeeded(profile: profile, onlyIfPending: true)
            }
            cleanupTransientProfileDirectoryIfSafe(profileID: profile.id)
            if let error = error as? BrowserStartLeaseSupersededError {
                try? appendDiagnostic(
                    "browser_launch_failed reason=launch-fence-\(error.reason.rawValue)",
                    to: logURL
                )
                if error.reason == .childExited {
                    throw NeAntikError.processLaunchFailed("")
                }
                throw NeAntikError.profileAlreadyRunning
            }
            try? appendDiagnostic(
                "browser_launch_failed stage=\(diagnosticStage.rawValue) reason=process-launch-error",
                to: logURL
            )
            if error is UnsupportedBrowserFontPolicyError { throw error }
            throw NeAntikError.processLaunchFailed("")
        }
    }

    /// Starting Chromium and publishing its running lease share one
    /// cross-process guard. Recovery may retire an expired starting lease,
    /// but a delayed owner cannot spawn a child after that fence changed.
    func commitOwnedProcessStart(
        profileID: UUID,
        startingLease: BrowserProcessLock,
        browserDataDirectory: URL,
        allowsUnknownBrowserDataInspection: Bool = false,
        at lockURL: URL,
        startProcess: () throws -> pid_t
    ) throws -> BrowserProcessLock {
        try paths.withProcessLockGuard(for: profileID) {
            let expectedData = try Self.encodeLock(startingLease)
            guard startingLease.phase == .starting,
                  startingLease.pid == 0,
                  startingLease.ownerToken != nil,
                  startingLease.managerPID == getpid(),
                  startingLease.pendingRelayOwner == nil
            else {
                throw BrowserStartLeaseSupersededError(reason: .invalidStartingLease)
            }
            switch try readLeaseEntryWhileGuardHeld(lockURL: lockURL) {
            case .missing:
                throw BrowserStartLeaseSupersededError(reason: .missingLease)
            case .unsafe:
                throw BrowserStartLeaseSupersededError(reason: .unsafeLease)
            case .unreadable:
                throw BrowserStartLeaseSupersededError(reason: .unreadableLease)
            case let .data(data):
                let expected = try Self.decodeLock(expectedData)
                guard let actual = try? Self.decodeLock(data) else {
                    throw BrowserStartLeaseSupersededError(reason: .changedEncoding)
                }
                guard actual == expected else {
                    throw BrowserStartLeaseSupersededError(
                        reason: Self.startLeaseMismatchReason(expected: expected, actual: actual)
                    )
                }
            }
            let inspection = browserDataProcessInspector(browserDataDirectory)
            guard inspection == .absent ||
                    (inspection == .unknown && allowsUnknownBrowserDataInspection)
            else {
                throw BrowserProfileLeaseUnavailableError(inspection: inspection)
            }
            let pid = try startProcess()
            guard pid > 0 else {
                throw BrowserStartLeaseSupersededError(reason: .childExited)
            }
            let runningLease = BrowserProcessLock(
                pid: pid,
                executablePath: startingLease.executablePath,
                browserDataPath: startingLease.browserDataPath,
                createdAt: startingLease.createdAt,
                schemaVersion: startingLease.schemaVersion,
                ownerToken: startingLease.ownerToken,
                managerPID: startingLease.managerPID,
                phase: .running,
                relay: startingLease.relay
            )
            try paths.writePrivateFile(Self.encodeLock(runningLease), to: lockURL)
            return runningLease
        }
    }

    private static func startLeaseMismatchReason(
        expected: BrowserProcessLock,
        actual: BrowserProcessLock
    ) -> BrowserStartLeaseSupersededError.Reason {
        if actual.ownerToken != expected.ownerToken { return .changedOwner }
        if actual.phase != expected.phase { return .changedPhase }
        if actual.pid != expected.pid { return .changedPID }
        if actual.managerPID != expected.managerPID { return .changedManager }
        if actual.executablePath != expected.executablePath { return .changedExecutablePath }
        if actual.browserDataPath != expected.browserDataPath { return .changedBrowserDataPath }
        if actual.schemaVersion != expected.schemaVersion { return .changedSchema }
        if actual.relay != expected.relay { return .changedRelay }
        if actual.pendingRelayOwner != expected.pendingRelayOwner { return .changedPendingRelayOwner }
        if actual.createdAt != expected.createdAt { return .changedCreatedAt }
        return .changedEncoding
    }

    private static func fingerprintAuditArgumentsAreSafe(
        _ arguments: [String]
    ) -> Bool {
        let allowed: Set<String> = [
            "--remote-debugging-address=127.0.0.1",
            "--remote-debugging-port=0",
            "--remote-allow-origins=http://neantik.local",
            "--disable-extensions",
            "--disable-background-networking",
            "--disable-component-update",
            "--disable-sync",
            "--window-size=1200,800",
            "--single-process",
            "--no-sandbox"
        ]
        return arguments.count == Set(arguments).count &&
            arguments.allSatisfy(allowed.contains)
    }

    private static func requestGracefulQuit(_ process: Process) -> Bool {
        guard process.isRunning,
              let application = NSRunningApplication(processIdentifier: process.processIdentifier),
              let executable = application.executableURL,
              executable.resolvingSymlinksInPath() == process.executableURL?.resolvingSymlinksInPath()
        else { return false }
        // SIGTERM can discard Chromium's pending cookie/localStorage writes.
        // A refused quit must keep the profile locked, never force termination.
        return application.terminate()
    }

    /// A spawned process can be alive before Launch Services can accept quit.
    /// Do not expose a PID or treat launch registration as ownership evidence.
    func managedBrowserReadyForQuit(profileID: UUID) -> Bool {
        guard let process = processes[profileID], process.isRunning,
              let application = NSRunningApplication(processIdentifier: process.processIdentifier),
              application.isFinishedLaunching,
              application.executableURL?.resolvingSymlinksInPath() == process.executableURL?.resolvingSymlinksInPath()
        else { return false }
        return true
    }

    /// Launch bookkeeping, not page/network measurement. Adopted processes
    /// have no such evidence, and later editor revisions invalidate it.
    func privacyParametersWereSent(profile: BrowserProfile, runtime: BrowserRuntime?) -> Bool {
        guard profile.privacyPolicy != .legacy, runtime?.supportsProfilePrivacy == true,
              let process = processes[profile.id], process.isRunning,
              let receipt = managedSessionReceipts[profile.id], receipt.matchesProfileRevision(profile.revision),
              receipt.lock.executablePath == runtime?.executableURL.standardizedFileURL.path,
              let identity = receipt.browserIdentity,
              ProxyRelaySocketOwnerInspector.processIdentity(process.processIdentifier) == identity else { return false }
        return true
    }

    /// Observe only a session this manager launched. Disk reads and process
    /// inventory run off MainActor; a changed generation never returns old data.
    func observeManagedBrowserSession(profileID: UUID, expectedRevision: UInt64? = nil) async throws -> BrowserSessionObservation {
        guard let process = processes[profileID], process.isRunning,
              let receipt = managedSessionReceipts[profileID]
        else { return .unavailable(.notOwned) }
        let paths = paths
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let verified = try paths.withProcessLockGuard(for: profileID) {
                let current = try ManagedSessionLeaseReader.read(paths: paths, profileID: profileID)
                guard receipt.matches(current) else { return false }
                return Self.inspectProcess(current) == .expected
            }
            guard verified else { return (false, Optional<ProxyRelayObservationProtocol.Observation>.none) }
            var transport: ProxyRelayObservationProtocol.Observation?
            do {
                if let binding = try receipt.relayBinding(profileID: profileID, expectedRevision: expectedRevision),
                   let executable = Bundle.main.executableURL, let identifier = Bundle.main.bundleIdentifier {
                    let team = try ProxyRelayExpectedCode.teamIdentifier(at: executable, expectedIdentifier: identifier)
                    let code = try ProxyRelayExpectedCode.qualifiedPin(at: executable, expectedIdentifier: identifier, expectedTeamIdentifier: team)
                    // Never hold the filesystem guard while waiting for IPC or
                    // Security. An observation failure does not stop a browser.
                    transport = try ProxyRelayObservationSocket.queryObservation(binding: binding, expectedOwnerCode: code,
                        expectedPolicySHA256: receipt.routePolicySHA256)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { transport = nil }
            try Task.checkCancellation()
            let unchanged = try paths.withProcessLockGuard(for: profileID) {
                let current = try ManagedSessionLeaseReader.read(paths: paths, profileID: profileID)
                guard receipt.matches(current), Self.inspectProcess(current) == .expected else { return false }
                if let expected = receipt.browserIdentity {
                    return ProxyRelayObservationProtocol.ProcessBinding(pid: current.pid, identity: expected)
                        .matches(ProxyRelaySocketOwnerInspector.processIdentity(current.pid))
                }
                return true
            }
            return (unchanged, unchanged ? transport : nil)
        }
        let result: (Bool, ProxyRelayObservationProtocol.Observation?)
        do {
            result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable(.unverified) }
        try Task.checkCancellation()
        guard result.0, processes[profileID] === process, process.isRunning,
              managedSessionReceipts[profileID] == receipt,
              managedLeaseOwners[profileID] == receipt.lock.ownerToken
        else { return .unavailable(.unverified) }
        return BrowserSessionObservation(
            state: .observed, ownership: .thisSession,
            readyForGracefulQuit: managedBrowserReadyForQuit(profileID: profileID),
            runtimeVersion: receipt.runtimeVersion,
            configuredRoute: receipt.configuredRoute,
            sessionGeneration: receipt.generation, relayTransport: result.1?.activity,
            sampledRouteProbe: result.1?.routeProbe?.current(), launchContext: receipt
        )
    }

    func sessionObservationIsCurrent(_ observation: BrowserSessionObservation, profileID: UUID) -> Bool {
        guard observation.state == .observed, let generation = observation.sessionGeneration,
              let process = processes[profileID], process.isRunning,
              managedSessionReceipts[profileID]?.generation == generation,
              observation.launchContext == managedSessionReceipts[profileID],
              managedLeaseOwners[profileID] == generation
        else { return false }
        return true
    }

    func recordManagedLaunchMetadata(from original: BrowserProfile, to recorded: BrowserProfile) {
        guard original.id == recorded.id, let process = processes[original.id], process.isRunning,
              var receipt = managedSessionReceipts[original.id],
              managedLeaseOwners[original.id] == receipt.generation,
              (try? receipt.recordLaunchMetadata(from: original, to: recorded)) == true else { return }
        managedSessionReceipts[original.id] = receipt
    }

    /// Revalidate after an independent metadata/network await. A snapshot is
    /// sampled evidence, never a perpetual green status for a dead/reused owner.
    func revalidateManagedBrowserObservation(_ observation: BrowserSessionObservation, profileID: UUID,
                                             expectedProfile: BrowserProfile) async throws -> Bool {
        guard expectedProfile.id == profileID else { return false }
        guard sessionObservationIsCurrent(observation, profileID: profileID), let receipt = observation.launchContext else { return false }
        guard receipt.matchesProfileRevision(expectedProfile.revision) else { return false }
        let paths = paths
        let task = Task.detached(priority: .utility) {
            let leaseMatches = try paths.withProcessLockGuard(for: profileID) {
                let current = try ManagedSessionLeaseReader.read(paths: paths, profileID: profileID)
                return receipt.matches(current) && Self.inspectProcess(current) == .expected
            }
            guard leaseMatches else { return false }
            if observation.relayTransport != nil {
                guard let binding = try receipt.relayBinding(profileID: profileID, expectedRevision: expectedProfile.revision), binding.processesAreCurrent,
                      let executable = Bundle.main.executableURL, let identifier = Bundle.main.bundleIdentifier,
                      let owner = ProxyRelaySocketOwnerInspector.processIdentity(binding.owner.pid) else { return false }
                let team = try ProxyRelayExpectedCode.teamIdentifier(at: executable, expectedIdentifier: identifier)
                let code = try ProxyRelayExpectedCode.qualifiedPin(at: executable, expectedIdentifier: identifier, expectedTeamIdentifier: team)
                guard ProxyRelayLiveCodeVerifier.matches(processID: binding.owner.pid, expectedProcess: owner, expectedCode: code), binding.processesAreCurrent else { return false }
            }
            try Task.checkCancellation()
            // The independent metadata refresh preceded this asynchronous
            // check. Re-read persisted configuration with process -> metadata
            // guards after Security; no IPC/network wait holds either guard.
            return try ManagedSessionLeaseReader.matchesPersistedContext(paths: paths, profile: expectedProfile, receipt: receipt)
        }
        let valid: Bool
        do { valid = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() }) }
        catch is CancellationError { throw CancellationError() }
        catch { return false }
        try Task.checkCancellation()
        return valid && sessionObservationIsCurrent(observation, profileID: profileID)
    }

    private func requireWebKitAvailable() throws {
        guard BrowserEngine.webkit.isAvailableInBuild else {
            throw WebKitProfileError.unsupported("WebKit выключен в этой версии NeAntik. Профиль и его данные сохранены; запускайте его в сборке с поддержкой WebKit.")
        }
    }

    @discardableResult func launchWebKitProfile(_ profile: BrowserProfile) throws -> UUID {
        try requireWebKitAvailable()
        try WebKitProfilePolicy.validate(profile)
        return try launchSystemWebKitProfile(profile)
    }

    /// A temporary window is retained for quit and download settlement only.
    /// It never enters the profile library or the running-profile registry.
    @discardableResult
    func launchTemporaryWebKitWindow(showWindow: Bool = true, usesLiteNavigationPrivacy: Bool = true) throws -> UUID {
        try requireWebKitAvailable()
        guard !webKitQuitPending else { throw ManagerLaunchAdmissionError.busy }
        observeWebKitTerminationIfNeeded()
        let id = UUID()
        let token = try launchAdmission.begin(profileID: id)
        var launched = false
        defer { launchAdmission.finish(token: token, launched: launched) }
        let browser = try WebKitProfileBrowser(temporaryWindowID: id, usesLiteNavigationPrivacy: usesLiteNavigationPrivacy,
                                               tabLaunchAdmission: launchAdmission) { [weak self] in
            self?.temporaryWebKitWindows.removeValue(forKey: id)
        }
        temporaryWebKitWindows[id] = browser
        launched = true
        if showWindow {
            browser.show()
            browser.focusAddress()
        }
        return id
    }

    private func launchSystemWebKitProfile(_ profile: BrowserProfile) throws -> UUID {
        observeWebKitTerminationIfNeeded()
        try launchAdmission.requireSafePressure()
        guard !webKitQuitPending, webKitBrowsers[profile.id] == nil,
              processState(for: profile.id) == .stopped else { throw NeAntikError.profileAlreadyRunning }
        let lease = try paths.acquireWebKitSessionGuard(for: profile.id)
        do {
            let metadataLease = try paths.acquireWebKitMetadataGuard(for: profile.id)
            let sessionStore = WebKitSessionStore(paths: paths)
            let generation = UUID()
            let makeBrowser = { [weak self] in
                // Reconciliation can lag after a crash. The held process and
                // metadata guards must check the fence before any WKWebView.
                guard try sessionStore.paths.privateFileEntryKind(sessionStore.paths.profileDeletionTombstone(for: profile.id)) == .missing else { throw BrowserProfileDeletedError() }
                var restored: WebKitSessionSnapshot?, warning: String?
                if profile.startupMode == .restoreSession {
                    do { restored = try sessionStore.load(for: profile.id) }
                    catch { warning = "Сохранённые вкладки недоступны. Открыта стартовая страница; другие профили не изменены." }
                }
                return try WebKitProfileBrowser(profile: profile, lease: lease, metadataLease: metadataLease,
                    sessionGeneration: generation, sessionStore: sessionStore, restoredSession: restored, sessionWarning: warning,
                    usesLiteNavigationPrivacy: NeAntikApplicationEnvironment.runsWithoutBundledChromium,
                    onSessionSaveError: { [weak self] in self?.lastError = Self.webKitSessionSaveFailureMessage }) { [weak self] in
                guard let self, self.webKitBrowsers[profile.id]?.sessionGeneration == generation else { return }
                self.webKitBrowsers.removeValue(forKey: profile.id)
                self.runningProfileIDs.remove(profile.id)
                if !self.hasFailedWebKitSessionSave, self.lastError == Self.webKitSessionSaveFailureMessage { self.lastError = nil }
                self.webKitDidClose?(profile.id, generation)
                }
            }
            let browser = try validatesPersistedProfiles
                ? ProfileStore.withValidatedLaunchSnapshot(profile, paths: paths, operation: makeBrowser)
                : makeBrowser()
            webKitBrowsers[profile.id] = browser
            runningProfileIDs.insert(profile.id)
            browser.show()
            return generation
        } catch { lease.release(); throw error }
    }

    /// System WebKit remains in-process. The isolated generation uses the
    /// signed nested host and a profile-scoped broker; proxy profiles remain
    /// refused while the runtime qualification switch is off.
    @discardableResult
    func launchWebKitProfileAsync(_ profile: BrowserProfile) async throws -> UUID {
        try requireWebKitAvailable()
        switch try WebKitProfilePolicy.launchRoute(profile) {
        case .systemDirect:
            return try launchSystemWebKitProfile(profile)
        case .owned:
            return try await launchIsolatedWebKitProfile(profile)
        }
    }

    private func launchIsolatedWebKitProfile(_ profile: BrowserProfile) async throws -> UUID {
        try launchAdmission.requireSafePressure()
        guard !webKitQuitPending, webKitHostClients[profile.id] == nil,
              !webKitHostStartingProfileIDs.contains(profile.id),
              webKitBrowsers[profile.id] == nil,
              processState(for: profile.id) == .stopped else {
            throw NeAntikError.profileAlreadyRunning
        }

        // Reserve the profile before the first suspension so a concurrent
        // launch cannot stage the same identity twice while the shared
        // listener is starting.
        webKitHostStartingProfileIDs.insert(profile.id)
        var preserveRunningChild = false
        defer {
            if !preserveRunningChild {
                webKitHostStartingProfileIDs.remove(profile.id)
                webKitHostGenerations.removeValue(forKey: profile.id)
                webKitHostUnexpectedExitGenerations.removeValue(forKey: profile.id)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.webKitLoopbackBrokerPool.stopIfIdle(
                        self.webKitHostClients.isEmpty && self.webKitHostStartingProfileIDs.isEmpty)
                }
            }
        }

        let sessionGuard = try paths.acquireWebKitSessionGuard(for: profile.id)
        let metadataGuard: PrivateFileGuardLease
        do { metadataGuard = try paths.acquireWebKitMetadataGuard(for: profile.id) }
        catch { sessionGuard.release(); throw error }
        defer { metadataGuard.release(); sessionGuard.release() }

        try ProfileStore.withValidatedLaunchSnapshot(profile, paths: paths) {}
        guard try paths.privateFileEntryKind(paths.profileDeletionTombstone(for: profile.id)) == .missing else {
            throw BrowserProfileDeletedError()
        }
        let managerBundle = Bundle.main.bundleURL
        let runtimePin = try WebKitHostCodeIdentity.pinnedRuntime(in: managerBundle)
        guard runtimePin.supports(ProcessInfo.processInfo.operatingSystemVersion) else {
            throw WebKitProfileError.unsupported(
                "Этот отдельный WebKit runtime требует macOS \(runtimePin.minimumOSVersion). Chromium и системный WebKit доступны отдельно; профиль не запускался и данные не менялись.")
        }
        let runtimeSHA256 = runtimePin.webKitSHA256
        let generation = UUID()
        let session = WebKitHostIPC.Session(profileID: profile.id,
            revision: profile.revision, generation: generation,
            dataRoot: paths.rootDirectory.standardizedFileURL.path,
            runtimeSHA256: runtimeSHA256)
        try WebKitProfilePolicy.validateOwnedRuntime(profile, session: session)

        let scope = WebKitRelayAuthority.Scope(profileID: profile.id,
            storeID: profile.id, sessionID: generation, revision: profile.revision)
        let route = try webKitRelayRoute(for: profile)
        let handoff = WebKitHostLeaseHandoff(paths: paths, session: session,
            sessionGuard: sessionGuard, metadataGuard: metadataGuard)
        let broker = try await webKitLoopbackBrokerPool.acquire()
        var client: WebKitHostClient?
        webKitHostGenerations[profile.id] = generation

        do {
            guard !webKitQuitPending else { throw CancellationError() }
            let capability = try broker.prepare(scope: scope, route: route)
            let host = try await WebKitHostClient.launch(session: session,
                registerChild: { pid, path in
                    try handoff.register(childPID: pid, childExecutablePath: path)
                },
                forgetChild: { pid, childIsGone in
                    try handoff.remove(childPID: pid, childIsGone: childIsGone)
                },
                onUnexpectedTermination: { [weak self] exitedSession, status in
                    Task { @MainActor [weak self] in
                        self?.webKitHostDidTerminate(exitedSession, status: status)
                    }
                })
            client = host
            guard !webKitQuitPending else {
                guard await host.abort() else { throw WebKitHostClient.Failure.cleanupUnconfirmed }
                client = nil
                throw CancellationError()
            }
            let lease = try await host.configureRoute(capability, scope: scope, broker: broker)
            try await host.activate(scope: scope, broker: broker, lease: lease) { [weak self] lostScope in
                Task { @MainActor [weak self] in
                    self?.requestCloseWebKitHost(profileID: lostScope.profileID, generation: lostScope.sessionID,
                                                 routeLost: true)
                }
            }
            #if NEANTIK_WEBKIT_PROXY_PRODUCTION
            let presenter: WebKitDetachedPresenter?
            if let (frames, input, downloadIntake) = await host.takePresenterChannels() {
                guard let window = WebKitDetachedPresenter(
                    profileName: profile.name, generation: generation, endpoint: frames, input: input,
                    downloadIntake: downloadIntake,
                    onClose: { [weak self] in
                        self?.requestCloseWebKitHost(profileID: profile.id, generation: generation)
                    }, onFailure: { [weak self] in
                        self?.lastError = "Окно профиля WebKit потеряло связь с браузером. Профиль закрывается."
                        self?.requestCloseWebKitHost(profileID: profile.id, generation: generation)
                    }) else { throw WebKitHostClient.Failure.invalidState }
                presenter = window
            } else {
                presenter = nil
            }
            #endif
            let hostIsRunning = await host.isRunning
            if webKitHostUnexpectedExitGenerations[profile.id] == generation || !hostIsRunning {
                webKitHostUnexpectedExitGenerations.removeValue(forKey: profile.id)
                await broker.revoke(scope)
                guard await host.abort() else { throw WebKitHostClient.Failure.cleanupUnconfirmed }
                client = nil
                throw WebKitHostClient.Failure.childExited
            }
            guard !webKitQuitPending else {
                try await host.close()
                client = nil
                throw CancellationError()
            }
            if !broker.hasActiveRoute(scope) {
                // The host reached route-ready, so let it save even if the
                // Networking lease expired before we published the session.
                try await host.close()
                client = nil
                throw WebKitHostClient.Failure.routeLostDuringStartup
            }
            #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
            WebKitQAImageFailureReceipt.recordNetworkOwner(lease, root: paths.rootDirectory)
            #endif
            webKitHostClients[profile.id] = host
            webKitHostBrokers[profile.id] = broker
            webKitHostUnexpectedExitGenerations.removeValue(forKey: profile.id)
            runningProfileIDs.insert(profile.id)
            webKitHostStartingProfileIDs.remove(profile.id)
            webKitHostGenerations.removeValue(forKey: profile.id)
            preserveRunningChild = true
            #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
            showWebKitQAPreview(host: host, profileID: profile.id, generation: generation)
            #endif
            #if NEANTIK_WEBKIT_PROXY_PRODUCTION
            if let presenter {
                webKitPresenters[profile.id] = presenter
                presenter.start()
            }
            #endif
            observeWebKitTerminationIfNeeded()
            return generation
        } catch {
            WebKitQAImageFailureReceipt.recordStartup(error, root: paths.rootDirectory)
            WebKitQAImageFailureReceipt.record(error, root: paths.rootDirectory)
            handoff.releaseIfUnregistered()
            await broker.revoke(scope)
            if let client {
                if await client.abort() {
                    // Only this profile's route is revoked. Other sessions
                    // keep using the shared listener.
                } else {
                    webKitHostClients[profile.id] = client
                    webKitHostBrokers[profile.id] = broker
                    runningProfileIDs.insert(profile.id)
                    webKitHostStartingProfileIDs.remove(profile.id)
                    webKitHostGenerations.removeValue(forKey: profile.id)
                    preserveRunningChild = true
                    lastError = "Изолированный WebKit-процесс не подтвердил остановку. Профиль остаётся занят, прямой маршрут не включается."
                }
            }
            throw error
        }
    }

    private func webKitRelayRoute(for profile: BrowserProfile) throws -> WebKitRelayAuthority.Route {
        guard let proxy = profile.proxy else { return .direct }
        let destination = try ProxyRelayDestination(host: proxy.host, port: proxy.port)
        guard !proxy.username.isEmpty else {
            return .proxy(kind: proxy.kind, upstream: destination, credentials: nil)
        }
        guard let password = try keychain.proxyPassword(profileID: profile.id), !password.isEmpty else {
            throw NeAntikError.invalidProxy
        }
        let credentials = try ProxyRelayCredentials(username: proxy.username, password: password)
        return .proxy(kind: proxy.kind, upstream: destination, credentials: credentials)
    }

    private static func webKitRelayScope(for session: WebKitHostIPC.Session)
        -> WebKitRelayAuthority.Scope {
        WebKitRelayAuthority.Scope(profileID: session.profileID,
            storeID: session.profileID, sessionID: session.generation,
            revision: session.revision)
    }

    private func observeWebKitTerminationIfNeeded() {
        guard webKitTerminationObservation == nil else { return }
        webKitTerminationObservation = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                // AppKit sends this notification synchronously on main.
                // A queued Task could run after application termination.
                MainActor.assumeIsolated { self?.closeWebKitWindows() }
            }
    }

    #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
    private func showWebKitQAPreview(host: WebKitHostClient, profileID: UUID, generation: UUID) {
        Task { @MainActor [weak self] in
            if let endpoint = await host.takeMetalFrameEndpoint() {
                await self?.showWebKitMetalPreview(endpoint, host: host, profileID: profileID, generation: generation)
                return
            }
            guard host.canReadQAPreview else { return }
            let frame = await host.readFirstQAPreview()
            guard await host.isRunning, let self, !self.webKitQuitPending,
                  self.webKitHostClients[profileID]?.session.generation == generation,
                  self.webKitHostStopTasks[profileID] == nil else { return }
            guard let frame else {
                self.failWebKitQAPresentation(profileID: profileID, generation: generation)
                return
            }
            let onClick: ((ProxyRelayPrivatePipe.PreviewClick) -> Void)? = frame.acceptsClick ? { [weak self] click in
                Task { @MainActor [weak self] in
                    guard let png = await host.sendQAPreviewClick(click),
                          let self, !self.webKitQuitPending,
                          self.webKitHostStopTasks[profileID] == nil,
                          let window = self.webKitQAPreviews[profileID],
                          window.generation == generation else { return }
                    window.updateImage(png)
                }
            } : nil
            guard let preview = WebKitQAPreviewWindow(png: frame.png, generation: generation, onClick: onClick,
                onClose: { [weak self] in
                self?.requestCloseWebKitHost(profileID: profileID, generation: generation)
            }) else {
                self.failWebKitQAPresentation(profileID: profileID, generation: generation)
                return
            }
            self.webKitQAPreviews[profileID] = preview
            guard preview.show() else {
                self.failWebKitQAPresentation(profileID: profileID, generation: generation)
                return
            }
            WebKitQAImageFailureReceipt.recordPreviewVisible(
                profileID: profileID, generation: generation, root: self.paths.rootDirectory)
        }
    }

    private func failWebKitQAPresentation(profileID: UUID, generation: UUID) {
        guard webKitHostClients[profileID]?.session.generation == generation,
              webKitHostStopTasks[profileID] == nil else { return }
        lastError = "WebKit не смог показать окно профиля. Профиль закрывается."
        requestCloseWebKitHost(profileID: profileID, generation: generation)
    }

    private func showWebKitMetalPreview(_ endpoint: WebKitFrameTransport.Endpoint, host: WebKitHostClient,
                                        profileID: UUID, generation: UUID) async {
        defer { endpoint.stop() }
        let initial = await Task.detached {
            var reader = endpoint
            return (try? reader.receive(timeout: 10)).map { (reader, $0) }
        }.value
        guard webKitHostClients[profileID]?.session.generation == generation,
              !webKitQuitPending, webKitHostStopTasks[profileID] == nil else { return }
        guard var (reader, frame) = initial, let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let memory = try? WebKitFrameTransport.map(reader.memory, layout: reader.layout,
                                                        writer: false, device: device) else {
            failWebKitQAPresentation(profileID: profileID, generation: generation)
            return
        }

        let layout = reader.layout
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = CGSize(width: layout.width, height: layout.height)
        let preview = WebKitQAPreviewWindow(generation: generation, metalLayer: layer, contentSize: layer.drawableSize,
                                            stopFrames: endpoint.stop,
                                            onClose: { [weak self] in
            self?.requestCloseWebKitHost(profileID: profileID, generation: generation)
        })
        webKitQAPreviews[profileID] = preview
        guard preview.show() else {
            failWebKitQAPresentation(profileID: profileID, generation: generation)
            return
        }

        let checksClickPixels = frame.acceptsClick == true
        let fixtureRoot = paths.rootDirectory
        WebKitQAImageFailureReceipt.recordMetalCheckpoint(
            checksClickPixels ? .inputReady : .inputUnavailable, profileID: profileID,
            generation: generation, sequence: frame.sequence, root: fixtureRoot)
        while webKitQAPreviews[profileID]?.generation == generation {
            let activeReader = reader
            let activeFrame = frame
            let sample = checksClickPixels && !preview.metalClickPixels.complete ? WebKitQAMetalSample { [weak self] color in
                guard let self, let current = self.webKitQAPreviews[profileID], current.generation == generation else { return }
                switch current.metalClickPixels.presented(sequence: activeFrame.sequence, color: color) {
                case .arm:
                    let sequence = activeFrame.sequence
                    WebKitQAImageFailureReceipt.recordMetalCheckpoint(.inputArmed, profileID: profileID,
                        generation: generation, sequence: sequence, root: fixtureRoot)
                    current.armMetalClick { [weak current] click in
                        guard current?.metalClickPixels.beginClick() == true else { return }
                        Task {
                            let checkpoint: WebKitQAImageFailureReceipt.MetalCheckpoint
                            do {
                                try await host.sendQAMetalClick(click)
                                checkpoint = .clickSent
                            } catch {
                                checkpoint = .clickSendFailed
                            }
                            WebKitQAImageFailureReceipt.recordMetalCheckpoint(checkpoint, profileID: profileID,
                                generation: generation, sequence: sequence, root: fixtureRoot)
                        }
                    }
                case .verified(let baseline, let changed):
                    WebKitQAImageFailureReceipt.recordMetalClickPixels(profileID: profileID,
                        generation: generation, baseline: baseline, changed: changed, root: self.paths.rootDirectory)
                case nil: break
                }
            } : nil
            let updated = await Task.detached { [weak self] () -> (WebKitFrameTransport.Endpoint, WebKitFrameTransport.Frame)? in
                var activeReader = activeReader
                let command = autoreleasepool { () -> (any MTLCommandBuffer)? in
                    guard let drawable = layer.nextDrawable(),
                          drawable.texture.width == layout.width, drawable.texture.height == layout.height,
                          let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else {
                        return nil
                    }
                    blit.copy(from: memory, sourceOffset: 0, sourceBytesPerRow: layout.bytesPerRow,
                              sourceBytesPerImage: layout.bytesPerRow * layout.height,
                              sourceSize: MTLSize(width: layout.width, height: layout.height, depth: 1),
                              to: drawable.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
                    blit.endEncoding()
                    if activeFrame.sequence <= 2 || sample != nil {
                        drawable.addPresentedHandler { [weak self] displayed in
                            let presented = displayed.presentedTime > 0
                            guard presented || activeFrame.sequence <= 2 else { return }
                            Task { @MainActor [weak self] in
                                guard let self, let current = self.webKitQAPreviews[profileID],
                                      current.generation == generation else { return }
                                if !presented {
                                    WebKitQAImageFailureReceipt.recordMetalCheckpoint(
                                        activeFrame.sequence == 1 ? .firstCallbackSkipped : .secondCallbackSkipped,
                                        profileID: profileID, generation: generation,
                                        sequence: activeFrame.sequence, root: fixtureRoot)
                                    return
                                }
                                if !current.recordedFirstPresentation {
                                    current.recordedFirstPresentation = true
                                    WebKitQAImageFailureReceipt.recordMetalCheckpoint(.firstPresented, profileID: profileID,
                                        generation: generation, sequence: activeFrame.sequence, root: fixtureRoot)
                                }
                                WebKitQAImageFailureReceipt.recordMetalFramePresented(profileID: profileID,
                                    generation: generation, sequence: activeFrame.sequence, root: self.paths.rootDirectory)
                                sample?.didPresent()
                                if activeFrame.sequence == 1 {
                                    WebKitQAImageFailureReceipt.recordPreviewVisible(profileID: profileID,
                                        generation: generation, root: self.paths.rootDirectory)
                                }
                            }
                        }
                    }
                    command.present(drawable)
                    command.commit()
                    return command
                }
                guard let command else { return nil }
                await command.completed()
                if activeFrame.sequence == 1 {
                    WebKitQAImageFailureReceipt.recordMetalCheckpoint(
                        command.status == .completed ? .commandCompleted : .commandFailed,
                        profileID: profileID, generation: generation, sequence: activeFrame.sequence, root: fixtureRoot)
                }
                guard command.status == .completed else { return nil }
                if let sample {
                    let pixel = memory.contents().load(
                        fromByteOffset: WebKitFrameTransport.ClickPixels.sampleOffset(in: layout), as: UInt32.self)
                    await sample.didSample(pixel)
                }
                do {
                    try activeReader.send(.init(kind: .consumed, generation: generation,
                                                sequence: activeFrame.sequence), timeout: 2)
                    while !Task.isCancelled {
                        do {
                            let next = try activeReader.receive(timeout: 10)
                            return (activeReader, next)
                        } catch ProxyRelayPrivatePipe.Failure.timeout {
                            // A tab switch or a navigation can temporarily have no layer.
                            continue
                        }
                    }
                } catch { return nil }
                return nil
            }.value
            guard let updated else {
                requestCloseWebKitHost(profileID: profileID, generation: generation)
                return
            }
            (reader, frame) = updated
        }
    }

    private func dismissWebKitQAPreview(profileID: UUID, generation: UUID) {
        guard let preview = webKitQAPreviews[profileID], preview.generation == generation else { return }
        webKitQAPreviews.removeValue(forKey: profileID)
        preview.dismiss()
    }
    #endif

    #if NEANTIK_WEBKIT_PROXY_PRODUCTION
    private func dismissWebKitPresenter(profileID: UUID, generation: UUID) {
        guard let presenter = webKitPresenters[profileID], presenter.generation == generation else { return }
        webKitPresenters.removeValue(forKey: profileID)
        presenter.dismiss()
    }
    #endif

    private func requestCloseWebKitHost(profileID: UUID, generation: UUID, routeLost: Bool = false) {
        guard let client = webKitHostClients[profileID],
              client.session.generation == generation,
              webKitHostStopTasks[profileID] == nil else { return }
        #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
        dismissWebKitQAPreview(profileID: profileID, generation: generation)
        #endif
        #if NEANTIK_WEBKIT_PROXY_PRODUCTION
        dismissWebKitPresenter(profileID: profileID, generation: generation)
        #endif
        let broker = webKitHostBrokers[profileID]
        let fixtureRoot = paths.rootDirectory
        webKitHostStopTasks[profileID] = Task { @MainActor [weak self] in
            defer { self?.webKitHostStopTasks.removeValue(forKey: profileID) }
            do {
                try await client.close()
                WebKitQAImageFailureReceipt.recordNavigationStage(
                    await client.qaNavigationStage(), profileID: profileID,
                    root: fixtureRoot)
                WebKitQAImageFailureReceipt.recordWindowStage(
                    await client.qaWindowStage(), profileID: profileID,
                    root: fixtureRoot)
                WebKitQAImageFailureReceipt.recordTLSStage(
                    await client.qaTLSStage(), profileID: profileID,
                    root: fixtureRoot)
                #if NEANTIK_WEBKIT_PROXY_QUALIFICATION || NEANTIK_WEBKIT_PROXY_DIAGNOSTIC
                if let broker {
                    WebKitQAImageFailureReceipt.recordBrokerCounters(
                        broker.qaCounters(), profileID: profileID,
                        root: fixtureRoot)
                }
                #endif
                guard let self,
                      self.webKitHostClients[profileID]?.session.generation == generation else { return }
                self.webKitHostClients.removeValue(forKey: profileID)
                self.webKitHostBrokers.removeValue(forKey: profileID)
                self.webKitHostSaveFailureProfileIDs.remove(profileID)
                self.runningProfileIDs.remove(profileID)
                if routeLost {
                    self.lastError = "WebKit потерял сетевой маршрут. Профиль сохранён и закрыт. Откройте его заново для восстановления соединения."
                } else if !self.hasFailedWebKitSessionSave,
                          self.lastError == Self.webKitSessionSaveFailureMessage {
                    self.lastError = nil
                }
                self.webKitDidClose?(profileID, generation)
                await self.webKitLoopbackBrokerPool.stopIfIdle(
                    self.webKitHostClients.isEmpty && self.webKitHostStartingProfileIDs.isEmpty)
            } catch {
                WebKitQAImageFailureReceipt.recordNavigationStage(
                    await client.qaNavigationStage(), profileID: profileID,
                    root: fixtureRoot)
                WebKitQAImageFailureReceipt.recordWindowStage(
                    await client.qaWindowStage(), profileID: profileID,
                    root: fixtureRoot)
                WebKitQAImageFailureReceipt.recordTLSStage(
                    await client.qaTLSStage(), profileID: profileID,
                    root: fixtureRoot)
                #if NEANTIK_WEBKIT_PROXY_QUALIFICATION || NEANTIK_WEBKIT_PROXY_DIAGNOSTIC
                if let broker {
                    WebKitQAImageFailureReceipt.recordBrokerCounters(
                        broker.qaCounters(), profileID: profileID,
                        root: fixtureRoot)
                }
                #endif
                WebKitQAImageFailureReceipt.recordCloseStage(
                    await client.qaCloseStage(), root: fixtureRoot)
                // A failed save/close is a stop-network event. Never leave the
                // profile's route open while the child is unconfirmed.
                await broker?.revoke(Self.webKitRelayScope(for: client.session))
                if !(await client.isRunning), await client.abort(), let self,
                   self.webKitHostClients[profileID]?.session.generation == generation {
                    self.webKitHostClients.removeValue(forKey: profileID)
                    self.webKitHostBrokers.removeValue(forKey: profileID)
                    self.webKitHostSaveFailureProfileIDs.remove(profileID)
                    self.runningProfileIDs.remove(profileID)
                    self.lastError = "Окно WebKit завершилось без подтверждения сохранения. Данные профиля оставлены на месте; проверьте профиль перед повторным запуском."
                    self.webKitDidClose?(profileID, generation)
                    await self.webKitLoopbackBrokerPool.stopIfIdle(
                        self.webKitHostClients.isEmpty && self.webKitHostStartingProfileIDs.isEmpty)
                    return
                }
                self?.webKitHostSaveFailureProfileIDs.insert(profileID)
                self?.lastError = Self.webKitSessionSaveFailureMessage
            }
        }
    }

    private func webKitHostDidTerminate(_ session: WebKitHostIPC.Session, status: Int32) {
        let profileID = session.profileID
        let currentGeneration = webKitHostClients[profileID]?.session.generation
            ?? webKitHostGenerations[profileID]
        switch WebKitHostTerminationPolicy.action(
            exitedGeneration: session.generation,
            currentGeneration: currentGeneration,
            launchInProgress: webKitHostStartingProfileIDs.contains(profileID),
            closeInProgress: webKitHostStopTasks[profileID] != nil) {
        case .ignore:
            return
        case .deferUntilLaunchSettles:
            webKitHostUnexpectedExitGenerations[profileID] = session.generation
        case .reconcileUnexpectedExit:
            guard let client = webKitHostClients[profileID],
                  client.session.generation == session.generation,
                  webKitHostStopTasks[profileID] == nil else { return }
            #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
            dismissWebKitQAPreview(profileID: profileID, generation: session.generation)
            #endif
            #if NEANTIK_WEBKIT_PROXY_PRODUCTION
            dismissWebKitPresenter(profileID: profileID, generation: session.generation)
            #endif
            let broker = webKitHostBrokers[profileID]
            let fixtureRoot = paths.rootDirectory
            webKitHostStopTasks[profileID] = Task { @MainActor [weak self] in
                defer { self?.webKitHostStopTasks.removeValue(forKey: profileID) }
                // Revoke network access first. A host can close itself and
                // leave its save/close acknowledgements buffered at exit.
                await broker?.revoke(Self.webKitRelayScope(for: session))
                let savedAndClosed: Bool
                if status == EXIT_SUCCESS {
                    savedAndClosed = (try? await client.close()) != nil
                } else {
                    savedAndClosed = false
                }
                let cleanedUp = savedAndClosed ? true : await client.abort()
                WebKitQAImageFailureReceipt.recordNavigationStage(
                    await client.qaNavigationStage(), profileID: profileID, root: fixtureRoot)
                guard cleanedUp, let self,
                      self.webKitHostClients[profileID]?.session.generation == session.generation else {
                    self?.webKitHostSaveFailureProfileIDs.insert(profileID)
                    self?.lastError = Self.webKitSessionSaveFailureMessage
                    return
                }
                self.webKitHostClients.removeValue(forKey: profileID)
                self.webKitHostBrokers.removeValue(forKey: profileID)
                self.webKitHostSaveFailureProfileIDs.remove(profileID)
                self.runningProfileIDs.remove(profileID)
                if savedAndClosed {
                    self.lastError = "Окно WebKit закрылось. Профиль сохранён, его можно открыть снова."
                } else {
                    self.lastError = status == EXIT_SUCCESS
                        ? "Окно WebKit закрылось без подтверждения сохранения. Проверьте профиль перед повторным запуском."
                        : "Окно WebKit аварийно завершилось (код \(status)). Данные профиля не удалялись; проверьте профиль перед повторным запуском."
                }
                self.webKitDidClose?(profileID, session.generation)
                await self.webKitLoopbackBrokerPool.stopIfIdle(
                    self.webKitHostClients.isEmpty && self.webKitHostStartingProfileIDs.isEmpty)
            }
        }
    }

    /// System WebKit pages are hosted by this manager; close them before quit.
    /// Chromium processes retain their existing independent lifetime contract.
    func closeWebKitWindows() {
        for browser in Array(webKitBrowsers.values) + Array(temporaryWebKitWindows.values) { browser.close() }
        for (profileID, client) in webKitHostClients {
            requestCloseWebKitHost(profileID: profileID, generation: client.session.generation)
        }
    }

    /// Application termination must not end the process before WKDownload
    /// cancellation completes. Refuse quit on timeout; never claim settlement.
    func drainWebKitForQuit() async -> Bool {
        guard !webKitQuitPending else { return false }
        webKitQuitPending = true
        defer { webKitQuitPending = false }
        closeWebKitWindows()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while hasPendingWebKitWork, ContinuousClock.now < deadline {
            if hasFailedWebKitSessionSave { return false }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return !hasPendingWebKitWork
    }

    private func closingDeadlineIsCurrent(_ intent: ManagedBrowserClosingIntent) -> Bool {
        let age = now().timeIntervalSince(intent.requestedAt)
        return age >= 0 && age < 8
    }

    private func captureManagedClosingIntent(profileID: UUID, process: Process) -> ManagedBrowserClosingIntent? {
        guard let owner = managedLeaseOwners[profileID],
              let directory = managedBrowserDataDirectories[profileID],
              !unconfirmedRelayOwnerFences.values.contains(where: { $0.profileID == profileID }),
              let read = try? readLeaseEntry(profileID: profileID, lockURL: paths.lockFile(for: profileID)),
              case let .data(data) = read.entry, let entryIdentity = read.identity,
              let lock = try? Self.decodeLock(data), lock.phase == .running,
              lock.ownerToken == owner, lock.pid == process.processIdentifier,
              lock.managerPID == getpid(), lock.pendingRelayOwner == nil,
              lock.browserDataPath == directory.standardizedFileURL.path else { return nil }
        return ManagedBrowserClosingIntent(process: ObjectIdentifier(process), owner: owner,
            browserDataDirectory: directory, lease: data, entryIdentity: entryIdentity, requestedAt: now())
    }

    private func clearManagedClosingIntent(profileID: UUID) {
        managedClosingIntents.removeValue(forKey: profileID)
        if managedStopRequests[profileID] == nil {
            managedStopWarnings.removeValue(forKey: profileID)?.cancel()
        }
    }

    /// Revalidate only during lifecycle/reconcile work, never during every row
    /// render. An identical token alone cannot carry Stop across a replaced file.
    private func refreshManagedClosingIntent(profileID: UUID) {
        guard let intent = managedClosingIntents[profileID] else { return }
        guard !unconfirmedRelayOwnerFences.values.contains(where: { $0.profileID == profileID }),
              tombstoneRecoveryMessages[profileID] == nil,
              let read = try? readLeaseEntry(profileID: profileID, lockURL: paths.lockFile(for: profileID)),
              case let .data(data) = read.entry, data == intent.lease,
              read.identity == intent.entryIdentity else {
            clearManagedClosingIntent(profileID: profileID); return
        }
        if let process = processes[profileID], process.isRunning {
            guard ObjectIdentifier(process) == intent.process,
                  managedLeaseOwners[profileID] == intent.owner else {
                clearManagedClosingIntent(profileID: profileID); return
            }
        } else {
            guard let record = recoveryRecords[profileID], record.blockingManagerPID == nil,
                  record.expectedBrowserDataDirectory == intent.browserDataDirectory,
                  record.removableSnapshot == intent.lease, record.entryIdentity == intent.entryIdentity,
                  record.cleanupAuthority == nil || record.cleanupAuthority == .managedOwner(intent.owner),
                  externalLocks[profileID] == nil else {
                clearManagedClosingIntent(profileID: profileID); return
            }
        }
        if !closingDeadlineIsCurrent(intent) {
            managedClosingIntents.removeValue(forKey: profileID)
            if managedStopRequests[profileID] == intent.process { managedStopRequests.removeValue(forKey: profileID) }
            managedStopWarnings.removeValue(forKey: profileID)?.cancel()
            lastError = "Закрытие профиля занимает больше времени. NeAntik продолжает проверять браузер и прокси; повторный запуск заблокирован для защиты данных."
        }
    }

    func stop(profileID: UUID) {
        if let client = webKitHostClients[profileID] {
            requestCloseWebKitHost(profileID: profileID, generation: client.session.generation)
            return
        }
        if let browser = webKitBrowsers[profileID] { browser.close(); return }
        if processState(for: profileID) == .closing { return }

        if let process = processes[profileID] {
            if process.isRunning {
                let identity = ObjectIdentifier(process)
                guard managedStopRequests[profileID] != identity else { return }
                managedStopRequests[profileID] = identity
                let closing = captureManagedClosingIntent(profileID: profileID, process: process)
                managedClosingIntents[profileID] = closing
                guard managedProcessTerminator(process) else {
                    managedStopRequests.removeValue(forKey: profileID)
                    managedClosingIntents.removeValue(forKey: profileID)
                    lastError = "Не удалось запросить безопасное завершение браузера. Закрой его через меню «Выйти»; профиль останется заблокированным до завершения процессов."
                    return
                }
                managedStopWarnings[profileID] = Task { @MainActor [weak self, weak process] in
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    guard let self else { return }
                    let sameProcess = process.map { self.processes[profileID] === $0 && $0.isRunning } ?? false
                    let sameClosing = closing.map { self.managedClosingIntents[profileID] == $0 } ?? false
                    guard (sameProcess && self.managedStopRequests[profileID] == identity) || sameClosing else { return }
                    self.managedStopRequests.removeValue(forKey: profileID)
                    self.managedClosingIntents.removeValue(forKey: profileID)
                    self.managedStopWarnings.removeValue(forKey: profileID)
                    self.lastError = sameProcess
                        ? "Браузер ожидает завершения. Повтори остановку или закрой его через меню «Выйти». Принудительная остановка не выполняется, чтобы сохранить данные."
                        : "Закрытие профиля занимает больше времени. NeAntik продолжает проверять браузер и прокси; повторный запуск заблокирован для защиты данных."
                }
            } else {
                handleTermination(
                    profileID: profileID,
                    process: process
                )
            }
            return
        }
        if recoveryProfileIDs.contains(profileID) {
            lastError =
                "NeAntik не знает безопасный PID этого браузера. Закрой окно браузера вручную; профиль разблокируется после проверки."
            return
        }
        if let lock = externalLocks[profileID] {
            guard allowsExternalProcessSignaling else {
                lastError =
                    "Этот браузер запущен другим экземпляром NeAntik. Закрой его окно вручную; профиль разблокируется автоматически."
                return
            }
            switch processIdentityInspector(lock) {
            case .unrelated:
                handleTermination(profileID: profileID, process: nil)
                return
            case .unknown:
                lastError =
                    "Не удалось безопасно подтвердить процесс браузера. Закрой его окно вручную; профиль разблокируется после завершения процесса."
                return
            case .expected:
                break
            }
            guard externalStopTasks[profileID] == nil else {
                return
            }
            if processSignaler(lock.pid, SIGTERM) != 0 {
                if errno == ESRCH {
                    handleTermination(profileID: profileID, process: nil)
                    return
                }
                lastError = "Не удалось остановить процесс браузера."
                return
            }
            externalStopTasks[profileID] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    externalStopTasks.removeValue(forKey: profileID)
                }
                for _ in 0..<50 {
                    do {
                        try await Task.sleep(nanoseconds: 100_000_000)
                    } catch {
                        return
                    }
                    guard externalLocks[profileID] == lock else {
                        return
                    }
                    if !processLivenessValidator(lock.pid) {
                        handleTermination(
                            profileID: profileID,
                            process: nil
                        )
                        return
                    }
                }
                lastError =
                    "Браузер ещё останавливается. NeAntik оставил профиль заблокированным, чтобы защитить его данные."
            }
            return
        }
        handleTermination(profileID: profileID, process: nil)
    }

    private func handleTermination(profileID: UUID, process: Process?) {
        if let process {
            guard let current = processes[profileID],
                  current === process
            else {
                return
            }
        }
        defer { refreshManagedClosingIntent(profileID: profileID) }
        managedStopRequests.removeValue(forKey: profileID)
        managedSessionReceipts.removeValue(forKey: profileID)
        activeRelayOwners.removeValue(forKey: profileID)
        if managedClosingIntents[profileID] == nil {
            managedStopWarnings.removeValue(forKey: profileID)?.cancel()
        }
        let managedOwner = managedLeaseOwners.removeValue(
            forKey: profileID
        )
        let externalLock = externalLocks[profileID]
        let lockURL = paths.lockFile(for: profileID)
        let browserDataDirectory =
            managedBrowserDataDirectories.removeValue(forKey: profileID) ??
            paths.browserDataDirectory(for: profileID)
        let removableSnapshot = currentLeaseSnapshot(
            profileID: profileID,
            managedOwner: managedOwner,
            externalLock: externalLock
        )
        processes.removeValue(forKey: profileID)
        externalStopTasks[profileID]?.cancel()
        externalStopTasks.removeValue(forKey: profileID)
        externalObservationTasks[profileID]?.cancel()
        externalObservationTasks.removeValue(forKey: profileID)
        recoveryObservationTasks[profileID]?.cancel()
        recoveryObservationTasks.removeValue(forKey: profileID)
        externalLocks.removeValue(forKey: profileID)
        externalUnverifiedProfileIDs.remove(profileID)
        recoveryProfileIDs.remove(profileID)
        recoveryRecords.removeValue(forKey: profileID)

        switch browserDataProcessInspector(browserDataDirectory) {
        case .absent:
            let authority: BrowserLeaseCleanupAuthority?
            let outcome: BrowserLeaseCleanupOutcome
            if let managedOwner {
                authority = .managedOwner(managedOwner)
                outcome = removeLockIfOwned(
                    profileID: profileID,
                    ownerToken: managedOwner
                )
            } else if let externalLock {
                authority = .external(externalLock)
                outcome = removeLockIfMatches(
                    externalLock,
                    profileID: profileID,
                    at: lockURL
                )
            } else {
                authority = nil
                outcome = .removedOrMissing
            }
            switch outcome {
            case .removedOrMissing:
                runningProfileIDs.remove(profileID)
                beginEphemeralCleanupIfNeeded(profileID: profileID)
                cleanupTransientProfileDirectoryIfSafe(profileID: profileID)
            case .replacementPresent:
                if processInventoryProvider != nil,
                   lastReconciledProfiles.contains(where: { $0.id == profileID }) {
                    reconcile(profiles: lastReconciledProfiles)
                } else {
                    reconcileProfile(profileID: profileID)
                }
            case .retryRequired:
                registerRecovery(
                    profileID: profileID, lockURL: lockURL,
                    expectedBrowserDataDirectory: browserDataDirectory,
                    removableSnapshot: removableSnapshot,
                    blockingManagerPID: nil, cleanupAuthority: authority,
                    deferInitialResolution: true, surfaceMessage: false,
                    message: "Браузер завершён. NeAntik ожидает освобождения файла запуска и повторно проверит его владельца."
                )
            }
        case .found, .unknown:
            registerRecovery(
                profileID: profileID,
                lockURL: lockURL,
                expectedBrowserDataDirectory: browserDataDirectory,
                removableSnapshot: removableSnapshot,
                blockingManagerPID: nil,
                cleanupAuthority: managedOwner.map { .managedOwner($0) },
                surfaceMessage: false,
                message:
                    "Основной процесс браузера завершён, но его вспомогательные процессы ещё используют данные профиля. Профиль разблокируется автоматически после их завершения."
            )
        }
    }

    private func currentLeaseSnapshot(
        profileID: UUID,
        managedOwner: UUID?,
        externalLock: BrowserProcessLock?
    ) -> Data? {
        let lockURL = paths.lockFile(for: profileID)
        return try? paths.withProcessLockGuard(for: profileID) {
            guard try paths.privateFileEntryKind(lockURL) == .regular,
                  let data = try? Data(contentsOf: lockURL),
                  let current = try? Self.decodeLock(data)
            else {
                return nil
            }
            if let managedOwner {
                return current.ownerToken == managedOwner ? data : nil
            }
            if let externalLock {
                return current == externalLock ? data : nil
            }
            return nil
        }
    }

    private nonisolated static func isProcessAlive(_ pid: pid_t) -> Bool {
        DarwinBrowserProcessInventoryProvider.isProcessAlive(pid)
    }

    private func observeExternalProcess(
        profileID: UUID,
        lock: BrowserProcessLock
    ) {
        externalObservationTasks[profileID]?.cancel()
        guard passiveObservationsEnabled else {
            externalObservationTasks.removeValue(forKey: profileID)
            return
        }
        externalObservationTasks[profileID] = Task {
            [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(
                        nanoseconds: observationIntervalNanoseconds
                    )
                } catch {
                    return
                }
                guard externalLocks[profileID] == lock else {
                    return
                }
                if !processLivenessValidator(lock.pid) {
                    handleTermination(
                        profileID: profileID,
                        process: nil
                    )
                    return
                }
            }
        }
    }

    private func registerRecovery(
        profileID: UUID,
        lockURL: URL,
        expectedBrowserDataDirectory: URL,
        removableSnapshot: Data?,
        blockingManagerPID: pid_t?,
        startingCreatedAt: Date? = nil,
        cleanupAuthority: BrowserLeaseCleanupAuthority? = nil,
        browserDataProcessInspector:
            ((URL) -> BrowserDataProcessInspection)? = nil,
        relayOwnerInspection: BrowserDataProcessInspection? = nil,
        deferInitialResolution: Bool = false,
        surfaceMessage: Bool = true,
        message: String
    ) {
        externalLocks.removeValue(forKey: profileID)
        externalUnverifiedProfileIDs.remove(profileID)
        recoveryProfileIDs.insert(profileID)
        runningProfileIDs.insert(profileID)
        let entryIdentity = try? paths.withProcessLockGuard(
            for: profileID
        ) {
            try paths.privateFileEntryIdentity(lockURL)
        }
        let record = BrowserProcessRecoveryRecord(
            lockURL: lockURL,
            expectedBrowserDataDirectory: expectedBrowserDataDirectory,
            removableSnapshot: removableSnapshot,
            blockingManagerPID: blockingManagerPID,
            startingCreatedAt: startingCreatedAt,
            message: message,
            entryIdentity: entryIdentity ?? nil,
            cleanupAuthority: cleanupAuthority
        )
        recoveryRecords[profileID] = record
        if surfaceMessage {
            lastError = message
        }
        let effectiveBrowserDataProcessInspector =
            browserDataProcessInspector ??
            self.browserDataProcessInspector
        if !deferInitialResolution {
            if resolveRecoveryIfSafe(
                profileID: profileID,
                record: record,
                browserDataProcessInspector:
                    effectiveBrowserDataProcessInspector,
                relayOwnerInspection: relayOwnerInspection
            ) {
                return
            }
        }
        observeRecovery(profileID: profileID, record: record)
    }

    private func observeRecovery(
        profileID: UUID,
        record: BrowserProcessRecoveryRecord
    ) {
        if processInventoryProvider != nil {
            recoveryObservationTasks[profileID]?.cancel()
            recoveryObservationTasks.removeValue(forKey: profileID)
            ensurePassiveInventoryObservation()
            return
        }
        recoveryObservationTasks[profileID]?.cancel()
        guard passiveObservationsEnabled else {
            recoveryObservationTasks.removeValue(forKey: profileID)
            return
        }
        recoveryObservationTasks[profileID] = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(
                        nanoseconds: observationIntervalNanoseconds
                    )
                } catch {
                    return
                }
                guard recoveryRecords[profileID] == record else {
                    return
                }
                if resolveRecoveryIfSafe(
                    profileID: profileID,
                    record: record
                ) {
                    return
                }
            }
        }
    }

    private func ensurePassiveInventoryObservation() {
        guard passiveObservationsEnabled,
              passiveInventoryObservationTask == nil
        else {
            return
        }
        passiveInventoryObservationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?
                    .observationIntervalNanoseconds
                else {
                    return
                }
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let processInventoryProvider =
                          self?.processInventoryProvider
                else {
                    return
                }
                guard let self else { return }
                guard let updateActivity = try? ApplicationUpdateAdmission.shared.beginActivity() else { return }
                defer { ApplicationUpdateAdmission.shared.finishActivity(updateActivity) }
                let recordsBeforeCapture = Array(recoveryRecords)
                let ownerWasAlive = Dictionary(
                    uniqueKeysWithValues:
                        recordsBeforeCapture.compactMap {
                            profileID, record in
                            record.blockingManagerPID.map {
                                (
                                    profileID,
                                    self.processLivenessValidator($0)
                                )
                            }
                        }
                )
                let inventory = await Task.detached(priority: .utility) {
                    processInventoryProvider()
                }.value
                guard !Task.isCancelled,
                      passiveObservationsEnabled
                else {
                    return
                }
                let records = Array(recoveryRecords)
                guard !records.isEmpty else {
                    passiveInventoryObservationTask = nil
                    return
                }
                for (profileID, record) in records {
                    guard recoveryRecords[profileID] == record else {
                        continue
                    }
                    if let managerPID = record.blockingManagerPID {
                        let ownerWasConfirmedDead =
                            ownerWasAlive[profileID] == false &&
                            !processLivenessValidator(managerPID)
                        let startingAge = record.startingCreatedAt.map {
                            self.now().timeIntervalSince($0)
                        }
                        let expiredStartingAttempt = startingAge.map {
                            $0 >= self.startingLeaseTimeout
                        } ?? false
                        // A manager process can remain alive after its launch
                        // task has failed or stalled. Age alone is insufficient:
                        // resolveRecoveryIfSafe still proves BrowserData and
                        // relay-owner absence, then removes only the same lock
                        // snapshot. The launch path fences Process.run against
                        // that same lock under the profile guard.
                        guard ownerWasConfirmedDead || expiredStartingAttempt
                        else {
                            continue
                        }
                    }
                    _ = resolveRecoveryIfSafe(
                        profileID: profileID,
                        record: record,
                        browserDataProcessInspector:
                            inventory.inspectBrowserDataProcess,
                        relayOwnerInspection: inventory.inspectPotentialRelayOwnerProcesses()
                    )
                }
            }
        }
    }

    private func observeDeletionTombstone(profileID: UUID) {
        tombstoneObservationTasks[profileID]?.cancel()
        guard passiveObservationsEnabled else {
            tombstoneObservationTasks.removeValue(forKey: profileID)
            return
        }
        tombstoneObservationTasks[profileID] = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(
                        nanoseconds: observationIntervalNanoseconds
                    )
                } catch {
                    return
                }
                let kind = try? self.paths.withProcessLockGuard(
                    for: profileID
                ) {
                    try self.paths.privateFileEntryKind(
                        self.paths.profileDeletionTombstone(
                            for: profileID
                        )
                    )
                }
                guard kind == .missing else {
                    continue
                }
                reconcileProfile(profileID: profileID)
                return
            }
        }
    }

    private func resolveRecoveryIfSafe(
        profileID: UUID,
        record: BrowserProcessRecoveryRecord,
        browserDataProcessInspector:
            ((URL) -> BrowserDataProcessInspection)? = nil,
        relayOwnerInspection: BrowserDataProcessInspection? = nil
    ) -> Bool {
        defer { refreshManagedClosingIntent(profileID: profileID) }
        let effectiveBrowserDataProcessInspector =
            browserDataProcessInspector ??
            self.browserDataProcessInspector
        guard unconfirmedRelayOwnersAreAbsent(profileID: profileID) else { return false }
        switch recoveryEntryChange(
            profileID: profileID,
            record: record
        ) {
        case .changed:
            clearRecoveryState(profileID: profileID, record: record)
            if processInventoryProvider != nil,
               lastReconciledProfiles.contains(where: { $0.id == profileID }) {
                reconcile(profiles: lastReconciledProfiles)
            } else {
                reconcileProfile(profileID: profileID)
            }
            return true
        case .missing:
            guard effectiveBrowserDataProcessInspector(
                record.expectedBrowserDataDirectory
            ) == .absent else {
                return false
            }
            clearRecoveryState(profileID: profileID, record: record)
            reconcileProfile(profileID: profileID)
            return true
        case .unsafe, .unavailable:
            return false
        case .unchanged:
            break
        }

        let startingAge = record.startingCreatedAt.map {
            now().timeIntervalSince($0)
        }
        if let managerPID = record.blockingManagerPID,
           processLivenessValidator(managerPID)
        {
            guard let startingAge else {
                return false
            }
            if startingAge < 0 ||
                startingAge < startingLeaseTimeout
            {
                return false
            }
        }
        guard effectiveBrowserDataProcessInspector(
            record.expectedBrowserDataDirectory
        ) == .absent else {
            return false
        }
        guard removeRecoveryEntryIfSafe(
            profileID: profileID,
            record: record,
            browserDataProcessInspector: effectiveBrowserDataProcessInspector,
            relayOwnerInspection: relayOwnerInspection ?? potentialRelayOwnerInspector()
        ) else {
            return false
        }
        clearRecoveryState(profileID: profileID, record: record)
        return true
    }

    private func clearRecoveryState(
        profileID: UUID,
        record: BrowserProcessRecoveryRecord
    ) {
        if let intent = managedClosingIntents[profileID], intent.lease == record.removableSnapshot,
           intent.browserDataDirectory == record.expectedBrowserDataDirectory {
            clearManagedClosingIntent(profileID: profileID)
        }
        recoveryObservationTasks[profileID]?.cancel()
        recoveryObservationTasks.removeValue(forKey: profileID)
        recoveryRecords.removeValue(forKey: profileID)
        recoveryProfileIDs.remove(profileID)
        if processes[profileID]?.isRunning != true,
           externalLocks[profileID] == nil
        {
            runningProfileIDs.remove(profileID)
        }
        if lastError == record.message {
            lastError = nil
        }
        if recoveryRecords.isEmpty {
            passiveInventoryObservationTask?.cancel()
            passiveInventoryObservationTask = nil
        }
        beginEphemeralCleanupIfNeeded(profileID: profileID)
        cleanupTransientProfileDirectoryIfSafe(profileID: profileID)
    }

    var hasPendingEphemeralWork: Bool {
        !ephemeralCleanupTasks.isEmpty || !ephemeralCleanupFailures.isEmpty ||
        lastReconciledProfiles.contains { $0.privacyPolicy.retention == .ephemeral && runningProfileIDs.contains($0.id) } ||
        managedEphemeralProfiles.keys.contains { runningProfileIDs.contains($0) }
    }

    /// Quit waits only for disposable sessions. Persistent Chromium sessions keep
    /// their existing manager-exit behavior. Never force-kill a stalled process.
    func drainEphemeralForQuit() async -> Bool {
        ephemeralQuitPending = true
        defer { ephemeralQuitPending = false }
        var profiles = managedEphemeralProfiles
        for profile in lastReconciledProfiles where profile.privacyPolicy.retention == .ephemeral { profiles[profile.id] = profile }
        for profile in profiles.values {
            if processState(for: profile.id).canRequestStop && runningProfileIDs.contains(profile.id) {
                stop(profileID: profile.id)
            } else if ephemeralCleanupFailures.contains(profile.id) {
                retryEphemeralCleanup(profile: profile)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while hasPendingEphemeralWork && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return false }
        }
        return !hasPendingEphemeralWork
    }

    /// An explicit retry never relaxes process, metadata or directory custody.
    func retryEphemeralCleanup(profile: BrowserProfile) {
        guard ephemeralCleanupFailures.contains(profile.id) else { return }
        beginEphemeralCleanupIfNeeded(profile: profile, onlyIfPending: false)
    }

    private func beginEphemeralCleanupIfNeeded(profileID: UUID) {
        guard let profile = lastReconciledProfiles.first(where: { $0.id == profileID }) ?? managedEphemeralProfiles[profileID] else { return }
        beginEphemeralCleanupIfNeeded(profile: profile, onlyIfPending: true)
    }

    private func beginEphemeralCleanupIfNeeded(profile: BrowserProfile, onlyIfPending: Bool) {
        guard profile.privacyPolicy.retention == .ephemeral,
              ephemeralCleanupTasks[profile.id] == nil else { return }
        let savedPaths = paths
        let provider = processInventoryProvider
        ephemeralCleanupPending.insert(profile.id)
        ephemeralCleanupFailures.remove(profile.id)
        ephemeralCleanupTasks[profile.id] = Task { [weak self] in
            guard let self else { return }
            do {
                let pending = try await Task.detached(priority: .utility) {
                    try EphemeralProfileStorage.pending(paths: savedPaths, profile: profile)
                }.value
                if pending || !onlyIfPending {
                    guard let provider else { throw EphemeralProfileStorageError() }
                    let inspection = await Task.detached(priority: .utility) {
                        provider().inspectBrowserDataProcess(savedPaths.browserDataDirectory(for: profile.id))
                    }.value
                    if case .found = inspection {
                        // Startup can discover an ordinary still-running session.
                        // Its termination callback will request cleanup later.
                        self.ephemeralCleanupPending.remove(profile.id)
                        self.ephemeralCleanupTasks.removeValue(forKey: profile.id)
                        return
                    }
                    try await self.withVerifiedStoppedProfileMaintenance(profile: profile) { authority in
                        // Keep metadata unchanged throughout detach and deletion. The
                        // authority itself also rechecks lease and live processes.
                        try ProfileStore.withPersistedLaunchSnapshot(profile, paths: savedPaths) {
                            try EphemeralProfileStorage.clear(paths: savedPaths, profile: profile,
                                validateAuthority: {
                                    try authority.validate(browserData: savedPaths.browserDataDirectory(for: profile.id))
                                }, requireAbsent: { url in
                                    switch provider().inspectBrowserDataProcess(url) {
                                    case .absent: break
                                    case .found, .unknown: throw EphemeralProfileStorageError()
                                    }
                                })
                        }
                    }
                }
                self.ephemeralCleanupFailures.remove(profile.id)
                self.managedEphemeralProfiles.removeValue(forKey: profile.id)
                if self.lastError == EphemeralProfileStorageError().localizedDescription { self.lastError = nil }
            } catch {
                self.ephemeralCleanupFailures.insert(profile.id)
                self.lastError = EphemeralProfileStorageError().localizedDescription
            }
            self.ephemeralCleanupPending.remove(profile.id)
            self.ephemeralCleanupTasks.removeValue(forKey: profile.id)
        }
    }

    private func cleanupTransientProfileDirectoryIfSafe(
        profileID: UUID
    ) {
        guard transientEmptyProfileDirectoryIDs.contains(profileID)
        else {
            return
        }
        let directory = paths.profileDirectory(for: profileID)
        let lockURL = paths.lockFile(for: profileID)
        do {
            guard try paths.privateFileEntryKind(lockURL) == .missing,
                  FileManager.default.fileExists(atPath: directory.path),
                  try FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil
                  ).isEmpty
            else {
                return
            }
            try FileManager.default.removeItem(at: directory)
            transientEmptyProfileDirectoryIDs.remove(profileID)
        } catch {
            // A non-empty or concurrently changed directory belongs to the
            // user. Leaving it is safer than attempting recursive cleanup.
        }
    }

    private func recoveryEntryChange(
        profileID: UUID,
        record: BrowserProcessRecoveryRecord
    ) -> BrowserRecoveryEntryChange {
        let readResult: BrowserLeaseReadResult
        do {
            readResult = try readLeaseEntry(
                profileID: profileID,
                lockURL: record.lockURL
            )
        } catch {
            return .unavailable
        }
        // A contended termination can have no initial snapshot. Its original
        // owner token is still authority; a replacement never acquires that
        // authority merely because it occupies the same path.
        if let authority = record.cleanupAuthority {
            switch readResult.entry {
            case .missing: return .missing
            case .unsafe: return .unsafe
            case .unreadable: return .unavailable
            case let .data(data):
                guard let current = try? Self.decodeLock(data),
                      authority.matches(current),
                      current.browserDataPath == record.expectedBrowserDataDirectory.standardizedFileURL.path
                else { return .changed }
                if let snapshot = record.removableSnapshot {
                    return data == snapshot && readResult.identity == record.entryIdentity ? .unchanged : .changed
                }
                return .unchanged
            }
        }
        if readResult.identity != record.entryIdentity {
            return .changed
        }
        switch readResult.entry {
        case .missing:
            return .missing
        case .unsafe:
            return .unsafe
        case .unreadable:
            return .unavailable
        case let .data(data):
            guard let snapshot = record.removableSnapshot else {
                return .changed
            }
            return data == snapshot ? .unchanged : .changed
        }
    }

    private func removeRecoveryEntryIfSafe(
        profileID: UUID,
        record: BrowserProcessRecoveryRecord,
        browserDataProcessInspector: (URL) -> BrowserDataProcessInspection,
        relayOwnerInspection: BrowserDataProcessInspection
    ) -> Bool {
        do {
            return try paths.withProcessLockGuard(for: profileID) {
                let entryKind = try paths.privateFileEntryKind(record.lockURL)
                switch entryKind {
                case .missing:
                    return true
                case .unsafe:
                    return false
                case .regular:
                    if let authority = record.cleanupAuthority {
                        guard browserDataProcessInspector(record.expectedBrowserDataDirectory) == .absent,
                              let data = try? Data(contentsOf: record.lockURL),
                              let current = try? Self.decodeLock(data),
                              authority.matches(current),
                              current.browserDataPath == record.expectedBrowserDataDirectory.standardizedFileURL.path
                        else { return false }
                        if let snapshot = record.removableSnapshot {
                            guard data == snapshot,
                                  try paths.privateFileEntryIdentity(record.lockURL) == record.entryIdentity
                            else { return false }
                        }
                        return removeLockIfSnapshotMatchesWhileGuardHeld(profileID: profileID, lockURL: record.lockURL, snapshot: data, relayOwnerInspection: relayOwnerInspection)
                    }
                    guard let snapshot = record.removableSnapshot else {
                        return false
                    }
                    return removeLockIfSnapshotMatchesWhileGuardHeld(
                        profileID: profileID, lockURL: record.lockURL,
                        snapshot: snapshot, relayOwnerInspection: relayOwnerInspection
                    )
                }
            }
        } catch {
            return false
        }
    }

    private func acquireLease(
        _ lock: BrowserProcessLock,
        profileID: UUID,
        at lockURL: URL,
        browserDataDirectory: URL,
        expectedProfile: BrowserProfile? = nil,
        allowsUnknownBrowserDataInspection: Bool = false
    ) throws {
        try paths.withProcessLockGuard(for: profileID) {
            guard unconfirmedRelayOwnersAreAbsent(profileID: profileID) else { throw ProfileProcessBusyError() }
            let reserve = { [self] in
            switch try paths.privateFileEntryKind(
                paths.profileDeletionTombstone(for: profileID)
            ) {
            case .regular, .unsafe:
                throw BrowserProfileDeletedError()
            case .missing:
                break
            }
            switch try paths.privateFileEntryKind(lockURL) {
            case .regular, .unsafe:
                throw POSIXError(.EEXIST)
            case .missing:
                break
            }
            let inspection = browserDataProcessInspector(
                browserDataDirectory
            )
            guard inspection == .absent ||
                    (
                        inspection == .unknown &&
                        allowsUnknownBrowserDataInspection
                    )
            else {
                throw BrowserProfileLeaseUnavailableError(
                    inspection: inspection
                )
            }
            let canonicalBrowserDataDirectory =
                paths.browserDataDirectory(for: profileID)
                    .standardizedFileURL
            if browserDataDirectory.standardizedFileURL ==
                canonicalBrowserDataDirectory {
                try paths.prepareProfileDirectories(for: profileID)
            }
            try FileManager.default.createDirectory(
                at: browserDataDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: browserDataDirectory.path
            )
            try paths.createPrivateFileExclusively(
                Self.encodeLock(lock),
                at: lockURL
            )
            }
            if let expectedProfile {
                try ProfileStore.withValidatedLaunchSnapshot(expectedProfile, paths: paths, operation: reserve)
            } else { try reserve() }
        }
    }

    private func writeOwnedLease(
        _ lock: BrowserProcessLock,
        profileID: UUID,
        ownerToken: UUID,
        at lockURL: URL
    ) throws {
        try paths.withProcessLockGuard(for: profileID) {
            let currentData = try Data(contentsOf: lockURL)
            let current = try Self.decodeLock(currentData)
            guard current.ownerToken == ownerToken else {
                throw POSIXError(.EBUSY)
            }
            try paths.writePrivateFile(Self.encodeLock(lock), to: lockURL)
        }
    }

    @discardableResult
    private func removeLockIfOwned(
        profileID: UUID,
        ownerToken: UUID
    ) -> BrowserLeaseCleanupOutcome {
        let lockURL = paths.lockFile(for: profileID)
        do {
            return try paths.withProcessLockGuard(for: profileID) {
                switch try readLeaseEntryWhileGuardHeld(lockURL: lockURL) {
                case .missing: return .removedOrMissing
                case .unsafe, .unreadable: return .retryRequired
                case let .data(data):
                    guard let lock = try? Self.decodeLock(data) else { return .retryRequired }
                    guard lock.ownerToken == ownerToken else { return .replacementPresent }
                    return removeLockIfSnapshotMatchesWhileGuardHeld(
                    profileID: profileID, lockURL: lockURL,
                    snapshot: data
                    ) ? .removedOrMissing : .retryRequired
                }
            }
        } catch {
            return .retryRequired
        }
    }

    @discardableResult
    private func removeLockIfMatches(
        _ expected: BrowserProcessLock,
        profileID: UUID,
        at lockURL: URL
    ) -> BrowserLeaseCleanupOutcome {
        do {
            return try paths.withProcessLockGuard(for: profileID) {
                switch try readLeaseEntryWhileGuardHeld(lockURL: lockURL) {
                case .missing: return .removedOrMissing
                case .unsafe, .unreadable: return .retryRequired
                case let .data(data):
                    guard let current = try? Self.decodeLock(data) else { return .retryRequired }
                    guard current == expected else { return .replacementPresent }
                    return removeLockIfSnapshotMatchesWhileGuardHeld(
                    profileID: profileID, lockURL: lockURL,
                    snapshot: data
                    ) ? .removedOrMissing : .retryRequired
                }
            }
        } catch {
            return .retryRequired
        }
    }

    private func removeLockIfSnapshotMatches(
        profileID: UUID,
        lockURL: URL,
        snapshot: Data,
        expectedIdentity: PrivateFileEntryIdentity?
    ) -> Bool {
        do {
            return try paths.withProcessLockGuard(for: profileID) {
                guard expectedIdentity != nil,
                      try paths.privateFileEntryIdentity(lockURL) ==
                        expectedIdentity
                else {
                    return false
                }
                return removeLockIfSnapshotMatchesWhileGuardHeld(
                    profileID: profileID, lockURL: lockURL,
                    snapshot: snapshot
                )
            }
        } catch {
            return false
        }
    }

    private func removeLockIfSnapshotMatchesWhileGuardHeld(
        profileID: UUID,
        lockURL: URL,
        snapshot: Data,
        relayOwnerInspection: BrowserDataProcessInspection = .unknown
    ) -> Bool {
        guard unconfirmedRelayOwnersAreAbsent(profileID: profileID),
              (try? paths.privateFileEntryKind(lockURL)) == .regular,
              let current = try? Data(contentsOf: lockURL),
              current == snapshot
        else {
            return false
        }
        // A browser can exit just before its independent owner drains. Keep
        // the durable fence until that exact owner generation is absent too.
        if let lock = try? Self.decodeLock(current) {
            if let relay = lock.relay {
                guard relay.ownerIsAbsent(inspect: ProxyRelaySocketOwnerInspector.processIdentity,
                                          isAlive: processLivenessValidator) else { return false }
            }
            if let pending = lock.pendingRelayOwner {
                guard pending.ownerIsAbsent(inspect: ProxyRelaySocketOwnerInspector.processIdentity,
                                            isAlive: processLivenessValidator) else { return false }
            }
        } else {
            // Truncation may hide schema3 fields. BrowserData absence alone
            // cannot prove that an independent relay has drained.
            guard relayOwnerInspection == .absent else { return false }
        }
        do {
            try FileManager.default.removeItem(at: lockURL)
            return true
        } catch {
            return false
        }
    }

    private func readLeaseEntry(
        profileID: UUID,
        lockURL: URL
    ) throws -> BrowserLeaseReadResult {
        try paths.withProcessLockGuard(for: profileID) {
            let entry = try readLeaseEntryWhileGuardHeld(lockURL: lockURL)
            let identity = try paths.privateFileEntryIdentity(lockURL)
            return BrowserLeaseReadResult(
                entry: entry,
                identity: identity
            )
        }
    }

    private func readLeaseEntryWhileGuardHeld(
        lockURL: URL
    ) throws -> BrowserLeaseEntrySnapshot {
        switch try paths.privateFileEntryKind(lockURL) {
        case .missing:
            return .missing
        case .unsafe:
            return .unsafe
        case .regular:
            do {
                return .data(try Data(contentsOf: lockURL))
            } catch {
                return .unreadable
            }
        }
    }

    private static func encodeLock(_ lock: BrowserProcessLock) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(lock)
    }

    nonisolated private static func decodeLock(
        _ data: Data
    ) throws -> BrowserProcessLock {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BrowserProcessLock.self, from: data)
    }

    private static func isMissingPathError(_ error: Error) -> Bool {
        if let error = error as? POSIXError {
            return error.code == .ENOENT
        }
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain &&
            error.code == NSFileNoSuchFileError
    }

    private static func isExistingPathError(_ error: Error) -> Bool {
        if let error = error as? POSIXError {
            return error.code == .EEXIST
        }
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain &&
            error.code == NSFileWriteFileExistsError
    }

    private func prepareDiagnosticLog(_ url: URL) throws {
        try paths.validatePrivateFile(url)
        if !FileManager.default.fileExists(atPath: url.path) {
            try paths.writePrivateFile(Data(), to: url)
            return
        }
        let attributes = try FileManager.default.attributesOfItem(
            atPath: url.path
        )
        if let size = attributes[.size] as? NSNumber,
           size.intValue > 64_000 {
            try paths.writePrivateFile(Data(), to: url)
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private func appendDiagnostic(
        _ message: String,
        to url: URL
    ) throws {
        try prepareDiagnosticLog(url)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(timestamp) \(message)\n".utf8))
    }

    private nonisolated static func inspectProcess(
        _ lock: BrowserProcessLock
    ) -> BrowserProcessIdentityInspection {
        DarwinBrowserProcessInventoryProvider()
            .capture()
            .inspectProcess(lock)
    }

    private nonisolated static func inspectBrowserDataProcess(
        _ browserDataDirectory: URL
    ) -> BrowserDataProcessInspection {
        DarwinBrowserProcessInventoryProvider()
            .capture()
            .inspectBrowserDataProcess(browserDataDirectory)
    }

    nonisolated static func arguments(
        _ arguments: [String],
        useBrowserDataPath expectedPath: String
    ) -> Bool {
        let standardizedExpected = URL(
            fileURLWithPath: expectedPath
        ).standardizedFileURL.path
        for (index, argument) in arguments.enumerated() {
            if argument.hasPrefix("--user-data-dir=") {
                let value = String(
                    argument.dropFirst("--user-data-dir=".count)
                )
                if URL(fileURLWithPath: value)
                    .standardizedFileURL.path == standardizedExpected
                {
                    return true
                }
            } else if argument == "--user-data-dir",
                      arguments.indices.contains(index + 1),
                      URL(fileURLWithPath: arguments[index + 1])
                        .standardizedFileURL.path == standardizedExpected
            {
                return true
            }
        }
        return false
    }

}
/// Borrowed authority exists only while its manager retains the process lease.
/// It cannot be constructed by a UI/MCP draft, persisted, or used after the
/// worker returns. The production inventory also refuses another historical
/// GUI/stdio manager or unknown inspection before each durable mutation.
/// Borrowed authority remains valid only during the owning maintenance worker.
/// The process guard blocks cooperating launches; fresh inventory catches a
/// browser started outside the manager. This is not an atomic OS-wide lock.
final class StoppedProfileMaintenanceAuthority: @unchecked Sendable {
    private let browserData: URL
    private let inspect: @Sendable () throws -> Void
    private let stateLock = NSLock()
    private var active = true
    fileprivate init(browserData: URL, inspect: @escaping @Sendable () throws -> Void) {
        self.browserData = browserData; self.inspect = inspect
    }
    func validate(browserData: URL) throws {
        stateLock.lock(); defer { stateLock.unlock() }
        guard active, browserData == self.browserData else { throw ProfileProcessBusyError() }
        try inspect()
    }
    fileprivate func invalidate() { stateLock.lock(); active = false; stateLock.unlock() }
}

final class StoppedProfileRestoreAuthority: @unchecked Sendable {
    let profileID: UUID
    private let paths: AppPaths
    private let retainedTree: URL
    private let lease: PrivateFileGuardLease
    private let inspection: @Sendable () throws -> Void
    private let stateLock = NSLock()
    private var active = true

    fileprivate init(profileID: UUID, retainedTree: URL, paths: AppPaths, lease: PrivateFileGuardLease, inspection: @escaping @Sendable () throws -> Void) {
        self.profileID = profileID; self.retainedTree = retainedTree; self.paths = paths; self.lease = lease; self.inspection = inspection
    }
    func validate(paths: AppPaths) throws {
        stateLock.lock(); defer { stateLock.unlock() }
        guard active, paths.rootDirectory == self.paths.rootDirectory else { throw BrowserDataRestoreError.authorityRequired }
        try inspection()
    }
    func validate(paths: AppPaths, profileID: UUID, retainedTree: URL) throws {
        guard profileID == self.profileID, retainedTree.path == self.retainedTree.path else {
            throw BrowserDataRestoreError.authorityRequired
        }
        try validate(paths: paths)
    }

    fileprivate func invalidate() {
        stateLock.lock(); defer { stateLock.unlock() }
        active = false; lease.release()
    }
    deinit { invalidate() }
}
