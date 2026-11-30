import AppKit
import Foundation

final class FacetAppDelegate: NSObject, NSApplicationDelegate {
    private var child: Process?
    private var scriptURL: URL?
    private var serverReady = false
    private var readinessPoll: DispatchWorkItem?
    private var lastReopenOpenAt: Date?
    private var webViewController: FacetWebViewController?
    private var aboutController: FacetAboutWindowController?
    private var uiMode = "browser"
    private var facetBaseURL: URL?
    private var launchFailed = false
    private var isQuitting = false

    private func launcherEnvironment(appBundle: Bool) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if appBundle {
            env["FACET_APP_BUNDLE"] = "1"
        }
        env["FACET_LAUNCHER_QUIET"] = "1"
        for key in ["DB_PATH", "FACET_CONFIG", "FACET_INSTALL_ROOT", "FACET_CODE", "FACET_PORT"] {
            env.removeValue(forKey: key)
        }
        return env
    }

    private func runLauncher(_ args: [String]) -> (status: Int32, stdout: String) {
        guard let script = scriptURL else { return (1, "") }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path] + args
        proc.environment = launcherEnvironment(appBundle: false)
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return (1, "")
        }
        proc.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, text)
    }

    private func runLauncherStatus() -> Int32 { runLauncher(["status"]).status }

    private func resolveFacetURL() -> URL? {
        let (code, text) = runLauncher(["url"])
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        guard code == 0, let url = URL(string: line), url.host != nil else { return nil }
        return url
    }

    private func resolveUIMode() -> String {
        let (_, text) = runLauncher(["ui"])
        return text.isEmpty ? "browser" : text
    }

    private func startReadinessPolling(onReady: @escaping () -> Void, onFailure: @escaping () -> Void) {
        readinessPoll?.cancel()
        var attempts = 0
        let maxAttempts = 260

        func poll() {
            guard child?.isRunning == true else {
                DispatchQueue.main.async { onFailure() }
                return
            }
            if runLauncherStatus() == 0 {
                serverReady = true
                DispatchQueue.main.async { onReady() }
                return
            }
            attempts += 1
            if attempts >= maxAttempts {
                launchFailed = true
                DispatchQueue.main.async { onFailure() }
                return
            }
            let again = DispatchWorkItem { poll() }
            readinessPoll = again
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35, execute: again)
        }
        DispatchQueue.global(qos: .utility).async { poll() }
    }

    private func startLauncherChild() {
        guard let script = scriptURL else { return }
        launchFailed = false
        serverReady = false
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path, "app"]
        proc.environment = launcherEnvironment(appBundle: true)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        child = proc
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(childExited),
            name: Process.didTerminateNotification,
            object: proc
        )
        do {
            try proc.run()
        } catch {
            webViewController?.showError("Impossible de démarrer le lanceur Facet.")
        }
    }

    /// Path only: the launcher prints the key file location, never the key.
    private func readAccessKey() -> String? {
        let (code, text) = runLauncher(["access-key-path"])
        guard code == 0 else { return nil }
        let path = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard !path.isEmpty, FileManager.default.isReadableFile(atPath: path) else { return nil }
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Test-only entry. Reads a key file under a temporary directory and uses the
    /// same `/api/access` load as the installed app. It does not call the launcher,
    /// so it cannot see ~/.config/facet or the real library.
    private func openAccessRepro() {
        let env = ProcessInfo.processInfo.environment
        let port = env["FACET_ACCESS_REPRO_PORT"] ?? ""
        guard !port.isEmpty, let url = URL(string: "http://127.0.0.1:\(port)/") else {
            webViewController?.showError("FACET_ACCESS_REPRO : port invalide")
            return
        }
        if env["FACET_ACCESS_REPRO_BARE"] == "1" {
            webViewController?.loadGallery(url: url)
            return
        }
        guard let keyPath = env["FACET_ACCESS_REPRO_KEY_FILE"], reproKeyPathAllowed(keyPath),
              let raw = try? String(contentsOfFile: keyPath, encoding: .utf8) else {
            webViewController?.showError("FACET_ACCESS_REPRO : clé de test illisible")
            return
        }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            webViewController?.showError("FACET_ACCESS_REPRO : clé de test vide")
            return
        }
        webViewController?.loadGallery(url: url, accessKey: key)
    }

    private func reproKeyPathAllowed(_ path: String) -> Bool {
        if path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/") {
            return true
        }
        let tmp = NSTemporaryDirectory()
        return !tmp.isEmpty && path.hasPrefix(tmp)
    }

    private func openWebGallery(_ url: URL) {
        if ProcessInfo.processInfo.environment["FACET_BATCH_REPRO"] == "1" {
            webViewController?.loadGallery(url: url)
            return
        }
        guard let key = readAccessKey() else {
            webViewController?.showError(
                "Clé d'accès locale illisible. Le lanceur ne l'écrit pas dans ses journaux."
            )
            return
        }
        webViewController?.loadGallery(url: url, accessKey: key)
    }

    private func beginServerWait() {
        if uiMode == "webview" {
            webViewController?.showWaiting("Démarrage de Facet…")
        }
        startReadinessPolling { [weak self] in
            guard let self else { return }
            guard let url = self.resolveFacetURL() else {
                self.webViewController?.showError("URL Facet introuvable.")
                return
            }
            self.facetBaseURL = url
            if self.uiMode == "webview" {
                self.openWebGallery(url)
            }
        } onFailure: { [weak self] in
            self?.webViewController?.showError(
                "Le serveur ne répond pas (délai dépassé ou processus arrêté).\nConsultez logs/viewer.err.log dans votre dossier Facet."
            )
        }
    }

    private func retryLaunch() {
        if child?.isRunning != true {
            startLauncherChild()
        }
        beginServerWait()
    }

    private func setupMainMenu() {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Facet"
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: appName)
        appMenuItem.submenu = appMenu

        let about = NSMenuItem(
            title: "À propos de \(appName)",
            action: #selector(showAbout(_:)),
            keyEquivalent: ""
        )
        about.target = self
        appMenu.addItem(about)
        appMenu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quitter \(appName)",
            action: #selector(quitFacet(_:)),
            keyEquivalent: "q"
        )
        quit.keyEquivalentModifierMask = .command
        quit.target = self
        appMenu.addItem(quit)

        NSApp.mainMenu = mainMenu
    }

    @objc private func showAbout(_ sender: Any?) {
        if aboutController == nil {
            aboutController = FacetAboutWindowController()
        }
        aboutController?.show()
    }

    @objc private func quitFacet(_ sender: Any?) {
        NSApp.terminate(sender)
    }

    /// Arrêt du viewer conforme à `launch-facet.sh stop` (même politique que le lanceur bash).
    private func shutdownManagedFacetServer() {
        if let proc = child, proc.isRunning {
            proc.interrupt()
            let deadline = Date().addingTimeInterval(12)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.15)
            }
            if proc.isRunning {
                proc.terminate()
                let killDeadline = Date().addingTimeInterval(3)
                while proc.isRunning && Date() < killDeadline {
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
        }
        _ = runLauncher(["stop"])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.delegate = self
        setupMainMenu()

        guard let res = Bundle.main.resourceURL else {
            NSLog("Facet: missing Resources")
            NSApp.terminate(nil)
            return
        }
        let script = res.appendingPathComponent("launch-facet.sh")
        guard FileManager.default.isExecutableFile(atPath: script.path) else {
            NSLog("Facet: launch-facet.sh not executable")
            NSApp.terminate(nil)
            return
        }
        scriptURL = script
        if ProcessInfo.processInfo.environment["FACET_ACCESS_REPRO"] == "1" {
            let wvc = FacetWebViewController()
            webViewController = wvc
            wvc.showWaiting("Démarrage de Facet…")
            openAccessRepro()
            return
        }
        // Present a window before the launcher opens the library. macOS only
        // shows the folder-access prompt for a foreground app, and the prompt
        // needs this run loop. The launcher itself must not be waited on here:
        // its open() of the volume blocks until that prompt is answered.
        let wvc = FacetWebViewController()
        wvc.setRetryHandler { [weak self] in self?.retryLaunch() }
        webViewController = wvc
        wvc.showWaiting("Démarrage de Facet…")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let mode = self.resolveUIMode()
            DispatchQueue.main.async {
                self.continueLaunch(mode: mode)
            }
        }
    }

    private func continueLaunch(mode: String) {
        uiMode = mode
        if uiMode == "webview", webViewController == nil {
            let wvc = FacetWebViewController()
            wvc.setRetryHandler { [weak self] in self?.retryLaunch() }
            webViewController = wvc
            wvc.showWaiting("Démarrage de Facet…")
        }

        if ProcessInfo.processInfo.environment["FACET_BATCH_REPRO"] == "1" {
            let port = ProcessInfo.processInfo.environment["FACET_BATCH_REPRO_PORT"] ?? "18765"
            let batchMode = ProcessInfo.processInfo.environment["FACET_BATCH_REPRO_MODE"] ?? "batch"
            guard let url = URL(string: "http://127.0.0.1:\(port)/?mode=\(batchMode)") else {
                webViewController?.showError("FACET_BATCH_REPRO : port invalide")
                return
            }
            webViewController?.loadGallery(url: url)
            return
        }

        startLauncherChild()
        beginServerWait()
    }

    @objc private func childExited(_ note: Notification) {
        readinessPoll?.cancel()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isQuitting { return }
            if self.uiMode == "webview" {
                if self.runLauncherStatus() == 0 {
                    self.serverReady = true
                    if let url = self.facetBaseURL ?? self.resolveFacetURL() {
                        self.facetBaseURL = url
                        self.openWebGallery(url)
                    }
                    return
                }
                self.webViewController?.showError(
                    "Le serveur Facet s’est arrêté.\nUtilisez Réessayer ou quittez avec Cmd+Q."
                )
            } else {
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isQuitting else { return .terminateNow }
        isQuitting = true
        readinessPoll?.cancel()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.shutdownManagedFacetServer()
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if uiMode == "webview" {
            if serverReady, let url = facetBaseURL ?? resolveFacetURL() {
                facetBaseURL = url
                webViewController?.showAndFocus()
            } else {
                webViewController?.showWaiting("Démarrage de Facet…")
            }
            return false
        }
        guard serverReady, child?.isRunning == true else { return false }
        if let last = lastReopenOpenAt, Date().timeIntervalSince(last) < 3 { return false }
        lastReopenOpenAt = Date()
        _ = runLauncher(["open"])
        return false
    }
}