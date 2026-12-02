import AppKit
import Carbon
import Testing
@testable import ClipFlowCore

@Suite @MainActor
struct RepeatPasteKeyTests {
    @Test func onlyPlainCommandVMatchesEvenWithCapsLockOn() throws {
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true))
        key.flags = .maskCommand
        #expect(RepeatPasteKey.isUnmodifiedPaste(key))
        key.flags.insert(.maskAlphaShift)
        #expect(RepeatPasteKey.isUnmodifiedPaste(key))
        for extra: CGEventFlags in [.maskShift, .maskAlternate, .maskControl, .maskSecondaryFn] {
            key.flags = [.maskCommand, extra]
            #expect(!RepeatPasteKey.isUnmodifiedPaste(key))
        }
        key.flags = []
        #expect(!RepeatPasteKey.isUnmodifiedPaste(key))
        key.flags = .maskCommand
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(!RepeatPasteKey.isUnmodifiedPaste(key))
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        key.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_ANSI_A))
        #expect(!RepeatPasteKey.isUnmodifiedPaste(key))
    }

    @Test func processPostedEventsCannotTriggerRecovery() throws {
        for state: CGEventSourceStateID in [.privateState, .combinedSessionState, .hidSystemState] {
            let source = try #require(CGEventSource(stateID: state))
            let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true))
            #expect(!RepeatPasteKey.isSystemKeyboardSource(event))
        }
    }

    @Test func expiredOrAbsentTargetsDoNotInstallAnEventFilter() {
        let key = RepeatPasteKey()
        #expect(!key.arm(targetPID: getpid(), until: 0, onPaste: { Issue.record("Expired recovery") }))
        #expect(!key.arm(targetPID: -1, until: ProcessInfo.processInfo.systemUptime + 1, onPaste: { Issue.record("Invalid target") }))
        key.disarm()
        #expect(key.armedTargetPID == nil)
    }
}
