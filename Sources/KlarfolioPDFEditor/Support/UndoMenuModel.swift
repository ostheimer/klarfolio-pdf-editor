import AppKit
import Combine

/// Decides what ⌘Z and ⇧⌘Z do right now: while text is being typed they take
/// back typing, otherwise the last change to the PDF.
@MainActor
final class UndoMenuModel: ObservableObject {
    enum Direction { case undo, redo }

    struct Item: Equatable {
        var title: String
        var isEnabled: Bool
    }

    @Published private(set) var undo = Item(title: "Rückgängig", isEnabled: false)
    @Published private(set) var redo = Item(title: "Wiederholen", isEnabled: false)

    private let store: PDFDocumentStore
    private var subscriptions: Set<AnyCancellable> = []
    /// Set from a change to the PDF until the user types again. The event in
    /// progress at that time tells the two apart.
    private static var typingForgotten: (during: TimeInterval, at: TimeInterval)?

    init(store: PDFDocumentStore) {
        self.store = store
        // AppKit posts this after every event, so also after each typed
        // character, which no published state reports.
        let windowUpdates = NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification)
        let menuTracking = NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
        windowUpdates.merge(with: menuTracking)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSText.didChangeNotification)
            .sink { _ in MainActor.assumeIsolated { Self.textDidChange() } }
            .store(in: &subscriptions)
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &subscriptions)
    }

    /// Looks again instead of trusting the last shown state.
    func perform(_ direction: Direction) {
        Self.discardOwnText()
        if let typing = Self.typingUndoManager, Self.can(direction, typing) {
            store.replayTyping {
                switch direction {
                case .undo: typing.undo()
                case .redo: typing.redo()
                }
            }
        } else if documentAcceptsCommands {
            switch direction {
            case .undo: store.undoLastChange()
            case .redo: store.redoLastChange()
            }
        }
        refresh()
    }

    func refresh() {
        Self.discardOwnText()
        let newUndo = item(.undo), newRedo = item(.redo)
        if newUndo != undo { undo = newUndo }
        if newRedo != redo { redo = newRedo }
    }

    private func item(_ direction: Direction) -> Item {
        let title = direction == .undo ? "Rückgängig" : "Wiederholen"
        if let typing = Self.typingUndoManager, Self.can(direction, typing) {
            return Item(title: "\(title): Texteingabe", isEnabled: true)
        }
        guard documentAcceptsCommands,
              let name = direction == .undo ? store.undoName : store.redoName else {
            return Item(title: title, isEnabled: false)
        }
        return Item(title: "\(title): \(name)", isEnabled: true)
    }

    /// Not behind a dialog or sheet and not from the privacy window.
    private var documentAcceptsCommands: Bool {
        guard let window = store.pdfView?.window, window.attachedSheet == nil,
              NSApp?.modalWindow == nil else { return false }
        return (NSApp?.mainWindow ?? window) === window
    }

    private static func can(_ direction: Direction, _ undoManager: UndoManager) -> Bool {
        direction == .undo ? undoManager.canUndo : undoManager.canRedo
    }

    private static var typingUndoManager: UndoManager? {
        guard let text = NSApp?.keyWindow?.firstResponder as? NSTextView, text.isEditable else { return nil }
        return text.undoManager
    }

    /// After any other change to the PDF, ⌘Z must first take back that change
    /// and not older typing in a field that still has the focus.
    static func forgetTyping() {
        typingForgotten = (NSApp?.currentEvent?.timestamp ?? 0, ProcessInfo.processInfo.systemUptime)
        typingUndoManager?.removeAllActions()
    }

    /// When undo changes the text of the field with the focus, AppKit notes
    /// that as if it had been typed, shortly after the change itself.
    private static func discardOwnText() {
        if typingForgotten != nil { typingUndoManager?.removeAllActions() }
    }

    private static func textDidChange() {
        guard let forgotten = typingForgotten else { return }
        // Dictation and the emoji picker send no key event. The app's own
        // text arrives at once.
        let isLater = ProcessInfo.processInfo.systemUptime - forgotten.at > 1
        guard !isLater, let event = NSApp?.currentEvent else {
            if isLater { typingForgotten = nil }
            return
        }
        // A quick second ⌘Z can come before the text of the first one.
        if event.type == .keyDown, event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "z" { return }
        let isInput = [.keyDown, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp]
            .contains(event.type)
        if isInput, event.timestamp != forgotten.during { typingForgotten = nil }
    }
}
