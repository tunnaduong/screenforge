@testable import RDClient
import RDConnection
import RDInput
import XCTest

final class ShortcutPolicyTests: XCTestCase {
    func testAppShortcutsStayLocalByDefault() {
        let policy = KeyboardShortcutPolicy()
        XCTAssertTrue(policy.handlesLocally(usage: 0x14, modifiers: .command)) // ⌘Q
        XCTAssertTrue(policy.handlesLocally(usage: 0x1A, modifiers: [.command, .capsLock])) // ⌘W, caps ignored
        XCTAssertFalse(policy.handlesLocally(usage: 0x06, modifiers: .command)) // ⌘C goes remote
        XCTAssertFalse(policy.handlesLocally(usage: 0x14, modifiers: [.command, .shift])) // ⇧⌘Q goes remote
    }

    func testForwardingSettingSendsAppShortcutsButNotSessionControls() {
        let policy = KeyboardShortcutPolicy(forwardAppShortcuts: true)
        XCTAssertFalse(policy.handlesLocally(usage: 0x14, modifiers: .command))
        XCTAssertTrue(policy.handlesLocally(usage: 0x09, modifiers: [.command, .control])) // ⌃⌘F full screen
    }

    func testMacKeyMapIsBijective() {
        let pairs = MacKeyMap.allPairs
        XCTAssertEqual(Set(pairs.map(\.mac)).count, pairs.count)
        XCTAssertEqual(Set(pairs.map(\.hid)).count, pairs.count)
        for p in pairs {
            XCTAssertEqual(MacKeyMap.hidUsage(forMacKeyCode: p.mac), p.hid)
            XCTAssertEqual(MacKeyMap.macKeyCode(forHIDUsage: p.hid), p.mac)
        }
        XCTAssertEqual(MacKeyMap.hidUsage(forMacKeyCode: 0x00), 0x04) // A
        XCTAssertEqual(MacKeyMap.hidUsage(forMacKeyCode: 0x37), HIDUsage.leftCommand)
    }

    func testTypedCharactersMapToKeysForCommandShortcuts() {
        // ⌘V from the software keyboard: "v" must become the V key, not text.
        XCTAssertEqual(CharacterKeyMap.usage(for: "v")?.usage, 0x19)
        XCTAssertEqual(CharacterKeyMap.usage(for: "v")?.shift, false)
        XCTAssertEqual(CharacterKeyMap.usage(for: "V")?.usage, 0x19)
        XCTAssertEqual(CharacterKeyMap.usage(for: "V")?.shift, true)
        XCTAssertEqual(CharacterKeyMap.usage(for: "1")?.usage, 0x1E)
        XCTAssertEqual(CharacterKeyMap.usage(for: "0")?.usage, 0x27)
        XCTAssertEqual(CharacterKeyMap.usage(for: "-")?.usage, 0x2D)
        XCTAssertNil(CharacterKeyMap.usage(for: "ệ")) // Vietnamese letters have no direct key
    }
}

@MainActor
final class ConnectionLibraryTests: XCTestCase {
    func testPasswordGoesToCredentialStoreNotStorage() throws {
        let storage = MemoryConnectionStorage()
        let store = MemoryCredentialStore()
        let library = ConnectionLibrary(storage: storage, credentials: store)
        let url = try ConnectionURL.parse("vnc://alice@100.64.1.2")
        let saved = library.save(SavedConnection(name: "Mac", url: url), password: "hunter2")

        let ref = try XCTUnwrap(saved.credential)
        XCTAssertEqual(try store.password(for: ref), "hunter2")
        let persisted = String(decoding: try JSONEncoder().encode(try storage.load()), as: UTF8.self)
        XCTAssertFalse(persisted.contains("hunter2"))
        XCTAssertEqual(library.storedCredentials(for: saved), ConnectionCredentials(username: "alice", password: "hunter2"))

        library.remove(id: saved.id)
        XCTAssertNil(try store.password(for: ref))
        XCTAssertTrue(library.connections.isEmpty)
    }

    func testRecentOrdering() throws {
        let library = ConnectionLibrary(storage: MemoryConnectionStorage(), credentials: MemoryCredentialStore())
        let a = library.save(SavedConnection(name: "A", url: try ConnectionURL.parse("a")))
        let b = library.save(SavedConnection(name: "B", url: try ConnectionURL.parse("b")))
        library.markConnected(id: a.id)
        library.markConnected(id: b.id)
        XCTAssertEqual(library.recent.map(\.name), ["B", "A"])
        XCTAssertEqual(library.connection(matching: try ConnectionURL.parse("vnc://A"))?.name, "A")
    }

    func testUnsupportedProtocolsFailClearly() throws {
        final class NullSink: FrameSink, @unchecked Sendable {
            func present(_: CVPixelBuffer, frameID _: UInt64) {}
        }
        XCTAssertThrowsError(try ConnectionFactory.make(url: try ConnectionURL.parse("rdp://pc"), credentials: .init(), sink: NullSink())) {
            XCTAssertEqual($0 as? ConnectionError, .unsupportedProtocol(.rdp))
        }
    }
}

import CoreVideo
