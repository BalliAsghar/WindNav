import ApplicationServices
import Foundation

@MainActor
protocol WindowClosePerformer: AnyObject {
    func close(windowId: UInt32, pid: pid_t) -> Bool
}

@MainActor
final class AXWindowClosePerformer: WindowClosePerformer {
    func close(windowId: UInt32, pid: pid_t) -> Bool {
        guard !SyntheticWindowID.matches(windowId: windowId, pid: pid) else { return false }
        guard let window = AXUIElementCreateApplication(pid).tabWindowElement(windowId: windowId) else { return false }

        if AXUIElementPerformAction(window, "AXClose" as CFString) == .success {
            return true
        }

        guard
            let closeButtonRaw = window.tabCopyAttribute(kAXCloseButtonAttribute as String),
            CFGetTypeID(closeButtonRaw) == AXUIElementGetTypeID()
        else {
            return false
        }

        let closeButton = closeButtonRaw as! AXUIElement
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
    }
}
