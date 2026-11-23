import AppKit
import WebKit

/// Fenêtre Facet : attente serveur, galerie WKWebView, erreur + réessayer.
final class FacetWebViewController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    private var baseURL: URL?
    private var webView: WKWebView!
    private var overlayView: NSView!
    private var loadingStack: NSStackView!
    private var errorStack: NSStackView!
    private var loadingTitle: NSTextField!
    private var loadingSubtitle: NSTextField!
    private var errorMessage: NSTextField!
    private var onRetry: (() -> Void)?
    private var retryTarget: BlockTarget?
    private enum Phase { case loading, error, gallery }
    private var phase: Phase = .loading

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

    func loadGallery(url: URL) {
        onMain {
            self.baseURL = url
            self.setPhase(.gallery)
            self.webView.load(URLRequest(url: url))
            self.presentWindow()
        }
    }

    func showAndFocus() {
        onMain {
            switch self.phase {
            case .gallery:
                if let base = self.baseURL, self.webView.url == nil {
                    self.webView.load(URLRequest(url: base))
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
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isHidden = true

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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onMain { self.setPhase(.gallery) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onMain {
            self.showError("Chargement impossible : \(error.localizedDescription)")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onMain {
            self.showError("Chargement interrompu : \(error.localizedDescription)")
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
        if navigationAction.targetFrame == nil {
            if isFacetOrigin(url) {
                webView.load(navigationAction.request)
            } else if ["http", "https"].contains(url.scheme ?? "") {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
            return
        }
        if isFacetOrigin(url) || url.scheme == "about" {
            decisionHandler(.allow)
            return
        }
        if ["http", "https"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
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
        completionHandler: @escaping ([URL]?) -> Void)
    {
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
}

private final class BlockTarget: NSObject {
    private let block: () -> Void
    init(block: @escaping () -> Void) { self.block = block }
    @objc func invoke() { block() }
}