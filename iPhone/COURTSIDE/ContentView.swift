import SwiftUI
import UIKit
import WebKit
import Combine
import AVFoundation
import AuthenticationServices
import CryptoKit
import Security

enum BATBrand {
    static let purple = UIColor(red: 81/255, green: 42/255, blue: 125/255, alpha: 1)
    static let yellow = UIColor(red: 1, green: 254/255, blue: 15/255, alpha: 1)
}

@MainActor
final class BATOrientation: NSObject, UIApplicationDelegate {
    static var allowed: UIInterfaceOrientationMask = .landscape

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.allowed
    }

    static func showProducer() {
        change(to: .portrait)
    }

    static func showCamera(preferred: UIInterfaceOrientationMask) {
        allowed = .landscape
        request(preferred)
    }

    private static func change(to mask: UIInterfaceOrientationMask) {
        allowed = mask
        request(mask)
    }

    private static func request(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            NSLog("BAT tv: orientamento richiesto non disponibile: %@", error.localizedDescription)
        }
    }
}

struct ContentView: View {
    @StateObject private var camera = CameraEngine()
    @State private var showFacebookProducer = false
    @State private var showSplash = true
    @State private var cameraOrientation: UIInterfaceOrientationMask = .landscapeRight
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(view: camera.preview).ignoresSafeArea()
            BATHybridView(camera: camera, openFacebookProducer: {
                let sceneOrientation = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .first(where: { $0.activationState == .foregroundActive })?.interfaceOrientation
                cameraOrientation = sceneOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight
                camera.setProducerVisible(true)
                showFacebookProducer = true
                BATOrientation.showProducer()
            }).ignoresSafeArea()
            if showSplash {
                BATLaunchSplash()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeOut(duration: 0.25)) { showSplash = false }
        }
        .fullScreenCover(isPresented: $showFacebookProducer, onDismiss: {
            camera.setProducerVisible(false)
            BATOrientation.showCamera(preferred: cameraOrientation)
            Task { await camera.updateCameraOrientation() }
        }) {
            FacebookProducerView(camera: camera) { showFacebookProducer = false }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            Task { await camera.updateCameraOrientation() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
    }
}

private struct BATLaunchSplash: View {
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(red: 35/255, green: 10/255, blue: 61/255)
                Image("BATLaunchBanner")
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .accessibilityHidden(true)
                Text("BUILD \(build)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .tracking(1.5)
                    .foregroundStyle(Color(red: 1, green: 254/255, blue: 15/255))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(.bottom, max(geometry.safeAreaInsets.bottom, 10))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
        .accessibilityLabel("BAT tv, build \(build)")
    }
}

