import AppKit
import WebKit

/// Fenêtre Facet : attente serveur, galerie WKWebView, erreur + réessayer.
final class FacetWebViewController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    private let scriptURL: URL
    private var baseURL: URL?
    private var webView: WKWebView!
    private var loadingStack: NSStackView!
    private var errorStack: NSStackView!
    private var contentBox: NSBox!
    private var onRetry: (() -> Void)?
    private var retryTarget: BlockTarget?

    init(scriptURL: URL) {
        self.scriptURL = scriptURL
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
    }

  required init?(coder: NSCoder) { nil }

    func setRetryHandler(_ handler: @escaping () -> Void) {
        onRetry = handler
    }

    func showWaiting(_ message: String) {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        loadingStack.isHidden = false
        errorStack.isHidden = true
        webView.isHidden = true
        if let label = loadingStack.arrangedSubviews.compactMap({ $0 as? NSTextField }).first {
            label.stringValue = message
        }
    }

    func showError(_ message: String) {
        showWindow(nil)
        loadingStack.isHidden = true
        errorStack.isHidden = false
        webView.isHidden = true
        if let label = errorStack.arrangedSubviews.compactMap({ $0 as? NSTextField }).first {
            label.stringValue = message
        }
    }

    func loadGallery(url: URL) {
        baseURL = url
        loadingStack.isHidden = true
        errorStack.isHidden = true
        webView.isHidden = false
        webView.load(URLRequest(url: url))
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showAndFocus() {
        if let base = baseURL, webView.url == nil || webView.isHidden {
            loadGallery(url: base)
        } else {
            showWindow(nil)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        window?.orderOut(nil)
        return false
    }

    private func setupContent() {
        guard let content = window?.contentView else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        webView = WKWebView(frame: content.bounds, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]
        webView.isHidden = true

        loadingStack = FacetWebViewController.labeledStack(
            title: "Démarrage de Facet…",
            subtitle: "Connexion au serveur local"
        )
        errorStack = makeErrorStack()

        contentBox = NSBox(frame: content.bounds)
        contentBox.boxType = .custom
        contentBox.borderWidth = 0
        contentBox.fillColor = NSColor.windowBackgroundColor
        contentBox.autoresizingMask = [.width, .height]

        loadingStack.frame = content.bounds
        loadingStack.autoresizingMask = [.width, .height]
        errorStack.frame = content.bounds
        errorStack.autoresizingMask = [.width, .height]

        content.addSubview(webView)
        content.addSubview(contentBox)
        contentBox.addSubview(loadingStack)
        contentBox.addSubview(errorStack)
    }

    private static func labeledStack(title: String, subtitle: String) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        let spin = NSProgressIndicator()
        spin.style = .spinning
        spin.startAnimation(nil)
        spin.setContentHuggingPriority(.required, for: .vertical)
        let t = NSTextField(labelWithString: title)
        t.font = .boldSystemFont(ofSize: 16)
        let s = NSTextField(labelWithString: subtitle)
        s.textColor = .secondaryLabelColor
        stack.addArrangedSubview(spin)
        stack.addArrangedSubview(t)
        stack.addArrangedSubview(s)
        return stack
    }

    private func makeErrorStack() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.isHidden = true
        let t = NSTextField(labelWithString: "Le serveur Facet ne répond pas.")
        t.font = .boldSystemFont(ofSize: 16)
        let s = NSTextField(wrappingLabelWithString: "Vérifiez les journaux dans le dossier bibliothèque, puis réessayez.")
        s.textColor = .secondaryLabelColor
        s.preferredMaxLayoutWidth = 420
        let holder = BlockTarget { [weak self] in self?.onRetry?() }
        retryTarget = holder
        let btn = NSButton(title: "Réessayer", target: holder, action: #selector(BlockTarget.invoke))
        btn.bezelStyle = .rounded
        stack.addArrangedSubview(t)
        stack.addArrangedSubview(s)
        stack.addArrangedSubview(btn)
        return stack
    }

    private func isFacetOrigin(_ url: URL) -> Bool {
        guard let base = baseURL, let host = url.host, let baseHost = base.host else { return false }
        if host != baseHost { return false }
        return url.port == base.port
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
            webView.load(navigationAction.request)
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
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.begin { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }
}

private final class BlockTarget: NSObject {
    private let block: () -> Void
    init(block: @escaping () -> Void) { self.block = block }
    @objc func invoke() { block() }
}