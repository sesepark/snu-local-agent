import AppKit
import SwiftUI

/// Read Finder's file references only. Plain text and copied image data remain
/// available to the normal responder chain.
@MainActor
enum FilePaste {
    static func urls(from pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] ?? []).filter(\.isFileURL)
    }

    static func isPaste(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "v"
    }
}

extension View {
    /// A file drop destination also accepts ⌘V anywhere in its own window.
    func filePasteTarget(isEnabled: Bool = true, onURLs: @escaping ([URL]) -> Void) -> some View {
        modifier(FilePasteModifier(isEnabled: isEnabled, onURLs: onURLs))
    }
}

struct FilePasteAction {
    let isEnabled: Bool
    let receive: ([URL]) -> Void
}

private struct FilePasteKey: FocusedValueKey {
    typealias Value = FilePasteAction
}

extension FocusedValues {
    var filePasteAction: FilePasteAction? {
        get { self[FilePasteKey.self] }
        set { self[FilePasteKey.self] = newValue }
    }
}

private struct FilePasteModifier: ViewModifier {
    let isEnabled: Bool
    let onURLs: ([URL]) -> Void

    func body(content: Content) -> some View {
        content.focusedSceneValue(\.filePasteAction, FilePasteAction(isEnabled: isEnabled, receive: onURLs))
    }
}

/// Use the Edit command itself: SwiftUI can consume menu key equivalents before
/// a local NSEvent monitor sees them.
struct FilePasteCommands: Commands {
    @FocusedValue(\.filePasteAction) private var destination

    var body: some Commands {
        CommandGroup(replacing: .pasteboard) {
            Button("잘라내기") { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                .keyboardShortcut("x")
            Button("복사") { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
                .keyboardShortcut("c")
            Button("붙여넣기") {
                let urls = FilePaste.urls(from: .general)
                if let destination, !urls.isEmpty, NSApp.keyWindow?.attachedSheet == nil {
                    if destination.isEnabled { destination.receive(urls) }
                } else {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                }
            }
            .keyboardShortcut("v")
            Button("스타일에 맞춰 붙여넣기") {
                NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("v", modifiers: [.command, .option, .shift])
        }
    }
}
