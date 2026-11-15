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
}
