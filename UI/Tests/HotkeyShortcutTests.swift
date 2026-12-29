import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Retrace

final class HotkeyShortcutTests: XCTestCase {
    private let both: NSEvent.ModifierFlags = [.command, .shift]

    func testLettingGoOfTheKeyEndsALongHold() {
        var hold = HotkeyHold(requiredModifiers: both)
        hold.press(at: 10)
        XCTAssertTrue(hold.isActive)
        XCTAssertTrue(hold.keyReleased(at: 11, modifiers: both, modifiersAreWatched: true))
        XCTAssertFalse(hold.isActive)
    }

    func testAQuickTapKeepsTheHoldUntilAModifierIsLetGo() {
        var hold = HotkeyHold(requiredModifiers: both)
        hold.press(at: 10)
        XCTAssertFalse(hold.keyReleased(at: 10.2, modifiers: both, modifiersAreWatched: true))
        XCTAssertTrue(hold.isActive)
        XCTAssertFalse(hold.modifiersChanged(to: [.command, .shift, .option]))
        XCTAssertTrue(hold.modifiersChanged(to: .command))
        XCTAssertFalse(hold.isActive)
    }

    func testLettingGoOfAModifierFirstEndsTheHoldOnce() {
        var hold = HotkeyHold(requiredModifiers: both)
        hold.press(at: 10)
        XCTAssertTrue(hold.modifiersChanged(to: .shift))
        XCTAssertFalse(hold.keyReleased(at: 11, modifiers: [], modifiersAreWatched: true))
        XCTAssertFalse(hold.modifiersChanged(to: []))
    }

    func testAQuickTapEndsTheHoldWhenNothingElseCould() {
        var unwatched = HotkeyHold(requiredModifiers: both)
        unwatched.press(at: 10)
        XCTAssertTrue(unwatched.keyReleased(at: 10.2, modifiers: both, modifiersAreWatched: false))
        // A stalled Mac can deliver the release after the modifiers are already up.
        var late = HotkeyHold(requiredModifiers: both)
        late.press(at: 10)
        XCTAssertTrue(late.keyReleased(at: 10.2, modifiers: [], modifiersAreWatched: true))
    }

    func testAShortcutUsesTheKeyThatTypesItOnTheCurrentLayout() {
        let dvorak: [UInt16: String] = [4: "D", 2: "E", 18: "1", 83: "1", 49: "Space"]
        func codes(_ key: String) -> [UInt16] { HotkeyMapping.keyCodes(for: key, nameOf: { dvorak[$0] ?? "Key\($0)" }) }
        XCTAssertEqual(codes("D"), [4])
        XCTAssertEqual(codes("space"), [49])
        XCTAssertEqual(codes("1"), [18, 83])
        XCTAssertEqual(codes("Ø"), [])
    }

    func testOnlyShortcutModifiersAreRegistered() {
        XCTAssertEqual(HotkeyMapping.carbonModifiers([.command, .shift, .capsLock]), UInt32(cmdKey | shiftKey))
        XCTAssertEqual(HotkeyMapping.carbonModifiers([.option, .control]), UInt32(optionKey | controlKey))
        XCTAssertEqual(HotkeyMapping.carbonModifiers([]), 0)
    }
}
