import AppKit
import Foundation

final class FacetAppDelegate: NSObject, NSApplicationDelegate {
    private var child: Process?
    private var scriptURL: URL?
    private var serverReady = false
    private var readinessPoll: DispatchWorkItem?
    private var lastReopenOpenAt: Date?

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

    /// launch-facet.sh status → 0 when le viewer conforme répond (health + identité).
    private func runLauncherStatus() -> Int32 {
        guard let script = scriptURL else { return 1 }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path, "status"]
        proc.environment = launcherEnvironment(appBundle: false)
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return 1
        }
        proc.waitUntilExit()
        return proc.terminationStatus
    }

    private func startReadinessPolling() {
        readinessPoll?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.child?.isRunning == true else { return }
            if self.runLauncherStatus() == 0 {
                DispatchQueue.main.async {
                    self.serverReady = true
                }
                return
            }
            let again = DispatchWorkItem { [weak self] in
                self?.startReadinessPolling()
            }
            self.readinessPoll = again
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35, execute: again)
        }
        readinessPoll = item
        DispatchQueue.global(qos: .utility).async(execute: item)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        serverReady = false
        NSApp.setActivationPolicy(.regular)

        guard let res = Bundle.main.resourceURL else {
            NSLog("Facet: missing Resources")
            NSApp.terminate(nil)
            return
        }
        let script = res.appendingPathComponent("launch-facet.sh")
        guard FileManager.default.isExecutableFile(atPath: script.path) else {
            NSLog("Facet: launch-facet.sh not executable at %@", script.path)
            NSApp.terminate(nil)
            return
        }
        scriptURL = script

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
            NSLog("Facet: failed to start launcher: %@", error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        startReadinessPolling()
    }

    @objc private func childExited(_ note: Notification) {
        readinessPoll?.cancel()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        readinessPoll?.cancel()
        guard let proc = child, proc.isRunning else {
            return .terminateNow
        }
        proc.interrupt()
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(12)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.15)
            }
            if proc.isRunning {
                proc.terminate()
            }
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let script = scriptURL else { return false }
        guard child?.isRunning == true else { return false }
        guard serverReady else { return false }
        if let last = lastReopenOpenAt, Date().timeIntervalSince(last) < 3 {
            return false
        }
        lastReopenOpenAt = Date()

        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/bin/bash")
        open.arguments = [script.path, "open"]
        open.environment = launcherEnvironment(appBundle: false)
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        try? open.run()
        return false
    }
}

let app = NSApplication.shared
let delegate = FacetAppDelegate()
app.delegate = delegate
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)