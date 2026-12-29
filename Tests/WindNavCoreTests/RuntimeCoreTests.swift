@testable import WindNavCore
import AppKit
import Carbon
import XCTest

@MainActor
final class RuntimeCoreTests: XCTestCase {
    func testCycleCommandRouting() {
        XCTAssertEqual(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_Tab), flags: [.command]),
            .move(.right)
        )
        XCTAssertEqual(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_Escape), flags: []),
            .cancel
        )
        XCTAssertEqual(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_LeftArrow), flags: [.command]),
            .move(.left)
        )
        XCTAssertEqual(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_RightArrow), flags: [.command]),
            .move(.right)
        )
        XCTAssertEqual(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_ANSI_Q), flags: [.command]),
            .quitSelectedApp
        )
        XCTAssertEqual(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_ANSI_W), flags: [.command]),
            .closeSelectedWindow
        )
        XCTAssertNil(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_RightArrow), flags: [])
        )
        XCTAssertNil(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_Tab), flags: [])
        )
        XCTAssertNil(
            WindNavRuntime.cycleCommand(keyCode: UInt16(kVK_Tab), flags: [.command, .shift])
        )
    }

    func testDirectionalMutationRouting() {
        XCTAssertEqual(
            WindNavRuntime.directionalMutationCommand(keyCode: UInt16(kVK_ANSI_Q), flags: [.command]),
            .quitSelectedApp
        )
        XCTAssertEqual(
            WindNavRuntime.directionalMutationCommand(keyCode: UInt16(kVK_ANSI_W), flags: [.command]),
            .closeSelectedWindow
        )
        XCTAssertNil(
            WindNavRuntime.directionalMutationCommand(keyCode: UInt16(kVK_ANSI_W), flags: [])
        )
        XCTAssertNil(
            WindNavRuntime.directionalMutationCommand(keyCode: UInt16(kVK_Escape), flags: [.command])
        )
    }

    func testRuntimeCanInitializeAndStop() {
        let runtime = WindNavRuntime(configURL: nil)
        runtime.stop()
    }

    func testAdvancedInputRequiresAccessibilityOnly() {
        XCTAssertTrue(WindNavRuntime.shouldEnableAdvancedInput(accessibilityGranted: true))
        XCTAssertFalse(WindNavRuntime.shouldEnableAdvancedInput(accessibilityGranted: false))
    }
}
