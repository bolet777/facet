import AppKit
import WebKit

/// Fenêtre Facet : attente serveur, galerie WKWebView, erreur + réessayer.
final class FacetWebViewController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    private var baseURL: URL?
    /// Present only for the real viewer. Never logged. Batch repro leaves it nil.
    private var galleryAccessKey: String?
    private var webView: WKWebView!
    private var overlayView: NSView!
    private var loadingStack: NSStackView!
    private var errorStack: NSStackView!
    private var loadingTitle: NSTextField!
    private var loadingSubtitle: NSTextField!
    private var errorMessage: NSTextField!
    private var onRetry: (() -> Void)?
    private var retryTarget: BlockTarget?
    private let downloadHandler = FacetDownloadHandler()
    private var blobSaveMessageHandler: FacetBlobSaveMessageHandler?
    private var batchDownloadMessageHandler: FacetBatchDownloadMessageHandler?
    private var batchProgressStack: NSStackView?
    private var batchProgressBar: NSProgressIndicator?
    private var batchStatusLabel: NSTextField?
    private var batchCancelTarget: BlockTarget?
    private var batchProgressStyle: FacetBatchProgressStyle = FacetBatchProgressStyle.fromEnvironment()
    private var savedWindowTitle: String?
    private enum Phase { case loading, error, gallery }
    private var phase: Phase = .loading
    /// True après le premier chargement réussi de l’UI (SPA) : les erreurs blob/iframe ne doivent pas remplacer la galerie.
    private var mainDocumentLoaded = false

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Facet"
        window.minSize = NSSize(width: 800, height: 500)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        setupContent()
        setPhase(.loading, title: "Démarrage de Facet…", subtitle: "Connexion au serveur local")
    }

    required init?(coder: NSCoder) { nil }

    func setRetryHandler(_ handler: @escaping () -> Void) {
        onRetry = handler
    }

    func showWaiting(_ message: String, subtitle: String = "Connexion au serveur local") {
        onMain {
            self.setPhase(.loading, title: message, subtitle: subtitle)
            self.presentWindow()
        }
    }

    func showError(_ message: String) {
        onMain {
            self.errorMessage.stringValue = message
            self.setPhase(.error)
            self.presentWindow()
        }
    }

    func loadGallery(url: URL, accessKey: String? = nil) {
        onMain {
            if let accessKey, !accessKey.isEmpty {
                self.galleryAccessKey = accessKey
            }
            self.baseURL = url
            self.mainDocumentLoaded = false
            self.setPhase(.gallery)
            self.webView.load(URLRequest(url: self.galleryEntryURL(fallback: url)))
            self.presentWindow()
        }
    }

    /// `/api/access` sets the httponly cookie and redirects to the gallery.
    /// The clean gallery URL stays in `baseURL`; the key is not written to a log.
    private func galleryEntryURL(fallback: URL) -> URL {
        guard let key = galleryAccessKey, !key.isEmpty,
              var parts = URLComponents(url: fallback, resolvingAgainstBaseURL: false) else {
            return fallback
        }
        parts.path = "/api/access"
        parts.query = nil
        parts.queryItems = [URLQueryItem(name: "access_key", value: key)]
        return parts.url ?? fallback
    }

    private func publicErrorText(_ error: Error) -> String {
        var text = error.localizedDescription
        guard let marker = text.range(of: "access_key=") else { return text }
        let tail = text[marker.upperBound...]
        let end = tail.firstIndex(where: { $0 == "&" || $0 == " " || $0 == "\"" }) ?? tail.endIndex
        text.replaceSubrange(marker.lowerBound..<end, with: "access_key=(redacted)")
        return text
    }

    func showAndFocus() {
        onMain {
            switch self.phase {
            case .gallery:
                if let base = self.baseURL, self.webView.url == nil {
                    self.webView.load(URLRequest(url: self.galleryEntryURL(fallback: base)))
                }
            case .loading:
                break
            case .error:
                break
            }
            self.presentWindow()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        window?.orderOut(nil)
        return false
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func presentWindow() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setPhase(_ newPhase: Phase, title: String? = nil, subtitle: String? = nil) {
        phase = newPhase
        switch newPhase {
        case .loading:
            if let title { loadingTitle.stringValue = title }
            if let subtitle { loadingSubtitle.stringValue = subtitle }
            overlayView.isHidden = false
            loadingStack.isHidden = false
            errorStack.isHidden = true
            webView.isHidden = true
        case .error:
            overlayView.isHidden = false
            loadingStack.isHidden = true
            errorStack.isHidden = false
            webView.isHidden = true
        case .gallery:
            overlayView.isHidden = true
            loadingStack.isHidden = true
            errorStack.isHidden = true
            webView.isHidden = false
        }
    }

    private func setupContent() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        // Detected côté Angular (`facetUsesMacWebView`) pour éviter blob: + `<a download>`.
        config.applicationNameForUserAgent = "FacetMacWebView/1"
        let bridgeFlag = WKUserScript(
            source: """
            window.__FACET_MAC_WEBVIEW__=true;
            window.__facetMacBatchFrame=function(u){var f=document.createElement('iframe');\
            f.style.cssText='display:none;width:0;height:0;border:0';f.setAttribute('aria-hidden','true');\
            f.src=u;document.body.appendChild(f);setTimeout(function(){f.remove();},120000);};
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(bridgeFlag)
        let blobHandler = FacetBlobSaveMessageHandler(saver: downloadHandler)
        blobSaveMessageHandler = blobHandler
        config.userContentController.add(blobHandler, name: "facetSaveBlob")
        let batchHandler = FacetBatchDownloadMessageHandler()
        batchDownloadMessageHandler = batchHandler
        config.userContentController.add(batchHandler, name: "facetBatchDownload")
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isHidden = true
        batchHandler.attach(
            webView: webView,
            window: window,
            downloadHandler: downloadHandler,
            progressHost: self
        )

        overlayView = NSView()
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        loadingStack = Self.makeLoadingStack(title: &loadingTitle, subtitle: &loadingSubtitle)
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        errorStack = makeErrorStack()
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        errorStack.isHidden = true

        content.addSubview(webView)
        content.addSubview(overlayView)
        overlayView.addSubview(loadingStack)
        overlayView.addSubview(errorStack)

        let guide = content.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            webView.topAnchor.constraint(equalTo: guide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            overlayView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: guide.topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            loadingStack.centerXAnchor.constraint(equalTo: overlayView.centerXAnchor),
            loadingStack.centerYAnchor.constraint(equalTo: overlayView.centerYAnchor),
            errorStack.centerXAnchor.constraint(equalTo: overlayView.centerXAnchor),
            errorStack.centerYAnchor.constraint(equalTo: overlayView.centerYAnchor),
            errorStack.widthAnchor.constraint(lessThanOrEqualTo: overlayView.widthAnchor, constant: -48),
        ])
    }

    private static func makeLoadingStack(title: inout NSTextField!, subtitle: inout NSTextField!) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        let spin = NSProgressIndicator()
        spin.style = .spinning
        spin.startAnimation(nil)
        spin.setContentHuggingPriority(.required, for: .vertical)
        title = NSTextField(labelWithString: "Démarrage de Facet…")
        title.font = .boldSystemFont(ofSize: 16)
        subtitle = NSTextField(labelWithString: "Connexion au serveur local")
        subtitle.textColor = .secondaryLabelColor
        stack.addArrangedSubview(spin)
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(subtitle)
        return stack
    }

    private func makeErrorStack() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        let t = NSTextField(labelWithString: "Facet n’a pas pu démarrer")
        t.font = .boldSystemFont(ofSize: 16)
        errorMessage = NSTextField(wrappingLabelWithString: "")
        errorMessage.preferredMaxLayoutWidth = 440
        errorMessage.alignment = .center
        let holder = BlockTarget { [weak self] in self?.onRetry?() }
        retryTarget = holder
        let btn = NSButton(title: "Réessayer", target: holder, action: #selector(BlockTarget.invoke))
        btn.bezelStyle = .rounded
        stack.addArrangedSubview(t)
        stack.addArrangedSubview(errorMessage)
        stack.addArrangedSubview(btn)
        return stack
    }

    private func isFacetOrigin(_ url: URL) -> Bool {
        guard let base = baseURL, let host = url.host, let baseHost = base.host else { return false }
        if host != baseHost { return false }
        return url.port == base.port
    }

    /// Erreurs normales pendant un téléchargement JS (blob:) ou une navigation annulée — pas une panne serveur.
    private func isBenignNavigationError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return true }
        // WebKitErrorDomain code 102 = frame load interrupted (ex. blob: / téléchargement annulé).
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return true }
        return false
    }

    private func shouldSurfaceNavigationFailure(_ error: Error) -> Bool {
        if isBenignNavigationError(error) { return false }
        // Galerie SPA déjà affichée : ne pas traiter iframe/blob/download comme échec de démarrage.
        if mainDocumentLoaded { return false }
        return true
    }

    private func responseShouldDownload(_ response: URLResponse) -> Bool {
        if let http = response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().contains("attachment") {
            return true
        }
        guard let url = response.url else { return false }
        if !isFacetOrigin(url) { return false }
        let path = url.path
        return path.hasPrefix("/api/download")
            || path.contains("/media/download")
            || path.hasPrefix("/api/photo/social_crop")
    }

    private func bindDownloadDelegate(_ item: WKDownload) {
        item.delegate = downloadHandler
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onMain {
            if let url = webView.url, self.isFacetOrigin(url) || url.scheme == "about" {
                self.mainDocumentLoaded = true
            }
            self.setPhase(.gallery)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onMain {
            guard self.shouldSurfaceNavigationFailure(error) else { return }
            self.showError("Chargement impossible : \(self.publicErrorText(error))")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onMain {
            guard self.shouldSurfaceNavigationFailure(error) else { return }
            self.showError("Chargement interrompu : \(self.publicErrorText(error))")
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme ?? ""
        if scheme == "blob" {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame == nil {
            if isFacetOrigin(url) {
                webView.load(navigationAction.request)
            } else if ["http", "https"].contains(scheme) {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
            return
        }
        if isFacetOrigin(url) || scheme == "about" {
            decisionHandler(.allow)
            return
        }
        if ["http", "https"].contains(scheme) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    @available(macOS 11.3, *)
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if responseShouldDownload(navigationResponse.response) {
            decisionHandler(WKNavigationResponsePolicy.download)
            return
        }
        decisionHandler(WKNavigationResponsePolicy.allow)
    }

    @available(macOS 11.3, *)
    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        bindDownloadDelegate(download)
    }

    @available(macOS 11.3, *)
    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        bindDownloadDelegate(download)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if isFacetOrigin(url) {
            onMain { webView.load(navigationAction.request) }
        } else if ["http", "https"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        onMain {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.canChooseFiles = true
            panel.begin { response in
                completionHandler(response == .OK ? panel.urls : nil)
            }
        }
    }

    // MARK: - Lot (overlay sibling, WKWebView inchangé sous le voile)

    private func ensureBatchProgressStack() -> NSStackView {
        if let batchProgressStack { return batchProgressStack }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "Téléchargement en cours…")
        title.font = .boldSystemFont(ofSize: 16)
        let status = NSTextField(labelWithString: "0 sur 0")
        status.textColor = .secondaryLabelColor
        batchStatusLabel = status
        let bar = NSProgressIndicator()
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.doubleValue = 0
        batchProgressBar = bar
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(status)
        stack.addArrangedSubview(bar)
        overlayView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlayView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlayView.centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 300),
        ])
        batchProgressStack = stack
        return stack
    }
}

extension FacetWebViewController: FacetBatchProgressHosting {
    func showBatchProgress(total: Int, onCancel: @escaping () -> Void) {
        FacetBatchDiag.mark(.progressShow, "style=\(batchProgressStyle.rawValue) total=\(total)")
        switch batchProgressStyle {
        case .none:
            break
        case .windowTitle:
            savedWindowTitle = window?.title
            window?.title = "Téléchargement — 0 sur \(total)"
        case .overlay:
            loadingStack.isHidden = true
            errorStack.isHidden = true
            overlayView.isHidden = false
            overlayView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
            webView.isHidden = false
            let stack = ensureBatchProgressStack()
            stack.isHidden = false
            batchProgressBar?.maxValue = Double(total)
            batchProgressBar?.doubleValue = 0
            batchStatusLabel?.stringValue = "0 sur \(total)"
            let cancel = NSButton(title: "Annuler", target: nil, action: nil)
            cancel.bezelStyle = .rounded
            let holder = BlockTarget { onCancel() }
            batchCancelTarget = holder
            cancel.target = holder
            cancel.action = #selector(BlockTarget.invoke)
            while stack.arrangedSubviews.count > 3 {
                stack.arrangedSubviews.last.map { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
            }
            stack.addArrangedSubview(cancel)
        }
    }

    func updateBatchProgress(done: Int, total: Int, filename: String) {
        switch batchProgressStyle {
        case .none:
            break
        case .windowTitle:
            window?.title = "Téléchargement — \(done) sur \(total) — \(filename)"
        case .overlay:
            batchProgressBar?.doubleValue = Double(done)
            batchStatusLabel?.stringValue = "\(done) sur \(total) — \(filename)"
        }
    }

    func hideBatchProgress() {
        FacetBatchDiag.mark(.progressHide)
        switch batchProgressStyle {
        case .none:
            break
        case .windowTitle:
            if let savedWindowTitle { window?.title = savedWindowTitle }
            savedWindowTitle = nil
        case .overlay:
            batchProgressStack?.isHidden = true
            batchCancelTarget = nil
            if phase == .gallery {
                overlayView.isHidden = true
                overlayView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
        }
    }
}

@available(macOS 11.3, *)
final class FacetDownloadHandler: NSObject, WKDownloadDelegate {
    private let batchLock = NSLock()
    fileprivate var batchDirectory: URL?
    fileprivate var batchItemCompletion: ((Result<URL, Error>) -> Void)?
    fileprivate var pendingBatchDestination: URL?
    fileprivate var batchInFlight = false

    func startBatchMode(directory: URL) {
        batchLock.withLock { batchDirectory = directory }
    }

    func endBatchMode() {
        batchLock.withLock {
            batchDirectory = nil
            finishBatchWaitLocked(.failure(BatchItemWaitError.cancelled))
            pendingBatchDestination = nil
            batchInFlight = false
        }
    }

    func waitForBatchItem(_ completion: @escaping (Result<URL, Error>) -> Void) {
        batchLock.withLock {
            if batchItemCompletion != nil {
                finishBatchWaitLocked(.failure(BatchItemWaitError.cancelled))
            }
            batchItemCompletion = completion
        }
    }

    private func finishBatchWaitLocked(_ result: Result<URL, Error>) {
        let callback = batchItemCompletion
        batchItemCompletion = nil
        guard let callback else { return }
        if Thread.isMainThread {
            callback(result)
        } else {
            DispatchQueue.main.async { callback(result) }
        }
    }

    func download(
        _ wkDownload: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        DispatchQueue.main.async {
            if let directory = self.batchDirectory {
                if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                    completionHandler(nil)
                    FacetBatchDiag.mark(.downloadFail, "http \(http.statusCode)")
                    self.failBatchItem(BatchItemWaitError.http(http.statusCode))
                    return
                }
                let dest = FacetBatchFileNaming.uniqueURL(directory: directory, filename: suggestedFilename)
                FacetBatchDiag.mark(.downloadDest, dest.lastPathComponent)
                self.batchLock.withLock {
                    self.pendingBatchDestination = dest
                    self.batchInFlight = true
                }
                completionHandler(dest)
                return
            }
            if let dir = ProcessInfo.processInfo.environment["FACET_BATCH_REPRO_DIR"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !dir.isEmpty,
               ProcessInfo.processInfo.environment["FACET_BATCH_REPRO"] == "1" {
                let folder = URL(fileURLWithPath: dir, isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let dest = folder.appendingPathComponent(suggestedFilename)
                fputs("[FacetBatch] REPRO_SAVED \(dest.path)\n", stderr)
                fflush(stderr)
                completionHandler(dest)
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedFilename
            panel.canCreateDirectories = true
            panel.title = "Enregistrer le téléchargement"
            panel.prompt = "Enregistrer"
            if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                panel.directoryURL = downloads
            }
            panel.begin { result in
                completionHandler(result == .OK ? panel.url : nil)
            }
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        DispatchQueue.main.async {
            self.batchLock.withLock {
                guard self.batchDirectory != nil, self.batchInFlight else { return }
                self.batchInFlight = false
                guard let dest = self.pendingBatchDestination else {
                    self.finishBatchWaitLocked(.failure(BatchItemWaitError.empty))
                    return
                }
                self.pendingBatchDestination = nil
                FacetBatchDiag.mark(.downloadFinish, dest.lastPathComponent)
                self.finishBatchWaitLocked(.success(dest))
            }
        }
    }

    func download(_ wkDownload: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        DispatchQueue.main.async {
            let ns = error as NSError
            self.batchLock.withLock {
                if self.batchDirectory != nil, self.batchInFlight {
                    FacetBatchDiag.mark(.downloadFail, error.localizedDescription)
                    self.batchInFlight = false
                    self.pendingBatchDestination = nil
                    if ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError {
                        self.finishBatchWaitLocked(.failure(BatchItemWaitError.cancelled))
                    } else if error.localizedDescription.lowercased().contains("cancel") {
                        self.finishBatchWaitLocked(.failure(BatchItemWaitError.cancelled))
                    } else {
                        self.finishBatchWaitLocked(.failure(error))
                    }
                    return
                }
            }
            if ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError { return }
            if error.localizedDescription.lowercased().contains("cancel") { return }
            Self.showSaveFailure(error.localizedDescription)
        }
    }

    private func failBatchItem(_ error: Error) {
        batchLock.withLock { finishBatchWaitLocked(.failure(error)) }
    }

    /// Enregistrement demandé par le pont JS (`facetSaveBlob`) pour CSV / manifestes construits côté client.
    func savePickedUserData(_ data: Data, suggestedFilename: String) {
        DispatchQueue.main.async {
            if let dir = ProcessInfo.processInfo.environment["FACET_BATCH_REPRO_DIR"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !dir.isEmpty,
               ProcessInfo.processInfo.environment["FACET_BATCH_REPRO"] == "1" {
                let folder = URL(fileURLWithPath: dir, isDirectory: true)
                let dest = folder.appendingPathComponent(suggestedFilename)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: dest)
                    fputs("[FacetBatch] REPRO_SAVED \(dest.path)\n", stderr)
                    fflush(stderr)
                } catch {
                    fputs("[FacetBatch] REPRO_FAIL \(suggestedFilename)\n", stderr)
                    fflush(stderr)
                }
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedFilename
            panel.canCreateDirectories = true
            panel.title = "Enregistrer l’export"
            panel.prompt = "Enregistrer"
            if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                panel.directoryURL = downloads
            }
            panel.begin { result in
                guard result == .OK, let url = panel.url else { return }
                do {
                    try data.write(to: url)
                } catch {
                    Self.showSaveFailure(error.localizedDescription)
                }
            }
        }
    }

    private static func showSaveFailure(_ detail: String) {
        let alert = NSAlert()
        alert.messageText = "Téléchargement impossible"
        alert.informativeText = detail
        alert.runModal()
    }
}

private final class FacetBlobSaveMessageHandler: NSObject, WKScriptMessageHandler {
    private let saver: FacetDownloadHandler

    init(saver: FacetDownloadHandler) {
        self.saver = saver
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "facetSaveBlob",
              let body = message.body as? [String: Any],
              let base64 = body["base64"] as? String,
              let filename = body["filename"] as? String,
              let data = Data(base64Encoded: base64) else {
            FacetDownloadHandler.showSaveFailureFromBridge("Données d’export invalides.")
            return
        }
        saver.savePickedUserData(data, suggestedFilename: filename)
    }
}

private extension FacetDownloadHandler {
    static func showSaveFailureFromBridge(_ detail: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Export impossible"
            alert.informativeText = detail
            alert.runModal()
        }
    }
}

private final class BlockTarget: NSObject {
    private let block: () -> Void
    init(block: @escaping () -> Void) { self.block = block }
    @objc func invoke() { block() }
}