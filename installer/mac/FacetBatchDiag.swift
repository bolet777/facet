import Foundation
import os.log

/// Jalons corrélables dans Console (`subsystem` ca.bolet777.facet.viewer, category BatchDownload).
enum FacetBatchPhase: String {
    case jsMessage
    case parseOK
    case parseFail
    case dirPrompt
    case dirAuto
    case dirChosen
    case dirCancelled
    case coordinatorRun
    case batchModeOn
    case progressShow
    case itemBegin
    case iframeJS
    case waitDownload
    case downloadDest
    case downloadFinish
    case downloadFail
    case itemDone
    case batchModeOff
    case progressHide
    case summary
    case coordinatorDone
}

enum FacetBatchProgressStyle: String {
    case none
    case windowTitle
    case overlay

    static func fromEnvironment() -> FacetBatchProgressStyle {
        let raw = ProcessInfo.processInfo.environment["FACET_BATCH_PROGRESS"] ?? "windowTitle"
        return FacetBatchProgressStyle(rawValue: raw) ?? .windowTitle
    }
}

enum FacetBatchDiag {
    private static let log = OSLog(subsystem: "ca.bolet777.facet.viewer", category: "BatchDownload")

    static func mark(_ phase: FacetBatchPhase, _ detail: String = "") {
        if detail.isEmpty {
            os_log("[%{public}@]", log: log, type: .info, phase.rawValue)
        } else {
            os_log("[%{public}@] %{public}@", log: log, type: .info, phase.rawValue, detail)
        }
        #if FACET_BATCH_DIAG
        fputs("[FacetBatch] \(phase.rawValue)\(detail.isEmpty ? "" : " \(detail)")\n", stderr)
        #endif
    }
}

/// Progression lot — pas de @MainActor (évite les contrôles d’exécuteur Swift pendant les commits WebKit).
protocol FacetBatchProgressHosting: AnyObject {
    func showBatchProgress(total: Int, onCancel: @escaping () -> Void)
    func updateBatchProgress(done: Int, total: Int, filename: String)
    func hideBatchProgress()
}