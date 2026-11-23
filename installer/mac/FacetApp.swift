import AppKit
import Foundation

final class FacetAppDelegate: NSObject, NSApplicationDelegate {
    private var child: Process?
    private var scriptURL: URL?
    private var launchFinishedAt = Date()
    private var lastReopenOpenAt: Date?

    private func launcherEnvironment(appBundle: Bool) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if appBundle {
            env["FACET_APP_BUNDLE"] = "1"
        }
        for key in ["DB_PATH", "FACET_CONFIG", "FACET_INSTALL_ROOT", "FACET_CODE", "FACET_PORT"] {
            env.removeValue(forKey: key)
        }
        return env
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchFinishedAt = Date()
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
        }
    }

    @objc private func childExited(_ note: Notification) {
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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
        guard let proc = child, proc.isRunning else { return false }
        // macOS peut appeler reopen au lancement : ne pas doubler l'ouverture navigateur du mode app.
        guard Date().timeIntervalSince(launchFinishedAt) > 12 else { return false }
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