struct BATHybridView: UIViewRepresentable {
    let camera: CameraEngine
    let openFacebookProducer: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(camera: camera, openFacebookProducer: openFacebookProducer) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(context.coordinator, name: "native")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.isOpaque = false; web.backgroundColor = .clear; web.scrollView.backgroundColor = .clear
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.uiDelegate = context.coordinator; web.navigationDelegate = context.coordinator
        context.coordinator.attach(web)
        if let root = Bundle.main.url(forResource: "BATWeb", withExtension: nil) {
            web.loadFileURL(root.appendingPathComponent("index.html"), allowingReadAccessTo: root)
        }
        return web
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "native")
        coordinator.camera.bridge.onEvent = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
        let camera: CameraEngine
        let openFacebookProducer: () -> Void
        weak var web: WKWebView?
        private var subscriptions = Set<AnyCancellable>()
        private let youtube = BATYouTubeEventService()
        private var youtubeEventLink = ""
        private var youtubeStreams: [[String: Any]] = []
        private var role = ""
        private var reader: BoardReader?
        private var readerActive = false
        private var boardOffset = 0.0, boardStateAt = 0.0, boardSentAt = 0.0
        private var pauseObserver: NSObjectProtocol?
        init(camera: CameraEngine, openFacebookProducer: @escaping () -> Void) {
            self.camera = camera
            self.openFacebookProducer = openFacebookProducer
        }
        func attach(_ web: WKWebView) {
            self.web = web
            camera.bridge.onEvent = { [weak self] event in
                if event["type"] as? String == "state", let now = event["serverNow"] as? Double {
                    self?.boardOffset = now - Date().timeIntervalSince1970 * 1000
                    self?.boardStateAt = ProcessInfo.processInfo.systemUptime
                }
                self?.emit(event)
            }
            pauseObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                if self?.readerActive == true { UIApplication.shared.isIdleTimerDisabled = false }; self?.readerActive = false; self?.reader?.stop()
            }
            camera.bridge.$status.sink { [weak self] message in self?.emit(["type": "status", "message": message]) }.store(in: &subscriptions)
            camera.$message.sink { [weak self] message in if self?.role == "camera" { self?.emit(["type": "status", "message": message]) } }.store(in: &subscriptions)
            camera.$youtubeAutoConfirmed.sink { [weak self] confirmed in
                self?.emit(["type": "youtubeAuto", "confirmed": confirmed])
            }.store(in: &subscriptions)
            camera.$serverURL.combineLatest(camera.$streamKey).sink { [weak self] url, key in
                guard let self else { return }
                self.emit(["type": "destination", "platform": self.camera.platform, "url": url, "key": key])
            }.store(in: &subscriptions)
        }
        func emit(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object), let json = String(data: data, encoding: .utf8) else { return }
            web?.evaluateJavaScript("window.receive(\(json))", completionHandler: nil)
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let object = message.body as? [String: Any], let type = object["type"] as? String else { return }
            switch type {
            case "role":
                guard !camera.youtubeEventBusy else { return }
                guard !camera.publishing, !camera.connecting else { emit(["type": "status", "message": "Ferma prima l’invio video per cambiare ruolo"]); return }
                let selected = object["role"] as? String ?? ""
                guard ["", "camera", "regia", "scores"].contains(selected) else { return }
                Task { @MainActor in
                    if readerActive { UIApplication.shared.isIdleTimerDisabled = false }; readerActive = false; reader?.stop(); await camera.stopCamera(); camera.bridge.stop(); role = selected
                    web?.scrollView.isScrollEnabled = selected != "camera"
                    emit(["type": "role", "role": selected, "pin": camera.bridge.pin])
                    emit(["type": "quality", "height": camera.quality])
                    emit(["type": "destination", "platform": camera.platform, "url": camera.serverURL, "key": camera.streamKey])
                    emit(["type": "youtubeAuto", "confirmed": camera.youtubeAutoConfirmed])
                    if selected == "camera" { camera.bridge.start(); emitYouTubeAccount(); restoreYouTube() }
                    else if !selected.isEmpty { camera.bridge.startController() }
                }
            case "readerStart": startReader()
            case "readerStop": if readerActive { UIApplication.shared.isIdleTimerDisabled = false }; readerActive = false; reader?.stop()
            case "readerRegions":
                if role == "scores" { reader?.configure(object["regions"] as? [String: [Double]] ?? [:]) }
            case "scan": camera.bridge.scan()
            case "connect": camera.bridge.connect(object["address"] as? String ?? "")
            case "pair": camera.bridge.sendCommand(object)
            case "cameraStart": Task { await camera.startCamera() }
            case "cameraStop": Task { await camera.stopCamera() }
            case "cameraQuality":
                guard role == "camera", let height = object["height"] as? Int else { return }
                Task { await camera.setQuality(height); emit(["type": "quality", "height": camera.quality]) }
            case "cameraFocus":
                guard role == "camera", let x = object["x"] as? Double, let y = object["y"] as? Double else { return }
                camera.focus(x: x, y: y)
            case "cameraZoom":
                guard role == "camera", let ratio = object["ratio"] as? Double else { return }
                camera.zoom(by: ratio)
            case "facebookProducer":
                guard role == "camera", camera.platform == "facebook", !camera.destinationLocked else { return }
                openFacebookProducer()
            case "youtubeCreateEvent":
                guard role == "camera", camera.platform == "youtube", !camera.destinationLocked, !camera.youtubeEventBusy else { return }
                createYouTubeEvent(object)
            case "youtubeCopyLink":
                guard role == "camera", !youtubeEventLink.isEmpty else { return }
                UIPasteboard.general.string = youtubeEventLink
                emit(["type": "status", "message": "Link YouTube copiato"])
            case "youtubeConnect":
                guard role == "camera", camera.platform == "youtube", !camera.destinationLocked, !camera.youtubeEventBusy else { return }
                connectYouTube()
            case "youtubeDisconnect":
                guard role == "camera", camera.platform == "youtube", !camera.destinationLocked, !camera.youtubeEventBusy else { return }
                disconnectYouTube()
            case "youtubeSelectStream":
                guard role == "camera", camera.platform == "youtube", !camera.destinationLocked, !camera.youtubeEventBusy,
                      let id = object["id"] as? String, let stream = youtubeStreams.first(where: { $0["id"] as? String == id }),
                      let dest = try? youtube.destination(stream) else { return }
                camera.serverURL = dest.server
                camera.streamKey = dest.key
                camera.configureDestination()
                camera.confirmYouTubeAuto(false)
            case "platform":
                guard !camera.youtubeEventBusy else { emit(["type": "destination", "platform": camera.platform, "url": camera.serverURL, "key": camera.streamKey]); return }
                guard role == "camera" else { return }
                camera.selectPlatform(object["platform"] as? String ?? "")
                emitYouTubeAccount()
                restoreYouTube()
                emit(["type": "destination", "platform": camera.platform, "url": camera.serverURL, "key": camera.streamKey])
                emit(["type": "youtubeAuto", "confirmed": camera.youtubeAutoConfirmed])
                if camera.destinationLocked { emit(["type": "status", "message": "Ferma prima la diretta"]) }
            case "destination":
                guard role == "camera", !camera.youtubeEventBusy, !camera.destinationLocked, object["platform"] as? String == camera.platform else { return }
                camera.serverURL = object["url"] as? String ?? ""
                camera.streamKey = object["key"] as? String ?? ""
                camera.configureDestination()
                if camera.platform == "youtube" { camera.confirmYouTubeAuto(object["youtubeAuto"] as? Bool == true) }
                emit(["type": "youtubeAuto", "confirmed": camera.youtubeAutoConfirmed])
                emit(["type": "status", "message": camera.platform == "youtube" && !camera.youtubeAutoConfirmed ? "Destinazione salvata · conferma gli automatismi YouTube per avviare" : "Destinazione salvata nel Portachiavi di questo iPhone"])
            case "command":
                if role == "camera" { camera.bridge.localCommand(object) }
                else if camera.bridge.linked { camera.bridge.sendCommand(object) }
                else { emit(["type": "status", "message": "Collega e abbina prima la Camera"]) }
            default: break
            }
        }
        private func emitYouTubeAccount() {
            let list = youtubeStreams.compactMap { stream -> [String: String]? in
                guard let id = stream["id"] as? String, let snippet = stream["snippet"] as? [String: Any],
                      (stream["status"] as? [String: Any])?["streamStatus"] as? String != "active" else { return nil }
                return ["id": id, "title": snippet["title"] as? String ?? "Stream"]
            }
            emit(["type": "youtubeAccount", "title": youtube.channelTitle, "streams": list])
        }
        private func disconnectYouTube() {
            camera.youtubeEventBusy = true
            youtubeStreams = []
            youtubeEventLink = ""
            camera.streamKey = ""
            camera.configureDestination()
            camera.confirmYouTubeAuto(false)
            emit(["type": "youtubeEvent", "busy": true, "message": "Scollegamento account…"])
            Task { @MainActor in
                defer { camera.youtubeEventBusy = false }
                let revoked = await youtube.revoke()
                emitYouTubeAccount()
                emit(["type": "youtubeEvent", "busy": false, "message": revoked ? "Account scollegato" : "Scollegato da BAT TV; revoca Google non riuscita."])
            }
        }
        private func restoreYouTube() {
            guard role == "camera", camera.platform == "youtube", !camera.destinationLocked, !camera.youtubeEventBusy, youtube.hasSession, youtubeStreams.isEmpty else { return }
            connectYouTube(interactive: false)
        }
        private func connectYouTube(interactive: Bool = true) {
            camera.youtubeEventBusy = true
            emit(["type": "youtubeEvent", "busy": true, "message": "Collegamento e aggiornamento stream…"])
            Task { @MainActor in
                defer { camera.youtubeEventBusy = false }
                do {
                    youtubeStreams = try await youtube.connect(interactive: interactive)
                    emitYouTubeAccount()
                    emit(["type": "youtubeEvent", "busy": false, "message": "Canale collegato · seleziona uno stream o crea un evento"])
                } catch {
                    youtubeStreams = []
                    emitYouTubeAccount()
                    emit(["type": "youtubeEvent", "busy": false, "message": error.localizedDescription])
                }
            }
        }
        private func createYouTubeEvent(_ object: [String: Any]) {
            camera.confirmYouTubeAuto(false)
            camera.youtubeEventBusy = true
            youtubeEventLink = ""
            emit(["type": "youtubeEvent", "busy": true, "message": "Autorizzazione Google e creazione evento…"])
            Task { @MainActor in
                defer { camera.youtubeEventBusy = false }
                do {
                    let result = try await youtube.create(object)
                    emitYouTubeAccount()
                    youtubeEventLink = result.link
                    guard role == "camera", camera.platform == "youtube", !camera.destinationLocked else {
                        emit(["type": "youtubeEvent", "busy": false, "link": result.link, "message": "Evento creato; destinazione non applicata"]); return
                    }
                    camera.serverURL = result.server
                    camera.streamKey = result.key
                    camera.configureDestination()
                    camera.confirmYouTubeAuto(true)
                    emit(["type": "destination", "platform": "youtube", "url": result.server, "key": result.key])
                    emit(["type": "youtubeAuto", "confirmed": true])
                    emit(["type": "youtubeEvent", "busy": false, "link": result.link, "message": "Evento creato. Avvia la diretta quando sei pronto."])
                } catch {
                    emit(["type": "youtubeEvent", "busy": false, "message": error.localizedDescription])
                }
            }
        }
        private func startReader() {
            guard role == "scores" else { return }
            if reader == nil {
                let scanner = BoardReader()
                scanner.onEvent = { [weak self] event in self?.emit(event) }
                scanner.onReading = { [weak self] values, at in
                    guard let self, self.readerActive, self.role == "scores", self.camera.bridge.linked,
                          ProcessInfo.processInfo.systemUptime - self.boardStateAt < 4,
                          ProcessInfo.processInfo.systemUptime - self.boardSentAt > 0.7,
                          self.camera.bridge.clientIdle else { return }
                    let packet: [String: Any] = ["values": values, "at": at + self.boardOffset]
                    guard let data = try? JSONSerialization.data(withJSONObject: packet), let text = String(data: data, encoding: .utf8) else { return }
                    self.boardSentAt = ProcessInfo.processInfo.systemUptime
                    self.camera.bridge.sendCommand(["type": "command", "id": UUID().uuidString, "action": "boardReading", "text": text])
                }
                reader = scanner
            }
            readerActive = true
            UIApplication.shared.isIdleTimerDisabled = true
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            reader?.start(orientation: scene?.interfaceOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight)
        }
        deinit { if let pauseObserver { NotificationCenter.default.removeObserver(pauseObserver) }; reader?.stop() }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.request.url?.isFileURL == true ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            emit(["type": "youtubeAuto", "confirmed": camera.youtubeAutoConfirmed])
            emit(["type": "destination", "platform": camera.platform, "url": camera.serverURL, "key": camera.streamKey])
            emit(["type": "quality", "height": camera.quality])
        }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            let alert = UIAlertController(title: prompt, message: nil, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "Annulla", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(alert.textFields?.first?.text) })
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }), let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { completionHandler(nil); return }
            var presenter = root
            while let presented = presenter.presentedViewController { presenter = presented }
            presenter.present(alert, animated: true)
        }
    }
}

