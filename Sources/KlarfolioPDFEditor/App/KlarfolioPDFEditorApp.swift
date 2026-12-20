import AppKit
import SwiftUI

@main
struct KlarfolioPDFEditorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: PDFDocumentStore
    @StateObject private var undoMenu: UndoMenuModel

    init() {
        let store = PDFDocumentStore(recovery: .standard())
        _store = StateObject(wrappedValue: store)
        _undoMenu = StateObject(wrappedValue: UndoMenuModel(store: store))
    }

    var body: some Scene {
        WindowGroup("Klarfolio PDF Editor", id: "main") {
            ContentView()
                .environmentObject(store)
                .frame(
                    minWidth: store.workspaceMode == .reading ? 680 : 1120,
                    minHeight: store.workspaceMode == .reading ? 520 : 720
                )
                .onAppear {
                    appDelegate.register(documentStore: store)
                }
                .modifier(MainWindowOpenerRegistration { openMainWindow in
                    appDelegate.registerMainWindowOpener(openMainWindow)
                })
                .onOpenURL { url in
                    appDelegate.openExternalDocumentURLs([url])
                }
        }
        // PDFs from Finder go through the app delegate into the one shared
        // store; SwiftUI must not stack an extra window for each open event.
        .handlesExternalEvents(matching: [])
        .commands {
            KlarfolioPDFEditorCommands(store: store, undoMenu: undoMenu)
        }

        Window("Datenschutz", id: "privacy") {
            PrivacyNoticeView()
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var documentStore: PDFDocumentStore?
    private var terminationWasApproved = false
    private var didOfferRecovery = false
    private var pendingOpenURL: URL?
    private var activelyOpeningURL: URL?
    private var mostRecentExternalOpen: (url: URL, completedAt: Date)?
    private let duplicateExternalOpenInterval: TimeInterval = 0.5
    private var windowPresenter: DocumentWindowPresenting?
    /// Set while a newly requested window still has to be presented; it
    /// expires so an unrelated later window is never raised unexpectedly.
    private var windowPresentationRequestedAt: Date?
    private let windowPresentationRequestLifetime: TimeInterval = 5
    private let windowPresentationAttempts = 10
    /// Set until a requested window is on screen, so that neither a second
    /// Dock click nor a PDF from the Finder requests another one meanwhile.
    private var newWindowRequestedAt: Date?
    private var isWaitingForNewWindow: Bool {
        newWindowRequestedAt.map { Date().timeIntervalSince($0) < windowPresentationRequestLifetime } ?? false
    }
    private var mainWindowOpener: (() -> Void)?
    private let schedulePresentation: (@escaping @MainActor () -> Void) -> Void
    private let scheduleRecoveryOffer: (@escaping @MainActor () -> Void) -> Void

    /// Used by `@NSApplicationDelegateAdaptor`, which instantiates the
    /// delegate through the Objective-C runtime.
    override convenience init() {
        self.init(windowPresenter: nil)
        windowPresenter = AppKitDocumentWindowPresenter { [weak self] in
            self?.mainWindowOpener?()
        }
    }

    /// Tests inject a presenter or none; the app uses the AppKit presenter.
    init(
        windowPresenter: DocumentWindowPresenting?,
        schedulePresentation: @escaping (@escaping @MainActor () -> Void) -> Void = { work in
            // About half a second in total across all attempts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated { work() }
            }
        },
        scheduleRecoveryOffer: @escaping (@escaping @MainActor () -> Void) -> Void = { work in
            // Late enough for the window to be on screen behind the question.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated { work() }
            }
        }
    ) {
        self.windowPresenter = windowPresenter
        self.schedulePresentation = schedulePresentation
        self.scheduleRecoveryOffer = scheduleRecoveryOffer
        super.init()
    }

    func register(documentStore: PDFDocumentStore) {
        self.documentStore = documentStore

        if let pendingOpenURL {
            self.pendingOpenURL = nil
            windowPresentationRequestedAt = nil
            if openExternalDocumentURLs([pendingOpenURL], presentingWindow: false) {
                presentWindowWhenItExists()
            }
        } else if let requestedAt = windowPresentationRequestedAt {
            windowPresentationRequestedAt = nil
            if Date().timeIntervalSince(requestedAt) < windowPresentationRequestLifetime {
                presentWindowWhenItExists()
            }
        } else if newWindowRequestedAt != nil {
            finishRequestWhenWindowExists()
        }

        offerRecoveryOnce()
    }

    /// Once per launch, after the window appeared and a PDF opened from the
    /// Finder was loaded, so the question stands in front of both.
    private func offerRecoveryOnce() {
        guard !didOfferRecovery else { return }
        didOfferRecovery = true
        scheduleRecovery()
    }

    private func scheduleRecovery() {
        scheduleRecoveryOffer { [weak self] in
            guard let self, let documentStore = self.documentStore else { return }
            // For example while a password is being asked for.
            if !documentStore.offerRecovery() { self.scheduleRecovery() }
        }
    }

    func registerMainWindowOpener(_ openMainWindow: @escaping () -> Void) {
        mainWindowOpener = openMainWindow
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    /// A window that just appeared may not be on screen yet; present it on a
    /// later run loop turn, retry a bounded number of times, and never request
    /// a second window from here.
    private func presentWindowWhenItExists(attempt: Int = 1) {
        schedulePresentation { [weak self] in
            guard let self, let windowPresenter = self.windowPresenter else { return }
            if !windowPresenter.presentDocumentWindow(openingNewWindowIfNeeded: false),
               attempt < self.windowPresentationAttempts {
                self.presentWindowWhenItExists(attempt: attempt + 1)
            } else {
                self.newWindowRequestedAt = nil
            }
        }
    }

    /// The same wait for a window that keeps its size and place.
    private func finishRequestWhenWindowExists(attempt: Int = 1) {
        schedulePresentation { [weak self] in
            guard let self, let windowPresenter = self.windowPresenter else { return }
            if !windowPresenter.hasDocumentWindow(), attempt < self.windowPresentationAttempts {
                self.finishRequestWhenWindowExists(attempt: attempt + 1)
            } else {
                self.newWindowRequestedAt = nil
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock click, or `open` without a file. SwiftUI opens no window here,
    /// because the window group takes no external events (issue #26). With a
    /// document window, macOS itself brings it to the front or back from the
    /// Dock. `hasVisibleWindows` also counts the privacy notice, so it does
    /// not decide.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // A question is open and comes to the front; no window behind it.
        guard sender.modalWindow == nil, let windowPresenter, let mainWindowOpener,
              !windowPresenter.hasDocumentWindow() else { return true }
        guard !isWaitingForNewWindow else { return false }
        // First, because the window can appear and register synchronously.
        newWindowRequestedAt = Date()
        mainWindowOpener()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard shouldCloseDocumentWindow() else {
            return .terminateCancel
        }

        terminationWasApproved = true
        documentStore?.discardRecoveryBackup()
        return .terminateNow
    }

    func shouldCloseDocumentWindow() -> Bool {
        terminationWasApproved || documentStore?.confirmDiscardingUnsavedChanges() ?? true
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openExternalDocumentURLs([URL(fileURLWithPath: filename)])
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        openExternalDocumentURLs(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openExternalDocumentURLs(urls)
    }

    @discardableResult
    func openExternalDocumentURLs(_ urls: [URL]) -> Bool {
        openExternalDocumentURLs(urls, presentingWindow: true)
    }

    @discardableResult
    private func openExternalDocumentURLs(_ urls: [URL], presentingWindow: Bool) -> Bool {
        guard let url = urls.first(where: {
            $0.isFileURL && $0.pathExtension.lowercased() == "pdf"
        }) else {
            return false
        }

        guard let documentStore else {
            if pendingOpenURL == nil {
                pendingOpenURL = url
            }
            return false
        }

        let normalizedURL = url.standardizedFileURL
        guard activelyOpeningURL != normalizedURL else {
            return false
        }

        if let mostRecentExternalOpen,
           mostRecentExternalOpen.url == normalizedURL,
           Date().timeIntervalSince(mostRecentExternalOpen.completedAt) < duplicateExternalOpenInterval {
            return false
        }

        activelyOpeningURL = normalizedURL
        defer {
            activelyOpeningURL = nil
            mostRecentExternalOpen = (normalizedURL, Date())
        }

        // Present before loading, so a question about unsaved changes or a
        // password prompt appears in front of the user instead of behind.
        // SwiftUI may create the new window synchronously and call `register`
        // from inside `presentDocumentWindow`, so mark the pending
        // presentation first and clear it when the window already existed.
        if presentingWindow, let windowPresenter {
            windowPresentationRequestedAt = Date()
            let opensNewWindow = !isWaitingForNewWindow
            if opensNewWindow, !windowPresenter.hasDocumentWindow() {
                newWindowRequestedAt = Date()
            }
            if windowPresenter.presentDocumentWindow(openingNewWindowIfNeeded: opensNewWindow) {
                windowPresentationRequestedAt = nil
            }
        }

        let didLoad = documentStore.loadDocument(from: url)
        if !didLoad {
            windowPresentationRequestedAt = nil
        }
        return didLoad
    }
}

struct KlarfolioPDFEditorCommands: Commands {
    @ObservedObject var store: PDFDocumentStore
    @ObservedObject var undoMenu: UndoMenuModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Neues PDF") {
                if store.createBlankDocument() {
                    store.setWorkspaceMode(.editing)
                }
            }
            .keyboardShortcut("n")

            Button("Öffnen …") {
                store.openDocument()
            }
            .keyboardShortcut("o")
        }

        CommandGroup(replacing: .saveItem) {
            Button("Speichern") {
                store.saveDocument()
            }
            .keyboardShortcut("s")
            .disabled(!store.canPerform(.save))

            Button("Sichern unter …") {
                store.saveDocumentAs()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!store.canPerform(.save))
        }

        CommandGroup(after: .saveItem) {
            Button("Fenster schließen") {
                (NSApp.keyWindow ?? NSApp.mainWindow)?.performClose(nil)
            }
            .keyboardShortcut("w")
            .accessibilityIdentifier("closeDocumentWindow")
        }

        CommandGroup(replacing: .undoRedo) {
            Button(undoMenu.undo.title) {
                undoMenu.perform(.undo)
            }
            .keyboardShortcut("z")
            .disabled(!undoMenu.undo.isEnabled)

            Button(undoMenu.redo.title) {
                undoMenu.perform(.redo)
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!undoMenu.redo.isEnabled)
        }

        CommandGroup(after: .toolbar) {
            Button(
                store.workspaceMode == .reading
                    ? "Bearbeitungsmodus einblenden"
                    : "Lesemodus aktivieren"
            ) {
                store.toggleWorkspaceMode()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
        }

        CommandMenu("PDF") {
            Button("Leere Seite einfügen") {
                store.addBlankPage()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(!store.canPerform(.assemblePages))

            Button("Bilder als Seiten einfügen …") {
                store.importImagesAsPages()
            }
            .disabled(!store.canPerform(.assemblePages))

            Button("PDF zusammenführen …") {
                store.mergePDFs()
            }
            .disabled(!store.canPerform(.assemblePages))

            Button("Seiten extrahieren …") {
                store.extractPages()
            }
            .disabled(!store.canPerform(.exportPages))

            Button("Nach aktueller Seite teilen …") {
                store.splitDocumentAfterCurrentPage()
            }
            .disabled(
                !store.canPerform(.exportPages)
                    || store.pageCount < 2
                    || store.currentPageIndex >= store.pageCount - 1
            )

            Divider()

            Button("Auswahl hervorheben") {
                store.addMarkupAnnotation(.highlight)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(!store.canPerform(.annotate))

            Button("Textfeld einfügen") {
                store.addFreeTextAnnotation()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!store.canPerform(.annotate))

            Button("Notiz einfügen") {
                store.addNoteAnnotation()
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(!store.canPerform(.annotate))

            Button("Link einfügen") {
                store.addLinkAnnotation()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(!store.canPerform(.annotate))

            Button("Ausgewählte Anmerkung löschen") {
                store.removeSelectedAnnotation()
            }
            .disabled(!store.hasSelectedAnnotation || !store.canPerform(.annotate))

            Divider()

            Button("Vergrößern") {
                store.zoomIn()
            }
            .keyboardShortcut("+")
            .disabled(!store.hasDocument)

            Button("Verkleinern") {
                store.zoomOut()
            }
            .keyboardShortcut("-")
            .disabled(!store.hasDocument)

            Button("An Fenster anpassen") {
                store.fitToWindow()
            }
            .keyboardShortcut("0")
            .disabled(!store.hasDocument)
        }

        CommandGroup(after: .help) {
            Button("Datenschutz …") {
                openWindow(id: "privacy")
            }
        }
    }
}
