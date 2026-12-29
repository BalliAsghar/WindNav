import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ identifier: UnsafeMutablePointer<CGWindowID>) -> AXError

struct AXTimeoutError: Error {}

extension AXUIElement {
    // Applies to this element only; windows obtained from an app element need their own call.
    func limitMessagingTimeout() {
        AXUIElementSetMessagingTimeout(self, 0.1)
    }

    // One round trip for all keys. Values are in key order; a missing one is an AXValue error or null.
    func copyAttributesOrTimeout(_ keys: [String]) throws -> [AnyObject] {
        var raw: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(self, keys as CFArray, AXCopyMultipleAttributeOptions(), &raw)
        if result == .cannotComplete { throw AXTimeoutError() }
        return result == .success ? raw as? [AnyObject] ?? [] : []
    }

    static func from(_ value: AnyObject) -> AXUIElement? {
        CFGetTypeID(value) == AXUIElementGetTypeID() ? (value as! AXUIElement) : nil
    }

    static func read<T: BitwiseCopyable>(_ value: AnyObject, _ type: AXValueType, into result: inout T) -> Bool {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        let axValue = value as! AXValue
        return AXValueGetType(axValue) == type && AXValueGetValue(axValue, type, &result)
    }

    func windowIDOrTimeout() throws -> UInt32? {
        var id: CGWindowID = 0
        let result = _AXUIElementGetWindow(self, &id)
        if result == .cannotComplete { throw AXTimeoutError() }
        return result == .success ? UInt32(id) : nil
    }

    func windowID() -> UInt32? {
        try? windowIDOrTimeout()
    }

    func copyAttribute(_ key: String) -> AnyObject? {
        var raw: AnyObject?
        return AXUIElementCopyAttributeValue(self, key as CFString, &raw) == .success ? raw : nil
    }

    func setAttribute(_ key: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, key as CFString, value) == .success
    }

    // kAXWindows hides windows on other Spaces (incl. native fullscreen); main/focused window attributes are not Space-filtered.
    func spaceIndependentWindows() -> [AXUIElement] {
        [kAXMainWindowAttribute as String, kAXFocusedWindowAttribute as String].compactMap { key in
            copyAttribute(key).map { $0 as! AXUIElement }
        }
    }

    func windowElement(windowId: UInt32) -> AXUIElement? {
        let listed = (copyAttribute(kAXWindowsAttribute as String) as? [AnyObject] ?? []).map { $0 as! AXUIElement }
        return (listed + spaceIndependentWindows()).first { $0.windowID() == windowId }
    }
}

enum AXPermission {
    @MainActor
    static func ensureTrusted(prompt: Bool = true) -> Bool {
        let options: [String: Bool] = ["AXTrustedCheckOptionPrompt": prompt]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}
