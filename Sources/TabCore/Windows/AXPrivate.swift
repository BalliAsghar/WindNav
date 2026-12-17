import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ identifier: UnsafeMutablePointer<CGWindowID>) -> AXError

extension AXUIElement {
    func tabWindowID() -> UInt32? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(self, &id) == .success ? UInt32(id) : nil
    }

    func tabCopyAttribute(_ key: String) -> AnyObject? {
        var raw: AnyObject?
        return AXUIElementCopyAttributeValue(self, key as CFString, &raw) == .success ? raw : nil
    }

    func tabSetAttribute(_ key: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, key as CFString, value) == .success
    }

    // kAXWindows hides windows on other Spaces (incl. native fullscreen); main/focused window attributes are not Space-filtered.
    func tabSpaceIndependentWindows() -> [AXUIElement] {
        [kAXMainWindowAttribute, kAXFocusedWindowAttribute].compactMap { key in
            tabCopyAttribute(key as String).map { $0 as! AXUIElement }
        }
    }

    func tabWindowElement(windowId: UInt32) -> AXUIElement? {
        let listed = (tabCopyAttribute(kAXWindowsAttribute as String) as? [AnyObject] ?? []).map { $0 as! AXUIElement }
        return (listed + tabSpaceIndependentWindows()).first { $0.tabWindowID() == windowId }
    }
}

enum AXPermission {
    @MainActor
    static func ensureTrusted(prompt: Bool = true) -> Bool {
        let options: [String: Bool] = ["AXTrustedCheckOptionPrompt": prompt]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}
