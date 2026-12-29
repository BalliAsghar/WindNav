import AppKit
import Foundation

// Filtering NSWorkspace.runningApplications costs ~15 ms after idle, so the regular apps are tracked instead.
@MainActor
final class RegularAppList {
    private struct Tracked {
        // Kept alive here: the workspace frees its instances while they are still observed.
        let app: NSRunningApplication
        let policyObservation: NSKeyValueObservation
    }

    private(set) var apps: [NSRunningApplication] = []
    private var trackedByPID: [pid_t: Tracked] = [:]
    private var listObservation: NSKeyValueObservation?

    init(workspace: NSWorkspace = .shared) {
        workspace.runningApplications.forEach(track)
        listObservation = workspace.observe(\.runningApplications, options: [.new, .old]) { [weak self] _, change in
            let removed = change.oldValue ?? []
            let inserted = change.newValue ?? []
            MainActor.assumeIsolated {
                removed.forEach { self?.untrack($0.processIdentifier) }
                inserted.forEach { self?.track($0) }
            }
        }
    }

    private func track(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != getpid(), trackedByPID[pid] == nil else { return }
        // A launching app is often not regular yet; the observation adds it once it is.
        let observation = app.observe(\.activationPolicy) { [weak self] app, _ in
            MainActor.assumeIsolated { self?.updateListing(of: app) }
        }
        trackedByPID[pid] = Tracked(app: app, policyObservation: observation)
        updateListing(of: app)
    }

    private func untrack(_ pid: pid_t) {
        trackedByPID[pid] = nil
        apps.removeAll { $0.processIdentifier == pid }
    }

    private func updateListing(of app: NSRunningApplication) {
        let index = apps.firstIndex { $0.processIdentifier == app.processIdentifier }
        if app.activationPolicy == .regular {
            if index == nil { apps.append(app) }
        } else if let index {
            apps.remove(at: index)
        }
    }
}