/// Live Producer remains in this app so the capture session can keep running while
/// the user confirms Facebook's separate Go Live action for a group broadcast.
struct FacebookProducerView: View {
    @ObservedObject var camera: CameraEngine
    let close: () -> Void
    @State private var notice = "Nel gruppo BAT TV seleziona Software di streaming (icona chiave), poi copia URL e chiave qui sopra."

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Chiudi") { close() }
                Spacer(minLength: 6)
                Text("Facebook Live Producer").font(.headline).lineLimit(1)
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            HStack(spacing: 8) {
                Button("Usa URL copiato") { saveClipboard(isKey: false) }
                Button("Usa chiave copiata") { saveClipboard(isKey: true) }
                Button(camera.publishing ? "Invio attivo" : "Avvia invio") {
                    Task {
                        if !camera.cameraReady { await camera.startCamera() }
                        await camera.beginLive()
                    }
                }.disabled(camera.publishing || camera.connecting)
            }
            .buttonStyle(.bordered)
            .font(.caption)
            .padding(.horizontal, 8)
            Text(notice)
                .font(.caption2).foregroundStyle(.white.opacity(0.8))
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.top, 4)
            if camera.message != "Camera spenta" {
                Text(camera.message)
                    .font(.caption).foregroundStyle(.yellow)
                    .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 5)
            }
            FacebookProducerBrowser()
        }
        .background(Color(red: 0.08, green: 0.04, blue: 0.12))
        .preferredColorScheme(.dark)
    }

    private func saveClipboard(isKey: Bool) {
        let value = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isKey {
            guard !value.isEmpty, !value.contains("rtmp://"), !value.contains("rtmps://") else {
                notice = "Copia prima la chiave da Facebook."; return
            }
            camera.streamKey = value
            notice = "Chiave salvata. Non condividerla."
        } else {
            guard let url = URL(string: value), url.scheme == "rtmps", url.host != nil else {
                notice = "Copia l’URL del server RTMPS da Facebook."; return
            }
            camera.serverURL = value
            notice = "Server salvato. Ora copia la chiave persistente."
        }
        camera.configureDestination()
    }
}

