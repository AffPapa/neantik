import Foundation
import Testing
@testable import NeAntik

struct WebKitPresenterChannelTests {
    @Test func knownPageStatusesFollowManagerLanguageWithoutChangingUnknownText() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let en = try #require(Bundle(path: root.appendingPathComponent("Resources/en.lproj").path))
        let ru = try #require(Bundle(path: root.appendingPathComponent("Resources/ru.lproj").path))
        for key in WebKitPresenterChannel.localizedStatusKeys {
            let english = en.localizedString(forKey: key, value: key, table: nil)
            #expect(english != key)
            #expect(WebKitPresenterChannel.localizedStatus(key, target: en, english: en) == english)
            #expect(WebKitPresenterChannel.localizedStatus(english, target: ru, english: en) == key)
        }
        let unknown = "unrecognized page status: private.example"
        let key = try #require(WebKitPresenterChannel.localizedStatusKeys.first)
        let english = en.localizedString(forKey: key, value: key, table: nil)
        #expect(WebKitPresenterChannel.localizedStatus(key + "\n" + unknown, target: en, english: en) == english + "\n" + unknown)
        let ambiguous = String(repeating: "x", count: 475) + "\n" + String(WebKitPresenterChannel.localizedStatusKeys[11].prefix(16))
        #expect(WebKitPresenterChannel.localizedStatus(ambiguous, target: en, english: en) == ambiguous)
        #expect(WebKitPresenterChannel.encodedStatus(unknown, english: en) == unknown)
        for malformed in ["neantik-status-v1:", "neantik-status-v1:99", "neantik-status-v1:0,00", "neantik-status-v1:0,8,8"] {
            #expect(WebKitPresenterChannel.localizedStatus(malformed, target: en, english: en) == malformed)
        }
        // Exercise each host combination through the versioned status encoding.
        let keys = WebKitPresenterChannel.localizedStatusKeys
        for base in keys.prefix(8) {
            for notice in [String?](arrayLiteral: nil, keys[8], keys[9], keys[10]) {
                for checkpoint in [String?](arrayLiteral: nil, keys[11], keys[12]) {
                    let values = [base] + [notice, checkpoint].compactMap { $0 }
                    for source in [ru, en] {
                        let sent = values.map { source.localizedString(forKey: $0, value: $0, table: nil) }.joined(separator: "\n")
                        let encoded = WebKitPresenterChannel.encodedStatus(sent, english: en)
                        #expect(encoded.utf8.count < 508)
                        for target in [ru, en] {
                            let expected = values.map { target.localizedString(forKey: $0, value: $0, table: nil) }.joined(separator: "\n")
                            #expect(WebKitPresenterChannel.localizedStatus(encoded, target: target, english: en) == expected)
                        }
                    }
                }
            }
        }
    }
    @Test func wheelBurstPreservesDirectionPositionAndGestureBoundaries() {
        typealias Wheel = WebKitPresenterChannel.Wheel
        func wheel(_ deltaY: Double, x: Double = 0.5, phase: Wheel.Phase = .changed,
                   momentum: Wheel.Phase = .none) -> Wheel {
            Wheel(x: x, y: 0.6, deltaX: 0, deltaY: deltaY, precise: true, phase: phase,
                  momentum: momentum, inverted: true)
        }
        #expect(wheel(2).coalescing(wheel(3)) == wheel(5))
        #expect(wheel(2).coalescing(wheel(-3)) == nil)
        #expect(wheel(2).coalescing(wheel(3, x: 0.4)) == nil)
        #expect(wheel(2).coalescing(wheel(3, phase: .ended)) == nil)
        #expect(wheel(2, phase: .began).coalescing(wheel(3, phase: .began)) == nil)
        #expect(wheel(2).coalescing(wheel(3, momentum: .changed)) == nil)
        #expect(wheel(9_000).coalescing(wheel(2_000)) == nil)
    }

    @Test func staleInputDoesNotReachAnotherTabOrFocus() throws {
        let generation = UUID(), tab = UUID(), navigation = UUID()
        let initial = WebKitPresenterChannel.Target(tab: tab, navigation: navigation, focus: UUID())
        let current = WebKitPresenterChannel.Target(tab: tab, navigation: navigation, focus: UUID())
        let editor = WebKitPresenterChannel.EditTarget(editor: .init(
            token: UUID(), secure: false, selected: nil, marked: nil, caret: nil))
        var fence = WebKitPresenterChannel.Fence(generation: generation)
        let stale = WebKitPresenterChannel.Command(generation: generation, sequence: 1, target: initial,
                                                   action: .insert(text: "あ", replacing: nil), editor: editor)
        let fresh = WebKitPresenterChannel.Command(generation: generation, sequence: 2, target: current,
                                                   action: .insert(text: "い", replacing: nil), editor: editor)
        #expect(try fence.receive(stale, current: current) == false)
        #expect(try fence.receive(fresh, current: current))
        #expect(throws: WebKitPresenterChannel.Failure.invalidRecord) {
            try fence.receive(fresh, current: current)
        }
    }

    @Test func secureEditorCannotTransportCaretOrCompositionMetadata() {
        let selection = WebKitPresenterChannel.TextRange(location: 2, length: 0)
        let editor = WebKitPresenterChannel.Editor(token: UUID(), secure: true,
                                                    selected: nil, marked: nil, caret: nil)
        let generation = UUID()
        let target = WebKitPresenterChannel.Target(tab: UUID(), navigation: UUID(), focus: UUID())
        typealias Action = WebKitPresenterChannel.Action
        func command(_ action: Action, editor: WebKitPresenterChannel.EditTarget?) -> WebKitPresenterChannel.Command {
            WebKitPresenterChannel.Command(generation: generation, sequence: 1, target: target,
                                             action: action, editor: editor)
        }
        let secureTarget = WebKitPresenterChannel.EditTarget(editor: editor)
        let replacementAllowed = command(.insert(text: "synthetic", replacing: selection), editor: secureTarget).isValid
        let compositionAllowed = command(.mark(text: "字", selected: .init(location: 1, length: 0), replacing: nil),
                                         editor: secureTarget).isValid
        let undoAllowed = command(.edit(.undo), editor: secureTarget).isValid
        #expect(editor.isValid)
        #expect(!WebKitPresenterChannel.Editor(token: editor.token, secure: true,
                                                selected: selection, marked: nil, caret: nil).isValid)
        #expect(command(.insert(text: "synthetic", replacing: nil), editor: secureTarget).isValid)
        #expect(replacementAllowed == false)
        #expect(compositionAllowed == false)
        #expect(undoAllowed == false)
        #expect(command(.edit(.deleteBackward), editor: secureTarget).isValid)
        #expect(!command(.insert(text: "synthetic", replacing: nil), editor: nil).isValid)
    }

    @Test func validatesUTF16SelectionAndUntrustedCoordinates() {
        typealias Action = WebKitPresenterChannel.Action
        #expect(Action.mark(text: "😀", selected: .init(location: 2, length: 0), replacing: nil).isValid)
        #expect(!Action.mark(text: "😀", selected: .init(location: 2, length: 1), replacing: nil).isValid)
        #expect(!Action.insert(text: "x", replacing: .init(location: Int.max, length: Int.max)).isValid)
        #expect(!Action.click(x: Double.nan, y: 0.5, screenX: 2, screenY: 3).isValid)
        #expect(!Action.activity(visible: false, active: false, focused: true).isValid)
        #expect(!Action.navigate(.open("https://example.test/\n")).isValid)
        #expect(!Action.insert(text: String(repeating: "\\", count: 4_097), replacing: nil).isValid)
        #expect(!Action.insert(text: String(repeating: "\u{1}", count: 4_096), replacing: nil).isValid)
        #expect(Action.insert(text: "résumé\n水", replacing: nil).isValid)
    }

    @Test func insertionCanUseLiveCaretButKeepsExplicitReplacement() {
        typealias Channel = WebKitPresenterChannel
        let caret = Channel.TextRange(location: 4, length: 0)
        let selectedText = Channel.TextRange(location: 4, length: 2)
        let editor = Channel.Editor(token: UUID(), secure: false, selected: caret, marked: nil, caret: nil)
        let composing = Channel.Editor(token: UUID(), secure: false, selected: caret, marked: selectedText, caret: nil)
        #expect(editor.insertionReplacement(caret) == nil)
        #expect(editor.insertionReplacement(selectedText) == selectedText)
        #expect(composing.insertionReplacement(caret) == caret)
    }

    @Test func carriesInputWithoutConsumingLifecycleFrames() throws {
        let (manager, host) = try ProxyRelayPrivatePipe.anonymousSocketPair()
        let sent = startIPCPeer { try WebKitPresenterChannel.offer(to: manager.fileDescriptor, timeout: 1) }
        let receiver = try WebKitPresenterChannel.accept(from: host.fileDescriptor, timeout: 1)
        let sender = try sent()
        let target = WebKitPresenterChannel.Target(tab: UUID(), navigation: UUID(), focus: UUID())
        let command = WebKitPresenterChannel.Command(generation: UUID(), sequence: 1, target: target,
                                                      action: .navigate(.back))
        try WebKitPresenterChannel.write(command, to: sender, timeout: 1)
        let payload = Data("lifecycle".utf8)
        try ProxyRelayPrivatePipe.writeFrame(manager.fileDescriptor, data: payload, timeout: 1)
        #expect(try WebKitPresenterChannel.read(from: receiver, timeout: 1) == command)
        #expect(try ProxyRelayPrivatePipe.readFrame(host.fileDescriptor, timeout: 1) == payload)
    }

    @Test func tabTraversalCarriesDirectionWithoutEditorMetadata() throws {
        let generation = UUID()
        let target = WebKitPresenterChannel.Target(tab: UUID(), navigation: UUID(), focus: UUID())
        let editor = WebKitPresenterChannel.EditTarget(editor: .init(
            token: UUID(), secure: true, selected: nil, marked: nil, caret: nil))
        let modifiers = [(false, false), (true, false), (false, true), (true, true)]
        for (backward, option) in modifiers {
            let action = WebKitPresenterChannel.Action.tabKey(backward: backward, option: option)
            let command = WebKitPresenterChannel.Command(generation: generation, sequence: 1,
                                                          target: target, action: action)
            let unexpectedEditor = WebKitPresenterChannel.Command(generation: generation, sequence: 1,
                                                                   target: target, action: action, editor: editor)
            #expect(command.isValid)
            #expect(!unexpectedEditor.isValid)
            let decoded = try JSONDecoder().decode(WebKitPresenterChannel.Command.self,
                                                   from: JSONEncoder().encode(command))
            #expect(decoded == command)
        }
    }

    @Test func detachedAccessibilityRejectsInvalidTreeAndAction() throws {
        typealias Snapshot = WebKitPresenterChannel.AccessibilitySnapshot
        func node(_ id: String, parent: Int, role: String = "AXButton", x: Double = 20) -> Snapshot.Node {
            .init(id: id, parent: parent, role: role, label: "Synthetic", x: x, y: 20,
                  width: 120, height: 32, focusable: true, focused: false, pressable: true)
        }
        let document = UUID()
        let root = node("1", parent: -1, role: "AXWebArea")
        let button = node("2", parent: 0)
        #expect(Snapshot(document: document, nodes: [root, button]).isValid)
        let duplicate = Snapshot(document: document, nodes: [root, node("1", parent: 0)])
        let orphan = Snapshot(document: document, nodes: [root, node("2", parent: 2)])
        let infinite = Snapshot(document: document, nodes: [root, node("2", parent: 0, x: .infinity)])
        #expect(!duplicate.isValid)
        #expect(!orphan.isValid)
        #expect(!infinite.isValid)
        #expect(WebKitPresenterChannel.Action.accessibilityAction(document: document, node: 2, press: true).isValid)
        var checkbox = node("3", parent: 0, role: "AXCheckBox")
        checkbox.checked = 2
        #expect(Snapshot(document: document, nodes: [root, checkbox]).isValid)
        checkbox.checked = 3
        #expect(!Snapshot(document: document, nodes: [root, checkbox]).isValid)
        var buttonWithState = button
        buttonWithState.checked = 1
        #expect(!Snapshot(document: document, nodes: [root, buttonWithState]).isValid)
        var focusedField = Snapshot.Node(id: "4", parent: 0, role: "AXTextField", label: "Name",
                                        x: 20, y: 20, width: 120, height: 32,
                                        focusable: true, focused: true, pressable: false)
        focusedField.value = "Hello Привет"
        #expect(Snapshot(document: document, nodes: [root, focusedField]).isValid)
        let encoded = try JSONEncoder().encode(Snapshot(document: document, nodes: [root, focusedField]))
        let decoded = try JSONDecoder().decode(Snapshot.self, from: encoded)
        #expect(decoded == Snapshot(document: document, nodes: [root, focusedField]))
        focusedField.value = String(repeating: "a", count: 257)
        #expect(!Snapshot(document: document, nodes: [root, focusedField]).isValid)
        var unfocusedField = node("5", parent: 0, role: "AXTextField")
        unfocusedField.value = "must be focused"
        #expect(!Snapshot(document: document, nodes: [root, unfocusedField]).isValid)
        let sentinel = WebKitPresenterChannel.Action.accessibilityAction(document: document, node: UInt64.max, press: true)
        #expect(!sentinel.isValid)
    }
}
