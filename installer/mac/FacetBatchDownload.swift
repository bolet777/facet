import AppKit
import WebKit
import os.log

private let facetBatchLog = OSLog(subsystem: "ca.bolet777.facet.viewer", category: "BatchDownload")

/// Téléchargements groupés : un dossier, fichiers via URLSession (cookies WKWebView + Bearer optionnel).
final class FacetBatchDownloadCoordinator {
    private weak var webView: WKWebView?
    private weak var window: NSWindow?
    private var cancelled = false
    private var progressPanel: NSPanel?
    private var cancelButton: NSButton?
    private var progressBar: NSProgressIndicator?
    private var statusLabel: NSTextField?
    private let bearerToken: String?
    private var urlSession: URLSession?
    private let onComplete: (() -> Void)?

    init(webView: WKWebView, window: NSWindow?, bearerToken: String? = nil, onComplete: (() -> Void)? = nil) {
        self.webView = webView
        self.window = window
        self.bearerToken = bearerToken
        self.onComplete = onComplete
    }

    func start(items: [(url: URL, filename: String)]) {
        os_log("start items=%{public}d bearer=%{public}@", log: facetBatchLog, type: .info, items.count, bearerToken == nil ? "no" : "yes")
        guard let webView, webView.url?.host != nil else {
            os_log("abort: gallery url missing", log: facetBatchLog, type: .error)
            Self.showAlert(title: "Téléchargement impossible", message: "Galerie non prête.")
            finishCoordinator()
            return
        }
        guard let base = webView.url else { finishCoordinator(); return }
        let allowed = items.filter { url, _ in Self.sameOrigin(url, base: base) }
        guard allowed.count == items.count, !allowed.isEmpty else {
            Self.showAlert(title: "Téléchargement impossible", message: "URL non autorisée.")
            finishCoordinator()
            return
        }
        promptDirectory(count: allowed.count) { [weak self] directory in
            guard let self, let directory else {
                self?.finishCoordinator()
                return
            }
            self.run(items: allowed, directory: directory)
        }
    }

