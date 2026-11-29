import AppKit
import WebKit

enum FacetBatchFileNaming {
    static func uniqueURL(directory: URL, filename: String) -> URL {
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
}

enum BatchItemWaitError: LocalizedError {
    case http(Int)
    case empty
    case cancelled
    case timeout

    var errorDescription: String? {
        switch self {
        case .http(let code): return "HTTP \(code)"
        case .empty: return "Fichier vide ou absent"
        case .cancelled: return "Annulé"
        case .timeout: return "Délai dépassé"
        }
    }
}

/// Lot : iframes + WKDownload, boucle **main queue / callbacks** (pas async/await).
final class FacetBatchDownloadCoordinator {
    private weak var webView: WKWebView?
    private weak var window: NSWindow?
    private weak var progressHost: (any FacetBatchProgressHosting)?
    private let downloadHandler: FacetDownloadHandler
    private var cancelled = false
    private var runSaved = 0
    private var runFailures: [(name: String, reason: String)] = []
    private var runItems: [(url: URL, filename: String)] = []
    private var runDirectory: URL?
    private let onComplete: (() -> Void)?

    init(
        webView: WKWebView,
        window: NSWindow?,
        downloadHandler: FacetDownloadHandler,
        progressHost: (any FacetBatchProgressHosting)?,
        onComplete: (() -> Void)? = nil
    ) {
        self.webView = webView
        self.window = window
        self.downloadHandler = downloadHandler
        self.progressHost = progressHost
        self.onComplete = onComplete
    }

    func start(items: [(url: URL, filename: String)]) {
        FacetBatchDiag.mark(.coordinatorRun, "items=\(items.count)")
        guard let webView, webView.url?.host != nil else {
            showTerminalAlert(title: "Téléchargement impossible", message: "Galerie non prête.")
            releaseCoordinator()
            return
        }
        guard let base = webView.url else {
            releaseCoordinator()
            return
        }
        let allowed = items.filter { Self.sameOrigin($0.url, base: base) }
        guard allowed.count == items.count, !allowed.isEmpty else {
            showTerminalAlert(title: "Téléchargement impossible", message: "URL non autorisée.")
            releaseCoordinator()
            return
        }
        resolveBatchDirectory(count: allowed.count) { [weak self] directory in
            guard let self else { return }
            if let directory {
                FacetBatchDiag.mark(.dirChosen, directory.path)
                // Laisser AppKit finir la feuille open/save (voucher openAndSave) avant iframe + WKDownload.
                DispatchQueue.main.async {
                    self.runOnMain(items: allowed, directory: directory)
                }
            } else {
                FacetBatchDiag.mark(.dirCancelled)
                self.releaseCoordinator()
            }
        }
    }

    private func resolveBatchDirectory(count: Int, completion: @escaping (URL?) -> Void) {
        if let path = ProcessInfo.processInfo.environment["FACET_BATCH_REPRO_DIR"]?.trimmingCharacters(in: .whitespaces),
           !path.isEmpty {
            FacetBatchDiag.mark(.dirAuto, path)
            completion(URL(fileURLWithPath: path, isDirectory: true))
            return
        }
        FacetBatchDiag.mark(.dirPrompt)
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
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            DispatchQueue.main.async {
                completion(response == .OK ? panel.url : nil)
            }
        }
        if let presenter {
            panel.beginSheetModal(for: presenter, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func releaseCoordinator() {
        FacetBatchDiag.mark(.coordinatorDone)
        onComplete?()
    }

    private func runOnMain(items: [(url: URL, filename: String)], directory: URL) {
        assert(Thread.isMainThread)
        cancelled = false
        FacetBatchDiag.mark(.batchModeOn, directory.path)
        downloadHandler.startBatchMode(directory: directory)
        progressHost?.showBatchProgress(total: items.count) { [weak self] in
            self?.userCancelledBatch()
        }
        runSaved = 0
        runFailures = []
        runItems = items
        runDirectory = directory
        processItem(at: 0)
    }

    private func processItem(at index: Int) {
        assert(Thread.isMainThread)
        let items = runItems
        let directory = runDirectory
        if ProcessInfo.processInfo.environment["FACET_BATCH_REPRO_CANCEL"] == "1", index >= 1 {
            cancelled = true
        }
        if cancelled || index >= items.count || directory == nil {
            tearDownAndSummarize()
            return
        }
        guard let webView = webView else {
            tearDownAndSummarize()
            return
        }
        let item = items[index]
        let label = item.filename
        FacetBatchDiag.mark(.itemBegin, label)
        progressHost?.updateBatchProgress(done: index, total: items.count, filename: label)
        let jsonLiteral: String
        do {
            let encoded = try JSONEncoder().encode(item.url.absoluteString)
            guard let lit = String(data: encoded, encoding: .utf8) else {
                runFailures.append((label, BatchItemWaitError.empty.errorDescription ?? "vide"))
                processItem(at: index + 1)
                return
            }
            jsonLiteral = lit
        } catch {
            runFailures.append((label, error.localizedDescription))
            processItem(at: index + 1)
            return
        }
        let js = "window.__facetMacBatchFrame(\(jsonLiteral));"
        FacetBatchDiag.mark(.iframeJS, label)
        webView.evaluateJavaScript(js) { [weak self] _, jsError in
            guard let self else { return }
            DispatchQueue.main.async {
                if let jsError {
                    self.runFailures.append((label, jsError.localizedDescription))
                    FacetBatchDiag.mark(.itemDone, "js \(label)")
                    self.processItem(at: index + 1)
                    return
                }
                FacetBatchDiag.mark(.waitDownload, label)
                self.downloadHandler.waitForBatchItem { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success(let fileURL):
                            if self.validateSavedFile(at: fileURL) {
                                self.runSaved += 1
                                FacetBatchDiag.mark(.itemDone, "ok \(label)")
                            } else {
                                self.runFailures.append((label, BatchItemWaitError.empty.errorDescription ?? "vide"))
                                FacetBatchDiag.mark(.itemDone, "empty \(label)")
                            }
                        case .failure(let err):
                            let reason = (err as? LocalizedError)?.errorDescription ?? err.localizedDescription
                            self.runFailures.append((label, reason))
                            FacetBatchDiag.mark(.itemDone, "fail \(label)")
                        }
                        self.progressHost?.updateBatchProgress(
                            done: index + 1,
                            total: items.count,
                            filename: label
                        )
                        self.processItem(at: index + 1)
                    }
                }
            }
        }
    }

