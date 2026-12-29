import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ identifier: UnsafeMutablePointer<CGWindowID>) -> AXError

struct AXTimeoutError: Error {}

extension AXUIElement {
    static let tabSpaceIndependentWindowKeys = [kAXMainWindowAttribute as String, kAXFocusedWindowAttribute as String]

    // Applies to this element only; windows obtained from an app element need their own call.
    func tabLimitMessagingTimeout() {
        AXUIElementSetMessagingTimeout(self, 0.1)
    }

    func tabCopyAttributeOrTimeout(_ key: String) throws -> AnyObject? {
        var raw: AnyObject?
        let result = AXUIElementCopyAttributeValue(self, key as CFString, &raw)
        if result == .cannotComplete { throw AXTimeoutError() }
        return result == .success ? raw : nil
    }

    func tabWindowIDOrTimeout() throws -> UInt32? {
        var id: CGWindowID = 0
        let result = _AXUIElementGetWindow(self, &id)
        if result == .cannotComplete { throw AXTimeoutError() }
        return result == .success ? UInt32(id) : nil
    }

    func tabWindowID() -> UInt32? {
        try? tabWindowIDOrTimeout()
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
        Self.tabSpaceIndependentWindowKeys.compactMap { key in
            tabCopyAttribute(key).map { $0 as! AXUIElement }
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
