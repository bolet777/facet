import AppKit
import WebKit
import os.log

private let facetBatchLog = OSLog(subsystem: "ca.bolet777.facet.viewer", category: "BatchDownload")

/// Téléchargements groupés : un dossier, fichiers via URLSession (cookies WKWebView).
final class FacetBatchDownloadCoordinator {
    private weak var webView: WKWebView?
    private weak var window: NSWindow?
    private var cancelled = false
    private var progressPanel: NSPanel?
    private var cancelButton: NSButton?
    private var progressBar: NSProgressIndicator?
    private var statusLabel: NSTextField?

    init(webView: WKWebView, window: NSWindow?) {
        self.webView = webView
        self.window = window
    }

    func start(items: [(url: URL, filename: String)]) {
        os_log("start items=%{public}d", log: facetBatchLog, type: .info, items.count)
        guard let webView, webView.url?.host != nil else {
            os_log("abort: gallery url missing", log: facetBatchLog, type: .error)
            Self.showAlert(title: "Téléchargement impossible", message: "Galerie non prête.")
            return
        }
        guard let base = webView.url else { return }
        let allowed = items.filter { url, _ in Self.sameOrigin(url, base: base) }
        guard allowed.count == items.count, !allowed.isEmpty else {
            Self.showAlert(title: "Téléchargement impossible", message: "URL non autorisée.")
            return
        }
        promptDirectory(count: allowed.count) { [weak self] directory in
            guard let self, let directory else { return }
            self.run(items: allowed, directory: directory)
        }
    }

    private func promptDirectory(count: Int, completion: @escaping (URL?) -> Void) {
        os_log("promptDirectory count=%{public}d", log: facetBatchLog, type: .info, count)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choisir"
        panel.title = "Dossier de téléchargement"
        panel.message = "Les \(count) photos seront enregistrées dans ce dossier."
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        let presenter = window ?? webView?.window ?? NSApp.mainWindow
        DispatchQueue.main.async {
            if let presenter {
                panel.beginSheetModal(for: presenter) { response in
                    os_log("folder panel sheet %{public}@", log: facetBatchLog, type: .info, response == .OK ? "ok" : "cancel")
                    completion(response == .OK ? panel.url : nil)
                }
            } else {
                panel.begin { response in
                    os_log("folder panel begin %{public}@", log: facetBatchLog, type: .info, response == .OK ? "ok" : "cancel")
                    completion(response == .OK ? panel.url : nil)
                }
            }
        }
    }

    private func run(items: [(url: URL, filename: String)], directory: URL) {
        cancelled = false
        showProgressPanel(total: items.count)
        let store = webView?.configuration.websiteDataStore.httpCookieStore
        store?.getAllCookies { [weak self] cookies in
            self?.downloadAll(items: items, directory: directory, cookies: cookies)
        }
    }

    private func downloadAll(items: [(url: URL, filename: String)], directory: URL, cookies: [HTTPCookie]) {
        Task { [weak self] in
            guard let self else { return }
            var saved = 0
            var failed = 0
            var halt = false
            for (index, item) in items.enumerated() {
                if self.cancelled || halt {
                    break
                }
                await MainActor.run {
                    self.updateProgress(done: index, total: items.count, name: item.filename)
                }
                do {
                    try await self.downloadOne(url: item.url, suggestedName: item.filename, directory: directory, cookies: cookies)
                    saved += 1
                } catch {
                    if let err = error as? BatchDownloadError, case .auth = err {
                        halt = true
                    }
                    failed += 1
                }
                await MainActor.run {
                    self.updateProgress(done: index + 1, total: items.count, name: item.filename)
                }
            }
            let wasCancelled = self.cancelled
            let finalSaved = saved
            let finalFailed = failed
            let destPath = directory.path
            let total = items.count
            await MainActor.run {
                self.closeProgressPanel()
                if wasCancelled {
                    Self.showAlert(
                        title: "Téléchargement annulé",
                        message: "\(finalSaved) fichier(s) enregistré(s) sur \(total) avant l’annulation."
                    )
                } else if finalFailed == 0 {
                    Self.showAlert(
                        title: "Téléchargement terminé",
                        message: "\(finalSaved) fichier(s) enregistré(s) dans\n\(destPath)."
                    )
                } else {
                    Self.showAlert(
                        title: "Téléchargement terminé",
                        message: "\(finalSaved) réussite(s), \(finalFailed) échec(s) sur \(total)."
                    )
                }
            }
        }
    }

