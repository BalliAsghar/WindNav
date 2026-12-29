import Foundation

@MainActor
final class CatalogWindowProvider: WindowProvider, FocusedWindowProvider {
    private let source: AXWindowProvider
    private let catalog = WindowCatalog()

    init(source: AXWindowProvider) {
        self.source = source
    }

    func updateConfig(_ config: WindNavConfig) {
        source.updateConfig(config)
    }

    func currentSnapshot() async throws -> [WindowSnapshot] {
        let rawSnapshots = try await source.currentSnapshot()
        return catalog.reconcile(rawSnapshots: rawSnapshots)
    }

    func focusedWindowID() async -> UInt32? {
        await source.focusedWindowID()
    }
}
