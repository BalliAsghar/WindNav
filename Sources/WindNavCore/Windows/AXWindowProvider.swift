import AppKit
import Foundation

@MainActor
final class AXWindowProvider: WindowProvider, FocusedWindowProvider {
    private var config: WindNavConfig = .default
    private let regularApps = RegularAppList()
    // Latest answer of every app that has windows.
    private var scanByPID: [pid_t: AXAppScan] = [:]

    func updateConfig(_ config: WindNavConfig) {
        self.config = config
    }

    func currentSnapshot() async throws -> [WindowSnapshot] {
        let apps = regularApps.apps.filter { !$0.isTerminated }
        let scans = AXAppScan.scan(pids: apps.map(\.processIdentifier))
        let previousScanByPID = scanByPID
        scanByPID.removeAll(keepingCapacity: true)
        // Only apps without windows need it: it costs ~3 ms, and ~300 ms while the HUD is being redrawn.
        lazy var cgEvidenceByPID = CGWindowPresence.collectWindowEvidenceByPID()
        var snapshots: [WindowSnapshot] = []

        for (app, latestScan) in zip(apps, scans) {
            let pid = app.processIdentifier
            // A busy app, e.g. one still activating, keeps the windows it last reported.
            let scan = latestScan.missReason == .axTimeout ? previousScanByPID[pid] ?? latestScan : latestScan
            guard scan.windows.isEmpty else {
                scanByPID[pid] = scan
                let bundleId = app.bundleIdentifier
                let appName = app.localizedName
                let isHidden = app.isHidden
                for window in scan.windows {
                    snapshots.append(WindowSnapshot(
                        windowId: window.windowId,
                        pid: pid,
                        bundleId: bundleId,
                        appName: appName,
                        frame: window.frame,
                        isMinimized: window.isMinimized,
                        appIsHidden: isHidden,
                        isFullscreen: window.isFullscreen,
                        title: window.title
                    ))
                }
                continue
            }
            guard AXWindowFallbackClassifier.canFallBack(
                bundleId: app.bundleIdentifier,
                showEmptyApps: config.visibility.showEmptyApps
            ) else { continue }
            let cgEvidence = cgEvidenceByPID[pid] ?? .none
            let isWindowlessApp = cgEvidence != .strong
            Logger.debug(
                .windows,
                "ax-miss reason=\(scan.missReason.rawValue) pid=\(pid) cg-evidence=\(cgEvidence) windowless=\(isWindowlessApp)"
            )
            snapshots.append(syntheticSnapshot(app: app, isWindowlessApp: isWindowlessApp))
        }

        return snapshots
    }

    // Answered from the latest scan: both coordinators ask right after taking a snapshot.
    func focusedWindowID() async -> UInt32? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return nil }
        return scanByPID[frontmost.processIdentifier]?.focusedWindowID
    }

    private func syntheticSnapshot(app: NSRunningApplication, isWindowlessApp: Bool) -> WindowSnapshot {
        WindowSnapshot(
            windowId: SyntheticWindowID.make(pid: app.processIdentifier),
            pid: app.processIdentifier,
            bundleId: app.bundleIdentifier,
            appName: app.localizedName,
            frame: .zero,
            isMinimized: false,
            appIsHidden: app.isHidden,
            isFullscreen: false,
            title: app.localizedName,
            isWindowlessApp: isWindowlessApp
        )
    }
}
