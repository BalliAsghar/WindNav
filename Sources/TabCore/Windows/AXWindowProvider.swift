import AppKit
import ApplicationServices
import Foundation

@MainActor
final class AXWindowProvider: WindowProvider, FocusedWindowProvider {
    private enum AXMissReason: String {
        case missingAXWindowsAttribute = "missing-ax"
        case emptyAXWindowsArray = "empty-ax"
        case allAXWindowsFilteredOut = "filtered-ax"
        case axTimeout = "ax-timeout"
    }

    private var config: TabConfig = .default
    // Apps that timed out in the latest scan without yielding a window.
    private var unresponsivePIDs = Set<pid_t>()

    func updateConfig(_ config: TabConfig) {
        self.config = config
    }

    func currentSnapshot() async throws -> [WindowSnapshot] {
        unresponsivePIDs.removeAll(keepingCapacity: true)
        let cgEvidenceByPID = CGWindowPresence.collectWindowEvidenceByPID()
        var snapshots: [WindowSnapshot] = []

        for app in NSWorkspace.shared.runningApplications where shouldConsider(app: app) {
            snapshots.append(contentsOf: snapshotsForApp(app, cgEvidenceByPID: cgEvidenceByPID))
        }

        return snapshots
    }

    func focusedWindowID() async -> UInt32? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return nil }
        // None of its windows are in the snapshot, so asking could only cost another timeout.
        guard !unresponsivePIDs.contains(frontmost.processIdentifier) else { return nil }
        let appElement = AXUIElementCreateApplication(frontmost.processIdentifier)
        appElement.tabLimitMessagingTimeout()
        guard let focusedRaw = appElement.tabCopyAttribute(kAXFocusedWindowAttribute as String) else { return nil }
        let focusedElement = focusedRaw as! AXUIElement
        focusedElement.tabLimitMessagingTimeout()
        return focusedElement.tabWindowID()
    }

    private func snapshotsForApp(
        _ app: NSRunningApplication,
        cgEvidenceByPID: [pid_t: CGWindowEvidence]
    ) -> [WindowSnapshot] {
        let cgEvidence = cgEvidenceByPID[app.processIdentifier] ?? .none
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        appElement.tabLimitMessagingTimeout()

        var missReason = AXMissReason.missingAXWindowsAttribute
        var seenWindowIDs = Set<UInt32>()
        var snapshots: [WindowSnapshot] = []

        func collect(_ window: AXUIElement) throws {
            missReason = .allAXWindowsFilteredOut
            window.tabLimitMessagingTimeout()
            guard let windowId = try window.tabWindowIDOrTimeout(), seenWindowIDs.insert(windowId).inserted else { return }
            guard let snapshot = try makeSnapshot(from: window, windowId: windowId, app: app) else { return }
            snapshots.append(snapshot)
        }

        do {
            if let listed = try appElement.tabCopyAttributeOrTimeout(kAXWindowsAttribute as String) as? [AnyObject] {
                missReason = .emptyAXWindowsArray
                for window in listed { try collect(window as! AXUIElement) }
            }
            for key in AXUIElement.tabSpaceIndependentWindowKeys {
                if let window = try appElement.tabCopyAttributeOrTimeout(key) { try collect(window as! AXUIElement) }
            }
        } catch {
            // Launching or hung app: every further call would block the HUD for another full timeout.
            missReason = .axTimeout
            if snapshots.isEmpty { unresponsivePIDs.insert(app.processIdentifier) }
        }

        return snapshots.isEmpty
            ? fallbackSnapshotsForAXMiss(app: app, reason: missReason, cgEvidence: cgEvidence)
            : snapshots
    }

    private func fallbackSnapshotsForAXMiss(
        app: NSRunningApplication,
        reason: AXMissReason,
        cgEvidence: CGWindowEvidence
    ) -> [WindowSnapshot] {
        let fallbackKind = AXWindowFallbackClassifier.fallbackKind(
            bundleId: app.bundleIdentifier,
            showEmptyApps: config.visibility.showEmptyApps,
            cgEvidence: cgEvidence
        )

        switch fallbackKind {
            case .none:
                return []
            case .activationFallback:
                Logger.debug(
                    .windows,
                    "ax-miss reason=\(reason.rawValue) pid=\(app.processIdentifier) cg-evidence=\(cgEvidence) -> activation-fallback"
                )
                guard let snapshot = makeSyntheticAppSnapshot(app: app, isWindowlessApp: false) else { return [] }
                return [snapshot]
            case .confirmedWindowless:
                Logger.debug(
                    .windows,
                    "ax-miss reason=\(reason.rawValue) pid=\(app.processIdentifier) cg-evidence=\(cgEvidence) -> confirmed-windowless"
                )
                guard let snapshot = makeSyntheticAppSnapshot(app: app, isWindowlessApp: true) else { return [] }
                return [snapshot]
        }
    }

    private func makeSyntheticAppSnapshot(app: NSRunningApplication, isWindowlessApp: Bool) -> WindowSnapshot? {
        guard app.activationPolicy == .regular else { return nil }
        guard !app.isTerminated else { return nil }

        return WindowSnapshot(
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

    private func makeSnapshot(
        from window: AXUIElement,
        windowId: UInt32,
        app: NSRunningApplication
    ) throws -> WindowSnapshot? {
        let role = (try window.tabCopyAttributeOrTimeout(kAXRoleAttribute as String) as? String) ?? ""
        guard role == (kAXWindowRole as String) else { return nil }

        let isFullscreen = (try window.tabCopyAttributeOrTimeout("AXFullScreen") as? Bool) ?? false
        let isMinimized = (try window.tabCopyAttributeOrTimeout(kAXMinimizedAttribute as String) as? Bool) ?? false
        let subrole = (try window.tabCopyAttributeOrTimeout(kAXSubroleAttribute as String) as? String) ?? ""
        guard AXWindowEligibility.acceptsSubrole(subrole, isFullscreen: isFullscreen, isMinimized: isMinimized) else {
            return nil
        }
        if subrole != (kAXStandardWindowSubrole as String) && isFullscreen {
            Logger.debug(.windows, "fullscreen-nonstandard-subrole accepted pid=\(app.processIdentifier) window=\(windowId)")
        }

        guard let position = try pointAttribute(window, key: kAXPositionAttribute as String) else { return nil }
        guard let size = try sizeAttribute(window, key: kAXSizeAttribute as String) else { return nil }
        if size.width <= 1 || size.height <= 1 { return nil }

        let frame = CGRect(origin: position, size: size)
        let title = try window.tabCopyAttributeOrTimeout(kAXTitleAttribute as String) as? String

        return WindowSnapshot(
            windowId: windowId,
            pid: app.processIdentifier,
            bundleId: app.bundleIdentifier,
            appName: app.localizedName,
            frame: frame,
            isMinimized: isMinimized,
            appIsHidden: app.isHidden,
            isFullscreen: isFullscreen,
            title: title
        )
    }

    private func pointAttribute(_ element: AXUIElement, key: String) throws -> CGPoint? {
        guard let raw = try element.tabCopyAttributeOrTimeout(key) else { return nil }
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        guard AXValueGetType(value) == .cgPoint else { return nil }
        var point: CGPoint = .zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    private func sizeAttribute(_ element: AXUIElement, key: String) throws -> CGSize? {
        guard let raw = try element.tabCopyAttributeOrTimeout(key) else { return nil }
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        guard AXValueGetType(value) == .cgSize else { return nil }
        var size: CGSize = .zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    private func shouldConsider(app: NSRunningApplication) -> Bool {
        guard app.activationPolicy == .regular else { return false }
        guard app.processIdentifier != getpid() else { return false }
        return !app.isTerminated
    }
}
