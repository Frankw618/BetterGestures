import Carbon.HIToolbox
import Testing
@testable import BetterGestures

@MainActor
struct ApplicationHotKeysTests {
    @Test func applicationBindingsMatchMultitouch() throws {
        let bindings = ApplicationHotKeys().bindings
        #expect(bindings.count == 2)
        let chat = try #require(bindings.first { $0.bundleID == "com.openai.codex" })
        let terminal = try #require(bindings.first { $0.bundleID == "com.apple.Terminal" })
        #expect(chat.id != terminal.id)
        #expect(chat.keyCode == UInt32(kVK_Space))
        #expect(terminal.keyCode == UInt32(kVK_Space))
        #expect(chat.modifiers == UInt32(optionKey | shiftKey))
        #expect(terminal.modifiers == UInt32(controlKey | shiftKey))
        #expect(chat.keys == "⌥⇧Space")
        #expect(terminal.keys == "⌃⇧Space")
    }

    @Test func registrationAndRetryCannotShowActiveAlongsideAnError() throws {
        var binding = ApplicationHotKeys().bindings[0]
        // A copied binding only. This opaque identifier never reaches Carbon.
        let token = try #require(EventHotKeyRef(bitPattern: 42))
        #expect(!binding.isRegistered && binding.registrationError == nil)
        binding.record(noErr, reference: token)
        #expect(binding.isRegistered && binding.registrationError == nil)
        binding.record(OSStatus(eventHotKeyExistsErr), reference: nil)
        #expect(!binding.isRegistered && binding.registrationError == "Shortcut already in use")
        binding.record(noErr, reference: nil)
        #expect(!binding.isRegistered && binding.registrationError != nil)
        binding.record(noErr, reference: token)
        #expect(binding.isRegistered && binding.registrationError == nil)
    }

    @Test func eachShortcutFiresOnceUntilItsOwnRelease() throws {
        let hotKeys = ApplicationHotKeys()
        let chat = try #require(hotKeys.bindings.first { $0.appName == "ChatGPT" }).id
        let terminal = try #require(hotKeys.bindings.first { $0.appName == "Terminal" }).id
        let down = UInt32(kEventHotKeyPressed)
        let up = UInt32(kEventHotKeyReleased)

        #expect(hotKeys.shouldOpen(id: chat, eventKind: down))
        #expect(!hotKeys.shouldOpen(id: chat, eventKind: down))
        #expect(hotKeys.shouldOpen(id: terminal, eventKind: down))
        #expect(!hotKeys.shouldOpen(id: chat, eventKind: up))
        #expect(!hotKeys.shouldOpen(id: terminal, eventKind: down))
        #expect(hotKeys.shouldOpen(id: chat, eventKind: down))
        #expect(!hotKeys.shouldOpen(id: terminal, eventKind: up))
        #expect(hotKeys.shouldOpen(id: terminal, eventKind: down))
    }

    @Test(arguments: [false, true])
    func lateLaunchCompletionCannotReplaceNewerStatus(earlierFailed: Bool) async {
        let hotKeys = ApplicationHotKeys()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let first = hotKeys.open(hotKeys.bindings[0]) { _ in
            for await _ in gate { break }
            return earlierFailed ? "first failed" : nil
        }
        let second = hotKeys.open(hotKeys.bindings[1]) { _ in earlierFailed ? nil : "second failed" }
        await second.value
        release.finish()
        await first.value
        #expect(hotKeys.launchError == (earlierFailed ? nil : "second failed"))
    }
}