    private func downloadOne(
        url: URL,
        suggestedName: String,
        directory: URL,
        cookies: [HTTPCookie]
    ) async throws {
        if cancelled { throw BatchDownloadError.cancelled }
        var request = URLRequest(url: url)
        let header = HTTPCookie.requestHeaderFields(with: cookies)
        for (key, value) in header {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (temp, response) = try await URLSession.shared.download(for: request)
        if cancelled {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.cancelled
        }
        guard let http = response as? HTTPURLResponse else {
            throw BatchDownloadError.http
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw BatchDownloadError.auth
        }
        guard (200 ... 299).contains(http.statusCode) else {
            throw BatchDownloadError.http
        }
        let name = Self.filename(from: http, fallback: suggestedName)
        let dest = Self.uniqueFileURL(directory: directory, filename: name)
        try FileManager.default.moveItem(at: temp, to: dest)
        guard FileManager.default.fileExists(atPath: dest.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
              let size = attrs[.size] as? Int64, size > 0 else {
            try? FileManager.default.removeItem(at: dest)
            throw BatchDownloadError.empty
        }
    }

    private static func filename(from response: HTTPURLResponse, fallback: String) -> String {
        guard let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
              let range = disposition.range(of: "filename=\"") else {
            return fallback
        }
        let after = disposition[range.upperBound...]
        if let end = after.firstIndex(of: "\"") {
            return String(after[..<end])
        }
        return fallback
    }

    private static func uniqueFileURL(directory: URL, filename: String) -> URL {
        let sanitized = (filename as NSString).lastPathComponent
        var candidate = directory.appendingPathComponent(sanitized)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let stem = (sanitized as NSString).deletingPathExtension
        let ext = (sanitized as NSString).pathExtension
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let base = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n))"
            let next = ext.isEmpty ? base : "\(base).\(ext)"
            candidate = directory.appendingPathComponent(next)
            n += 1
        }
        return candidate
    }

    private func showProgressPanel(total: Int) {
        closeProgressPanel()
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Téléchargement"
        panel.isFloatingPanel = true
        progressPanel = panel
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        statusLabel = NSTextField(labelWithString: "0 sur \(total)")
        let bar = NSProgressIndicator()
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = Double(total)
        bar.doubleValue = 0
        progressBar = bar
        let cancel = NSButton(title: "Annuler", target: self, action: #selector(cancelBatch))
        cancelButton = cancel
        stack.addArrangedSubview(statusLabel!)
        stack.addArrangedSubview(bar)
        stack.addArrangedSubview(cancel)
        panel.contentView = stack
        panel.center()
        if let window {
            window.addChildWindow(panel, ordered: .above)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func updateProgress(done: Int, total: Int, name: String) {
        progressBar?.doubleValue = Double(done)
        statusLabel?.stringValue = "\(done) sur \(total) — \(name)"
    }

    private func closeProgressPanel() {
        if let panel = progressPanel, let parent = window {
            parent.removeChildWindow(panel)
        }
        progressPanel?.close()
        progressPanel = nil
    }

    @objc private func cancelBatch() {
        cancelled = true
        cancelButton?.isEnabled = false
        statusLabel?.stringValue = "Annulation…"
    }

    static func showAlert(title: String, message: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.runModal()
        }
    }

    private enum BatchDownloadError: Error {
        case cancelled
        case http
        case empty
        case auth
    }

    private static func sameOrigin(_ url: URL, base: URL) -> Bool {
        guard let bh = base.host, let h = url.host, bh == h else { return false }
        let bp = base.port ?? (base.scheme == "https" ? 443 : 80)
        let up = url.port ?? (url.scheme == "https" ? 443 : 80)
        return bp == up
    }
}

final class FacetBatchDownloadMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var webView: WKWebView?
    private weak var window: NSWindow?

    func attach(webView: WKWebView, window: NSWindow?) {
        self.webView = webView
        self.window = window
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "facetBatchDownload" else { return }
        os_log("facetBatchDownload message received", log: facetBatchLog, type: .info)
        guard let webView else {
            os_log("abort: webView nil", log: facetBatchLog, type: .error)
            FacetBatchDownloadCoordinator.showAlert(title: "Téléchargement impossible", message: "WebView indisponible.")
            return
        }
        guard let body = message.body as? [String: Any],
              let rawItems = body["items"] as? [[String: Any]] else {
            os_log("abort: invalid payload", log: facetBatchLog, type: .error)
            FacetBatchDownloadCoordinator.showAlert(title: "Téléchargement impossible", message: "Format de requête invalide.")
            return
        }
        var parsed: [(url: URL, filename: String)] = []
        for entry in rawItems {
            guard let urlStr = entry["url"] as? String,
                  let filename = entry["filename"] as? String,
                  let url = URL(string: urlStr) else {
                os_log("abort: bad item entry", log: facetBatchLog, type: .error)
                FacetBatchDownloadCoordinator.showAlert(title: "Téléchargement impossible", message: "Requête invalide.")
                return
            }
            parsed.append((url, filename))
        }
        guard !parsed.isEmpty else {
            os_log("abort: empty items", log: facetBatchLog, type: .error)
            FacetBatchDownloadCoordinator.showAlert(title: "Téléchargement impossible", message: "Aucun fichier à télécharger.")
            return
        }
        os_log("starting batch count=%{public}d", log: facetBatchLog, type: .info, parsed.count)
        DispatchQueue.main.async {
            FacetBatchDownloadCoordinator(webView: webView, window: self.window ?? webView.window).start(items: parsed)
        }
    }
}