import AppKit
import Foundation
import KlarfolioPDFTestFixtures
import Testing
@testable import KlarfolioPDFEditor

@Suite("Fenster beim Öffnen aus dem Finder")
struct DocumentWindowPresentationTests {
    @Test("Ein normales Fenster wird vergrößert, nach vorne geholt und die App aktiviert")
    func normalWindowIsZoomedAndBroughtToFront() {
        #expect(DocumentWindowPresentationPlan.steps(for: DocumentWindowState()) == [
            .zoom, .bringToFront, .activateApp
        ])
    }

    @Test("Ein minimiertes Fenster wird wiederhergestellt und vergrößert")
    func miniaturizedWindowIsRestoredAndZoomed() {
        let state = DocumentWindowState(isMiniaturized: true)
        #expect(DocumentWindowPresentationPlan.steps(for: state) == [
            .deminiaturize, .zoom, .bringToFront, .activateApp
        ])
    }

    @Test("Ein bereits großes Fenster wird nicht erneut umgeschaltet")
    func zoomedWindowIsNotToggledBack() {
        let state = DocumentWindowState(isZoomed: true)
        #expect(DocumentWindowPresentationPlan.steps(for: state) == [.bringToFront, .activateApp])
    }

    @Test("Ein Fenster im Vollbildmodus bleibt im Vollbild und wird nur nach vorne geholt")
    func fullScreenWindowIsNotZoomed() {
        let state = DocumentWindowState(isFullScreen: true)
        #expect(!DocumentWindowPresentationPlan.steps(for: state).contains(.zoom))
        #expect(DocumentWindowPresentationPlan.steps(for: state).contains(.bringToFront))
    }

    @Test("Ohne Fenster wird ein neues Fenster angefordert")
    func missingWindowRequestsNewWindow() {
        #expect(DocumentWindowPresentationPlan.steps(for: nil) == [.openNewWindow, .activateApp])
        #expect(DocumentWindowPresentationPlan.steps(for: nil, openingNewWindowIfNeeded: false) == [.activateApp])
    }

    @Test("Ein PDF aus dem Finder holt das vorhandene Fenster vor dem Laden nach vorne")
    @MainActor
    func externalOpenPresentsExistingWindowBeforeLoading() {
        let presenter = RecordingWindowPresenter(hasWindow: true)
        let store = PDFDocumentStore(preferences: TestPreferences())
        presenter.onPresent = { presenter.documentLoadedAtPresentation = store.hasDocument }
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { _ in
            Issue.record("Bei vorhandenem Fenster ist keine spätere Anzeige nötig")
        })
        delegate.register(documentStore: store)

        #expect(delegate.openExternalDocumentURLs([PDFTestFixture.searchableThreePages.url]))
        #expect(presenter.requests == [true])
        #expect(presenter.documentLoadedAtPresentation == false)
        #expect(store.hasDocument)
    }

    @Test("Bei geschlossenem Fenster wird das neue Fenster nach dem Erscheinen nach vorne geholt")
    @MainActor
    func closedWindowIsPresentedAfterItReappears() {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())
        delegate.register(documentStore: store)

        #expect(delegate.openExternalDocumentURLs([PDFTestFixture.searchableThreePages.url]))
        #expect(presenter.requests == [true])
        #expect(scheduled.isEmpty)

        // SwiftUI's new window calls `register` from `onAppear`.
        presenter.hasWindow = true
        delegate.register(documentStore: store)
        #expect(scheduled.count == 1)
        scheduled.forEach { $0() }
        #expect(presenter.requests == [true, false])

        // Later window appearances without a new PDF change nothing.
        delegate.register(documentStore: store)
        #expect(scheduled.count == 1)
    }

    @Test("Ein sofort erzeugtes neues Fenster wird trotzdem danach nach vorne geholt")
    @MainActor
    func synchronouslyCreatedWindowIsStillPresented() {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())
        delegate.register(documentStore: store)
        // SwiftUI can run `onAppear` of the new window inside `openWindow`.
        presenter.onPresent = {
            presenter.onPresent = nil
            presenter.hasWindow = true
            delegate.register(documentStore: store)
        }

        #expect(delegate.openExternalDocumentURLs([PDFTestFixture.searchableThreePages.url]))
        #expect(scheduled.count == 1)
        scheduled.forEach { $0() }
        #expect(presenter.requests == [true, false])

        delegate.register(documentStore: store)
        #expect(scheduled.count == 1)
    }

    @Test("Ein PDF vor dem App-Start wird geladen und danach ohne zweites Fenster angezeigt")
    @MainActor
    func pendingOpenAtLaunchPresentsWithoutRequestingSecondWindow() {
        let presenter = RecordingWindowPresenter(hasWindow: true)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())

        #expect(!delegate.openExternalDocumentURLs([PDFTestFixture.searchableThreePages.url]))
        #expect(presenter.requests.isEmpty)

        delegate.register(documentStore: store)
        #expect(store.hasDocument)
        #expect(presenter.requests.isEmpty)
        scheduled.forEach { $0() }
        #expect(presenter.requests == [false])
    }

    @Test("Ein noch nicht sichtbares neues Fenster wird begrenzt oft erneut gesucht")
    @MainActor
    func delayedWindowIsRetriedABoundedNumberOfTimes() {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())

        #expect(!delegate.openExternalDocumentURLs([PDFTestFixture.searchableThreePages.url]))
        delegate.register(documentStore: store)

        // The window shows up only on the third attempt.
        var attempts = 0
        presenter.onPresent = {
            attempts += 1
            presenter.hasWindow = attempts >= 3
        }
        while !scheduled.isEmpty {
            scheduled.removeFirst()()
        }
        #expect(presenter.requests == [false, false, false])

        // A window that never appears stops the retries.
        presenter.requests = []
        presenter.onPresent = nil
        presenter.hasWindow = false
        #expect(delegate.openExternalDocumentURLs([PDFTestFixture.outlinedFourPages.url]))
        delegate.register(documentStore: store)
        var rounds = 0
        while !scheduled.isEmpty && rounds < 100 {
            scheduled.removeFirst()()
            rounds += 1
        }
        #expect(rounds == 10)
        #expect(presenter.requests == [true] + Array(repeating: false, count: 10))
    }

    @Test("Ein fehlgeschlagenes Öffnen hinterlässt keine spätere Fensteranzeige")
    @MainActor
    func failedOpenLeavesNoPendingPresentation() {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())
        delegate.register(documentStore: store)

        #expect(!delegate.openExternalDocumentURLs([PDFTestFixture.invalidDocument.url]))
        delegate.register(documentStore: store)
        scheduled.forEach { $0() }
        #expect(presenter.requests == [true])
    }

    @Test("Ungültige Dateien holen kein Fenster nach vorne")
    @MainActor
    func nonPDFOpenDoesNotPresentWindow() throws {
        let presenter = RecordingWindowPresenter(hasWindow: true)
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { _ in })
        delegate.register(documentStore: PDFDocumentStore(preferences: TestPreferences()))

        #expect(!delegate.openExternalDocumentURLs([try #require(URL(string: "https://example.com/a.pdf"))]))
        #expect(presenter.requests.isEmpty)
    }

    // Issue #38: Dock-Klick, oder `open` ohne Datei.

    @Test("Dock-Klick ohne Fenster öffnet genau eines, auch bei mehreren raschen Klicks")
    @MainActor
    func dockClickOpensExactlyOneWindow() {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())
        delegate.register(documentStore: store)
        var opened = 0
        delegate.registerMainWindowOpener { opened += 1 }

        // Ein sichtbares Fenster „Datenschutz“ zählt nicht als Dokumentfenster.
        #expect(!reopen(delegate, hasVisibleWindows: true))
        #expect(!reopen(delegate, hasVisibleWindows: false))
        #expect(opened == 1)

        // Gemeldet, aber noch nicht auf dem Bildschirm: weiter warten.
        delegate.register(documentStore: store)
        #expect(!reopen(delegate, hasVisibleWindows: false))
        scheduled.removeFirst()()
        #expect(!reopen(delegate, hasVisibleWindows: false))
        #expect(opened == 1)

        presenter.hasWindow = true
        scheduled.removeFirst()()
        #expect(scheduled.isEmpty)
        #expect(reopen(delegate, hasVisibleWindows: true))

        // Wieder geschlossen: Der nächste Klick öffnet sofort ein neues.
        presenter.hasWindow = false
        #expect(!reopen(delegate, hasVisibleWindows: false))
        #expect(opened == 2)
        // Ein Dock-Klick verändert die Fenstergröße nicht.
        #expect(presenter.requests.isEmpty)
    }

    @Test("Dock-Klick und PDF aus dem Finder kurz nacheinander öffnen zusammen ein Fenster", arguments: [true, false])
    @MainActor
    func dockClickAndFinderOpenShareOneWindow(dockFirst: Bool) {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        var scheduled: [@MainActor () -> Void] = []
        let delegate = AppDelegate(windowPresenter: presenter, schedulePresentation: { scheduled.append($0) })
        let store = PDFDocumentStore(preferences: TestPreferences())
        delegate.register(documentStore: store)
        var opened = 0
        delegate.registerMainWindowOpener { opened += 1 }

        if dockFirst { #expect(!reopen(delegate, hasVisibleWindows: false)) }
        #expect(delegate.openExternalDocumentURLs([PDFTestFixture.searchableThreePages.url]))
        if !dockFirst { #expect(!reopen(delegate, hasVisibleWindows: false)) }
        #expect(opened + presenter.requests.filter { $0 }.count == 1)

        // Das PDF wird im neuen Fenster trotzdem nach vorne geholt.
        delegate.register(documentStore: store)
        presenter.hasWindow = true
        #expect(scheduled.count == 1)
        scheduled.forEach { $0() }
        #expect(presenter.requests.last == false)

        presenter.hasWindow = false
        #expect(!reopen(delegate, hasVisibleWindows: false))
        #expect(opened == (dockFirst ? 2 : 1))
    }

    @Test("Vorhandenes Fenster und laufender App-Start bleiben macOS überlassen")
    @MainActor
    func dockClickLeavesExistingWindowsToMacOS() {
        let presenter = RecordingWindowPresenter(hasWindow: false)
        let delegate = AppDelegate(windowPresenter: presenter)
        // Beim Start gibt es noch kein Fenster, das SwiftUI gemeldet hätte.
        #expect(reopen(delegate, hasVisibleWindows: false))

        presenter.hasWindow = true
        delegate.registerMainWindowOpener { Issue.record("Ein zweites Fenster wurde geöffnet") }
        #expect(reopen(delegate, hasVisibleWindows: false))
        #expect(reopen(delegate, hasVisibleWindows: true))
    }

    @MainActor
    private func reopen(_ delegate: AppDelegate, hasVisibleWindows: Bool) -> Bool {
        delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: hasVisibleWindows)
    }
}

@MainActor
private final class RecordingWindowPresenter: DocumentWindowPresenting {
    var hasWindow: Bool
    var requests: [Bool] = []
    var onPresent: (() -> Void)?
    var documentLoadedAtPresentation: Bool?

    init(hasWindow: Bool) {
        self.hasWindow = hasWindow
    }

    func hasDocumentWindow() -> Bool { hasWindow }

    func presentDocumentWindow(openingNewWindowIfNeeded: Bool) -> Bool {
        requests.append(openingNewWindowIfNeeded)
        onPresent?()
        return hasWindow
    }
}