struct FacebookProducerBrowser: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let web = FacebookProducerSession.web
        web.removeFromSuperview()
        web.uiDelegate = context.coordinator
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate {
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}

@MainActor
private enum FacebookProducerSession {
    // Keep the actual Live Producer form alive when the control panel is closed.
    // A new WKWebView loaded at /live/producer starts a new draft on the profile.
    static let web: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        web.allowsBackForwardNavigationGestures = true
        web.load(URLRequest(url: URL(string: "https://www.facebook.com/live/producer")!))
        return web
    }()
}

@main
struct BATTVApp: App {
    @UIApplicationDelegateAdaptor(BATOrientation.self) private var orientation
    var body: some Scene { WindowGroup { ContentView() } }
}

@MainActor
private final class BATYouTubeEventService: NSObject, ASWebAuthenticationPresentationContextProviding {
    struct EventResult { let server: String; let key: String; let link: String }
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }
    private var session: ASWebAuthenticationSession?
    private var accessToken = ""
    private var expiresAt = Date.distantPast
    private var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "it.courtside.camera.youtube.oauth", kSecAttrAccount as String: "refresh"]
    }
    private var refreshToken: String {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    private func storeRefresh(_ value: String) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(keychainQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var query = keychainQuery
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw fail("Portachiavi non disponibile.") }
        } else if status != errSecSuccess { throw fail("Portachiavi non disponibile.") }
    }
    var hasSession: Bool { !refreshToken.isEmpty }
    var channelTitle: String { refreshToken.isEmpty ? "" : UserDefaults.standard.string(forKey: "youtube.channel.title") ?? "" }
    func disconnect() {
        SecItemDelete(keychainQuery as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "youtube.channel.title")
        UserDefaults.standard.removeObject(forKey: "youtube.channel.id")
        accessToken = ""; expiresAt = .distantPast
    }
    func revoke() async -> Bool {
        let token = refreshToken
        disconnect()
        guard !token.isEmpty else { return true }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(("token=" + (token.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).utf8)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch { return false }
    }
    private func tokenRequest(_ fields: [String: String]) async throws -> String {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"; request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(fields.map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") }.joined(separator: "&").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200, let token = json["access_token"] as? String, !token.isEmpty else {
            if json["error"] as? String == "invalid_grant" { disconnect(); throw fail("Autorizzazione scaduta: collega nuovamente YouTube.") }
            throw fail("Autorizzazione Google non riuscita.")
        }
        if let refresh = json["refresh_token"] as? String, !refresh.isEmpty { try storeRefresh(refresh) }
        guard !refreshToken.isEmpty else { throw fail("Google non ha concesso accesso persistente. Ricollega l’account.") }
        accessToken = token
        expiresAt = Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60)
        return token
    }
    private func fail(_ message: String) -> Failure { Failure(message: message) }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? ASPresentationAnchor()
    }
    private func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private func authorize(interactive: Bool = true) async throws -> String {
        guard let client = Bundle.main.object(forInfoDictionaryKey: "BATYouTubeClientID") as? String,
              client.hasSuffix(".apps.googleusercontent.com"), !client.isEmpty else {
            throw fail("Client OAuth iOS non configurato. Usa la configurazione manuale oppure configura Google Cloud.")
        }
        if !accessToken.isEmpty, expiresAt > Date() { return accessToken }
        if !refreshToken.isEmpty { return try await tokenRequest(["client_id": client, "grant_type": "refresh_token", "refresh_token": refreshToken]) }
        guard interactive else { throw fail("Collega nuovamente YouTube.") }
        let scheme = "com.googleusercontent.apps." + String(client.dropLast(".apps.googleusercontent.com".count))
        let redirect = scheme + ":/oauthredirect"
        let verifier = base64url(Data((0..<48).map { _ in UInt8.random(in: 0...255) }))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = UUID().uuidString
        var auth = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        auth.queryItems = ["client_id":client,"redirect_uri":redirect,"response_type":"code","scope":"https://www.googleapis.com/auth/youtube.force-ssl","state":state,"code_challenge":challenge,"code_challenge_method":"S256","prompt":"consent select_account","access_type":"offline"].map { URLQueryItem(name:$0.key,value:$0.value) }
        defer { session = nil }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let flow = ASWebAuthenticationSession(url: auth.url!, callbackURLScheme: scheme) { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: Failure(message: "Autorizzazione Google annullata o non riuscita.")) }
            }
            flow.presentationContextProvider = self
            session = flow
            if !flow.start() { continuation.resume(throwing: fail("Impossibile aprire l’autorizzazione Google.")) }
        }
        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard query.first(where: {$0.name == "state"})?.value == state,
              let code = query.first(where: {$0.name == "code"})?.value else { throw fail("Permesso Google non concesso o risposta OAuth non valida.") }
        return try await tokenRequest(["client_id":client,"redirect_uri":redirect,"code":code,"code_verifier":verifier,"grant_type":"authorization_code"])
    }
    private func api(_ path:String, _ params:[String:String], _ body:[String:Any]?, _ token:String, stage:String, method:String = "POST") async throws -> [String:Any] {
        var url = URLComponents(string:"https://www.googleapis.com/youtube/v3/" + path)!
        url.queryItems = params.map { URLQueryItem(name:$0.key,value:$0.value) }
        var request = URLRequest(url:url.url!); request.httpMethod = method; request.timeoutInterval = 30
        request.setValue("Bearer " + token,forHTTPHeaderField:"Authorization")
        if let body { request.setValue("application/json",forHTTPHeaderField:"Content-Type"); request.httpBody = try JSONSerialization.data(withJSONObject:body) }
        let (data,response) = try await URLSession.shared.data(for:request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] ?? [:]
        guard (200..<300).contains(status) else {
            let error = json["error"] as? [String:Any]
            let reason = (error?["errors"] as? [[String:Any]])?.first?["reason"] as? String ?? "errore API"
            throw fail(stage + ": HTTP " + String(status) + " (" + reason + ").")
        }
        return json
    }
    private func verifyChannel(_ token: String) async throws {
        let result = try await api("channels", ["part":"id,snippet","mine":"true"], nil, token, stage:"Canale YouTube", method:"GET")
        guard let items = result["items"] as? [[String: Any]], items.count == 1,
              let id = items[0]["id"] as? String, let snippet = items[0]["snippet"] as? [String: Any], let title = snippet["title"] as? String else {
            throw fail("Seleziona un account associato a un solo canale YouTube.")
        }
        if let expected = UserDefaults.standard.string(forKey: "youtube.channel.id"), expected != id { throw fail("Canale diverso: scollega e ricollega l’account.") }
        UserDefaults.standard.set(id, forKey: "youtube.channel.id")
        UserDefaults.standard.set(title, forKey: "youtube.channel.title")
    }
    private func streams(_ token: String) async throws -> [[String: Any]] {
        var list: [[String: Any]] = []
        var page = ""
        var pages = 0
        repeat {
            var params = ["part":"id,snippet,cdn,contentDetails,status","mine":"true","maxResults":"50"]
            if !page.isEmpty { params["pageToken"] = page }
            let result = try await api("liveStreams", params, nil, token, stage:"Elenco stream", method:"GET")
            list += (result["items"] as? [[String: Any]] ?? []).filter { (try? destination($0)) != nil }
            page = result["nextPageToken"] as? String ?? ""; pages += 1
        } while !page.isEmpty && pages < 10
        return list
    }
    func connect(interactive: Bool) async throws -> [[String: Any]] {
        let token = try await authorize(interactive: interactive)
        try await verifyChannel(token)
        return try await streams(token)
    }
    func destination(_ stream: [String: Any]) throws -> EventResult {
        guard let cdn = stream["cdn"] as? [String: Any], let ingestion = cdn["ingestionInfo"] as? [String: Any],
              let server = ingestion["rtmpsIngestionAddress"] as? String, let key = ingestion["streamName"] as? String, !key.isEmpty,
              let address = URL(string: server), address.scheme == "rtmps", address.host?.hasSuffix(".youtube.com") == true,
              (stream["status"] as? [String: Any])?["streamStatus"] as? String != "active" else { throw fail("Stream non disponibile o già in uso.") }
        return EventResult(server: server, key: key, link: "")
    }
    func create(_ object:[String:Any]) async throws -> EventResult {
        let title = (object["title"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        let description = object["description"] as? String ?? ""
        let privacy = object["privacy"] as? String ?? ""
        guard !title.isEmpty,title.count<=100,description.count<=5000,["public","private","unlisted"].contains(privacy),let kids=object["kids"] as? Bool else { throw fail("Dati evento non validi.") }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let input = object["scheduled"] as? String ?? ""
        let date = input.isEmpty ? Date().addingTimeInterval(60) : iso.date(from:input)
        guard let date,date > Date() else { throw fail("Scegli una data futura.") }
        let token = try await authorize()
        try await verifyChannel(token)
        var eventID = ""
        do {
            let stream: [String: Any]
            if let selected = object["streamId"] as? String, !selected.isEmpty {
                let available = try await streams(token)
                guard let item = available.first(where: { $0["id"] as? String == selected }) else { throw fail("Stream non disponibile.") }
                stream = item
            } else { stream = try await api("liveStreams",["part":"snippet,cdn,contentDetails"],["snippet":["title":title],"cdn":["ingestionType":"rtmp","resolution":"variable","frameRate":"variable"],"contentDetails":["isReusable":false]],token,stage:"Creazione flusso") }
            guard let streamID = stream["id"] as? String else { throw fail("Stream non disponibile.") }
            let dest = try destination(stream)
            let server = dest.server, key = dest.key
            let broadcast = try await api("liveBroadcasts",["part":"snippet,status,contentDetails"],["snippet":["title":title,"description":description,"scheduledStartTime":iso.string(from:max(date,Date().addingTimeInterval(30)))],"status":["privacyStatus":privacy,"selfDeclaredMadeForKids":kids],"contentDetails":["enableAutoStart":true,"enableAutoStop":true]],token,stage:"Creazione evento")
            guard let id=broadcast["id"] as? String,!id.isEmpty else { throw fail("Identificativo evento mancante.") }
            eventID=id
            _ = try await api("liveBroadcasts/bind",["part":"id,contentDetails","id":id,"streamId":streamID],nil,token,stage:"Associazione evento")
            return EventResult(server:server,key:key,link:"https://www.youtube.com/watch?v="+id)
        } catch {
            throw fail(((error as? Failure)?.message ?? "Connessione API interrotta.") + (eventID.isEmpty ? "" : " Evento: "+eventID) + " Controlla YouTube Studio prima di riprovare.")
        }
    }
}
