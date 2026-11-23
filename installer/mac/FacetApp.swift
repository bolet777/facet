import AppKit
import Foundation

final class FacetAppDelegate: NSObject, NSApplicationDelegate {
    private var child: Process?
    private var scriptURL: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        var env = ProcessInfo.processInfo.environment
        env["FACET_APP_BUNDLE"] = "1"
        proc.environment = env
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
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/bin/bash")
        open.arguments = [script.path, "open"]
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