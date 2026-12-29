import ApplicationServices
import Foundation

struct AXAppScan: Sendable {
    enum MissReason: String, Sendable {
        case missingAXWindowsAttribute = "missing-ax"
        case emptyAXWindowsArray = "empty-ax"
        case allAXWindowsFilteredOut = "filtered-ax"
        case axTimeout = "ax-timeout"
    }

    struct Window: Sendable {
        let windowId: UInt32
        let frame: CGRect
        let isMinimized: Bool
        let isFullscreen: Bool
        let title: String?
    }

    private(set) var windows: [Window] = []
    private(set) var focusedWindowID: UInt32?
    private(set) var missReason = MissReason.missingAXWindowsAttribute

    // Blocks until every app answered or timed out; one hung app costs one timeout, not one per app.
    static func scan(pids: [pid_t]) -> [AXAppScan] {
        [AXAppScan](unsafeUninitializedCapacity: pids.count) { buffer, initializedCount in
            nonisolated(unsafe) let base = buffer.baseAddress
            DispatchQueue.concurrentPerform(iterations: pids.count) { index in
                (base! + index).initialize(to: AXAppScan(pid: pids[index]))
            }
            initializedCount = pids.count
        }
    }

    private init(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        app.limitMessagingTimeout()
        do {
            let values = try app.copyAttributesOrTimeout(
                [kAXWindowsAttribute, kAXMainWindowAttribute, kAXFocusedWindowAttribute]
            )
            guard values.count == 3 else { return }
            let listed = values[0] as? [AnyObject]
            if let listed { missReason = listed.isEmpty ? .emptyAXWindowsArray : .allAXWindowsFilteredOut }

            // kAXWindows hides windows on other Spaces; the main and focused windows are not Space-filtered.
            let focused = AXUIElement.from(values[2])
            let candidates = (listed ?? []).compactMap(AXUIElement.from)
                + [AXUIElement.from(values[1]), focused].compactMap { $0 }
            var seenElements = Set<AXUIElement>()
            var seenWindowIDs = Set<UInt32>()
            for element in candidates where seenElements.insert(element).inserted {
                missReason = .allAXWindowsFilteredOut
                element.limitMessagingTimeout()
                guard let windowId = try element.windowIDOrTimeout() else { continue }
                if element == focused { focusedWindowID = windowId }
                guard seenWindowIDs.insert(windowId).inserted else { continue }
                if let window = try Self.window(from: element, windowId: windowId) { windows.append(window) }
            }
        } catch {
            // Launching or hung app: every further call would block the HUD for another full timeout.
            missReason = .axTimeout
        }
    }

    private static func window(from element: AXUIElement, windowId: UInt32) throws -> Window? {
        let values = try element.copyAttributesOrTimeout([
            kAXRoleAttribute, kAXSubroleAttribute, "AXFullScreen", kAXMinimizedAttribute,
            kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute,
        ])
        guard values.count == 7, values[0] as? String == kAXWindowRole else { return nil }

        let isFullscreen = values[2] as? Bool ?? false
        let isMinimized = values[3] as? Bool ?? false
        guard AXWindowEligibility.acceptsSubrole(
            values[1] as? String ?? "",
            isFullscreen: isFullscreen,
            isMinimized: isMinimized
        ) else { return nil }

        var frame = CGRect.zero
        guard AXUIElement.read(values[4], .cgPoint, into: &frame.origin),
              AXUIElement.read(values[5], .cgSize, into: &frame.size),
              frame.width > 1, frame.height > 1
        else { return nil }

        return Window(
            windowId: windowId,
            frame: frame,
            isMinimized: isMinimized,
            isFullscreen: isFullscreen,
            title: values[6] as? String
        )
    }
}