    private func finishCoordinator() {
        urlSession?.invalidateAndCancel()
        urlSession = nil
        onComplete?()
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
            guard let self else { return }
            self.urlSession = Self.makeSession(cookies: cookies)
            self.downloadAll(items: items, directory: directory)
        }
    }

    private func downloadAll(items: [(url: URL, filename: String)], directory: URL) {
        Task { [weak self] in
            guard let self else { return }
            var saved = 0
            var failures: [(name: String, reason: String)] = []
            var halt = false
            for (index, item) in items.enumerated() {
                if self.cancelled || halt { break }
                let label = item.filename
                os_log("item begin %{public}@ url=%{public}@", log: facetBatchLog, type: .info, label, item.url.path)
                await MainActor.run {
                    self.updateProgress(done: index, total: items.count, name: label)
                }
                do {
                    try await self.downloadOne(url: item.url, suggestedName: label, directory: directory)
                    saved += 1
                    os_log("item ok %{public}@", log: facetBatchLog, type: .info, label)
                } catch let err as BatchDownloadError {
                    let reason = err.userMessage
                    os_log("item fail %{public}@ %{public}@", log: facetBatchLog, type: .error, label, reason)
                    failures.append((label, reason))
                    if err.haltsBatch { halt = true }
                } catch {
                    let reason = error.localizedDescription
                    os_log("item fail %{public}@ %{public}@", log: facetBatchLog, type: .error, label, reason)
                    failures.append((label, reason))
                }
                await MainActor.run {
                    self.updateProgress(done: index + 1, total: items.count, name: label)
                }
            }
            let wasCancelled = self.cancelled
            let finalSaved = saved
            let failureLines = failures.map { "• \($0.name) : \($0.reason)" }.joined(separator: "\n")
            let destPath = directory.path
            let total = items.count
            await MainActor.run {
                self.closeProgressPanel()
                self.finishCoordinator()
                if wasCancelled {
                    Self.showAlert(
                        title: "Téléchargement annulé",
                        message: Self.summaryBody(saved: finalSaved, failed: failures.count, total: total, destPath: destPath, failures: failureLines, cancelled: true)
                    )
                } else {
                    Self.showAlert(
                        title: "Téléchargement terminé",
                        message: Self.summaryBody(saved: finalSaved, failed: failures.count, total: total, destPath: destPath, failures: failureLines, cancelled: false)
                    )
                }
            }
        }
    }

    private static func summaryBody(
        saved: Int,
        failed: Int,
        total: Int,
        destPath: String,
        failures: String,
        cancelled: Bool
    ) -> String {
        var lines: [String] = []
        if cancelled {
            lines.append("\(saved) fichier(s) enregistré(s) sur \(total) avant l’annulation.")
        } else if failed == 0 {
            lines.append("\(saved) fichier(s) enregistré(s) dans")
            lines.append(destPath)
        } else {
            lines.append("\(saved) réussite(s), \(failed) échec(s) sur \(total).")
            if saved > 0 { lines.append("Dossier : \(destPath)") }
        }
        if !failures.isEmpty {
            lines.append("")
            lines.append("Échecs :")
            lines.append(failures)
        }
        return lines.joined(separator: "\n")
    }

    private func downloadOne(
        url: URL,
        suggestedName: String,
        directory: URL
    ) async throws {
        if cancelled { throw BatchDownloadError.cancelled }
        guard let session = urlSession else { throw BatchDownloadError.session }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = true
        if let bearer = bearerToken, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        let (temp, response) = try await session.download(for: request)
        defer { if !FileManager.default.fileExists(atPath: temp.path) { /* moved or removed */ } }
        if cancelled {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.cancelled
        }
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.http(status: 0)
        }
        os_log("item http %{public}d type=%{public}@", log: facetBatchLog, type: .info, http.statusCode, http.mimeType ?? "?")
        if http.statusCode == 401 || http.statusCode == 403 {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.auth
        }
        guard (200 ... 299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.http(status: http.statusCode)
        }
        let mime = http.mimeType?.lowercased() ?? ""
        if mime.contains("text/html") || mime.contains("application/json") {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.notImage(detail: mime.isEmpty ? "type inconnu" : mime)
        }
        try Self.validateDownloadedFile(at: temp, mime: mime)
        let name = Self.filename(from: http, fallback: suggestedName)
        let dest = Self.uniqueFileURL(directory: directory, filename: name)
        do {
            try FileManager.default.moveItem(at: temp, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw BatchDownloadError.write(detail: error.localizedDescription)
        }
        guard FileManager.default.fileExists(atPath: dest.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
              let size = attrs[.size] as? Int64, size > 0 else {
            try? FileManager.default.removeItem(at: dest)
            throw BatchDownloadError.empty
        }
        try Self.validateDownloadedFile(at: dest, mime: mime)
    }

    private static func validateDownloadedFile(at url: URL, mime: String) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw BatchDownloadError.empty
        }
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 256) ?? Data()
        if prefix.isEmpty { throw BatchDownloadError.empty }
        if let text = String(data: prefix, encoding: .utf8)?.lowercased() {
            if text.contains("<!doctype") || text.hasPrefix("{") || text.hasPrefix("[") {
                throw BatchDownloadError.notImage(detail: "réponse HTML/JSON (session expirée ?)")
            }
        }
        if mime.hasPrefix("image/") || mime.contains("octet-stream") { return }
        if prefix.starts(with: [0xFF, 0xD8, 0xFF]) { return }
        if prefix.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return }
        if prefix.starts(with: [0x52, 0x49, 0x46, 0x46]) { return } // webp riff
        throw BatchDownloadError.notImage(detail: mime.isEmpty ? "format non reconnu" : mime)
    }

    private static func makeSession(cookies: [HTTPCookie]) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.waitsForConnectivity = true
        let storage = HTTPCookieStorage()
        for cookie in cookies {
            storage.setCookie(cookie)
        }
        config.httpCookieStorage = storage
        return URLSession(configuration: config)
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
        urlSession?.invalidateAndCancel()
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
        case session
        case http(status: Int)
        case empty
        case auth
        case notImage(detail: String)
        case write(detail: String)

        var haltsBatch: Bool {
            if case .auth = self { return true }
            return false
        }

        var userMessage: String {
            switch self {
            case .cancelled: return "Annulé"
            case .session: return "Session réseau indisponible"
            case .http(let status): return status > 0 ? "HTTP \(status)" : "Réponse HTTP invalide"
            case .empty: return "Fichier vide"
            case .auth: return "Authentification requise (HTTP 401/403)"
            case .notImage(let detail): return "Pas une image (\(detail))"
            case .write(let detail): return "Écriture : \(detail)"
            }
        }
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
    private var activeCoordinator: FacetBatchDownloadCoordinator?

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
        guard activeCoordinator == nil else {
            FacetBatchDownloadCoordinator.showAlert(title: "Téléchargement en cours", message: "Un lot est déjà en cours.")
            return
        }
        guard let body = message.body as? [String: Any],
              let rawItems = body["items"] as? [[String: Any]] else {
            os_log("abort: invalid payload", log: facetBatchLog, type: .error)
            FacetBatchDownloadCoordinator.showAlert(title: "Téléchargement impossible", message: "Format de requête invalide.")
            return
        }
        let bearer = body["bearer"] as? String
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
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let coord = FacetBatchDownloadCoordinator(
                webView: webView,
                window: self.window ?? webView.window,
                bearerToken: bearer
            ) { [weak self] in
                self?.activeCoordinator = nil
            }
            self.activeCoordinator = coord
            coord.start(items: parsed)
        }
    }
}