    private func tearDownAndSummarize() {
        let items = runItems
        let directory = runDirectory
        FacetBatchDiag.mark(.batchModeOff)
        downloadHandler.endBatchMode()
        progressHost?.hideBatchProgress()
        let wasCancelled = cancelled
        let failureLines = runFailures.map { "• \($0.name) : \($0.reason)" }.joined(separator: "\n")
        releaseCoordinator()
        FacetBatchDiag.mark(.summary, "saved=\(runSaved) failed=\(runFailures.count)")
        guard let directory else { return }
        let summary = Self.summaryBody(
            saved: runSaved,
            failed: runFailures.count,
            total: items.count,
            destPath: directory.path,
            failures: failureLines,
            cancelled: wasCancelled
        )
        if ProcessInfo.processInfo.environment["FACET_BATCH_REPRO"] == "1" {
            fputs("[FacetBatch] REPRO_SUMMARY \(summary)\n", stderr)
            fflush(stderr)
            webView?.evaluateJavaScript(
                "window.__facetBatchDone && window.__facetBatchDone()",
                completionHandler: nil
            )
            return
        }
        showTerminalAlert(
            title: wasCancelled ? "Téléchargement annulé" : "Téléchargement terminé",
            message: summary
        )
    }

    private func userCancelledBatch() {
        FacetBatchDiag.mark(.itemDone, "user cancel")
        cancelled = true
        downloadHandler.endBatchMode()
    }

    private func validateSavedFile(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64, size > 0 else { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 64)) ?? Data()
        if let text = String(data: prefix, encoding: .utf8)?.lowercased(),
           text.contains("<!doctype") || text.hasPrefix("{") {
            return false
        }
        return true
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

    private static func sameOrigin(_ url: URL, base: URL) -> Bool {
        guard let bh = base.host, let h = url.host, bh == h else { return false }
        let bp = base.port ?? (base.scheme == "https" ? 443 : 80)
        let up = url.port ?? (url.scheme == "https" ? 443 : 80)
        return bp == up
    }

    private func showTerminalAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

final class FacetBatchDownloadMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var webView: WKWebView?
    private weak var window: NSWindow?
    private weak var downloadHandler: FacetDownloadHandler?
    private weak var progressHost: (any FacetBatchProgressHosting)?
    private var activeCoordinator: FacetBatchDownloadCoordinator?

    func attach(
        webView: WKWebView,
        window: NSWindow?,
        downloadHandler: FacetDownloadHandler,
        progressHost: (any FacetBatchProgressHosting)?
    ) {
        self.webView = webView
        self.window = window
        self.downloadHandler = downloadHandler
        self.progressHost = progressHost
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        FacetBatchDiag.mark(.jsMessage)
        guard message.name == "facetBatchDownload", let webView else { return }
        guard activeCoordinator == nil else {
            FacetBatchDownloadCoordinator.showStaticAlert(title: "Téléchargement en cours", message: "Un lot est déjà en cours.")
            return
        }
        guard let body = message.body as? [String: Any],
              let rawItems = body["items"] as? [[String: Any]] else {
            FacetBatchDiag.mark(.parseFail, "body")
            FacetBatchDownloadCoordinator.showStaticAlert(title: "Téléchargement impossible", message: "Format de requête invalide.")
            return
        }
        var parsed: [(url: URL, filename: String)] = []
        for entry in rawItems {
            guard let urlStr = entry["url"] as? String,
                  let filename = entry["filename"] as? String,
                  let url = URL(string: urlStr) else {
                FacetBatchDiag.mark(.parseFail, "item")
                FacetBatchDownloadCoordinator.showStaticAlert(title: "Téléchargement impossible", message: "Requête invalide.")
                return
            }
            parsed.append((url, filename))
        }
        guard !parsed.isEmpty else { return }
        FacetBatchDiag.mark(.parseOK, "count=\(parsed.count)")
        DispatchQueue.main.async { [weak self] in
            guard let self, let downloadHandler = self.downloadHandler else { return }
            let coord = FacetBatchDownloadCoordinator(
                webView: webView,
                window: self.window ?? webView.window,
                downloadHandler: downloadHandler,
                progressHost: self.progressHost
            ) { [weak self] in self?.activeCoordinator = nil }
            self.activeCoordinator = coord
            coord.start(items: parsed)
        }
    }
}

extension FacetBatchDownloadCoordinator {
    static func showStaticAlert(title: String, message: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.runModal()
        }
    }
}