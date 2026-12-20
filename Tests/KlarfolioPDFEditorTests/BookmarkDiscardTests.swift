import AppKit
import Foundation
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

/// Issue #37: Verwerfen bringt auch die persönlichen Lesezeichen zurück.
@Suite("Lesezeichen nach Verwerfen")
@MainActor
struct BookmarkDiscardTests {
    private final class Workspace {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioBookmarks-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "at.ostheimer.klarfoliopdf.Bookmarks.\(UUID().uuidString)"
        let preferences: UserDefaults
        let url: URL

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = try #require(UserDefaults(suiteName: suiteName))
            url = directory.appendingPathComponent("Vier-Seiten.pdf")
            try FileManager.default.copyItem(at: PDFTestFixture.outlinedFourPages.url, to: url)
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
            preferences.removePersistentDomain(forName: suiteName)
        }

        /// Wie ein Neustart der App: neuer Store, gleiche Einstellungen.
        @MainActor
        func openStore(recovery: RecoveryStore? = nil) -> PDFDocumentStore {
            let store = PDFDocumentStore(
                preferences: preferences, unsavedChangesDecisionProvider: { _ in .discard }, recovery: recovery
            )
            #expect(store.loadDocument(from: url))
            store.setWorkspaceMode(.editing)
            return store
        }

        /// Lesezeichen auf Seite 1 und 4, dann Seite 4 gelöscht.
        @MainActor
        func storeWithDeletedPage(recovery: RecoveryStore? = nil) -> PDFDocumentStore {
            let store = openStore(recovery: recovery)
            BookmarkDiscardTests.toggle(0, 3, in: store)
            BookmarkDiscardTests.delete(3, in: store)
            #expect(store.pageBookmarks.map(\.pageIndex) == [0])
            return store
        }

        @MainActor
        func bookmarksAfterRestart() -> [Int] { openStore().pageBookmarks.map(\.pageIndex) }
    }

    private static func toggle(_ pages: Int..., in store: PDFDocumentStore) {
        for page in pages {
            store.goToPage(page)
            store.toggleBookmarkForCurrentPage()
        }
    }

    private static func delete(_ page: Int, in store: PDFDocumentStore) {
        store.goToPage(page)
        store.deleteCurrentPage()
    }

    private static func addPageAtEnd(of store: PDFDocumentStore) {
        store.goToPage(store.pageCount - 1)
        store.addBlankPage()
    }

    @Test("Fenster schließen und verwerfen")
    func closingTheWindow() throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageCount == 4)
        #expect(store.pageBookmarks.map(\.pageIndex) == [0, 3])
        #expect(workspace.bookmarksAfterRestart() == [0, 3])
    }

    @Test("App beenden und verwerfen")
    func quitting() throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        let delegate = AppDelegate(windowPresenter: nil, scheduleRecoveryOffer: { _ in })
        delegate.register(documentStore: store)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        #expect(workspace.bookmarksAfterRestart() == [0, 3])
    }

    @Test("Anderes PDF oder neues PDF öffnen und verwerfen", arguments: [true, false])
    func replacingTheDocument(withFile: Bool) throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        if withFile {
            #expect(store.loadDocument(from: PDFTestFixture.searchableThreePages.url))
        } else {
            #expect(store.createBlankDocument())
        }
        #expect(store.pageBookmarks.isEmpty)
        #expect(store.loadDocument(from: workspace.url))
        #expect(store.pageBookmarks.map(\.pageIndex) == [0, 3])
    }

    @Test("Speichern: das Lesezeichen der gelöschten Seite ist weg")
    func savingForgetsTheBookmark() throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        #expect(store.saveDocument())
        // Eine neue vierte Seite darf es nicht erben.
        store.goToPage(2)
        store.addBlankPage()
        #expect(store.saveDocument())
        #expect(workspace.bookmarksAfterRestart() == [0])
    }

    @Test("Sichern unter gleichem Namen vergisst es, unter neuem Namen behält es das Original")
    func savingAs() throws {
        let workspace = try Workspace()
        var store = workspace.storeWithDeletedPage()
        let copy = workspace.directory.appendingPathComponent("Kopie.pdf")
        #expect(store.saveDocument(as: copy))
        #expect(store.pageBookmarks.isEmpty)
        #expect(workspace.bookmarksAfterRestart() == [0, 3])

        store = workspace.openStore()
        Self.delete(3, in: store)
        store.addBlankPage()
        #expect(store.saveDocument(as: workspace.url))
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])
        #expect(workspace.bookmarksAfterRestart() == [0])
    }

    @Test("Rückgängig und Wiederholen, danach verwerfen oder speichern")
    func withUndoAndRedo() throws {
        let workspace = try Workspace()
        var store = workspace.storeWithDeletedPage()
        #expect(store.undoLastChange())
        #expect(store.pageBookmarks.map(\.pageIndex) == [0, 3])
        // Zurückgeholt und selbst entfernt: bleibt entfernt.
        Self.toggle(3, in: store)
        #expect(workspace.bookmarksAfterRestart() == [0])
        Self.toggle(3, in: store)

        #expect(store.redoLastChange())
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])
        #expect(workspace.bookmarksAfterRestart() == [0, 3])

        // Nach dem Speichern zurückgenommen: Die Datei hat nur noch drei Seiten.
        #expect(store.saveDocument())
        #expect(store.undoLastChange())
        #expect(store.pageBookmarks.map(\.pageIndex) == [0, 3])
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageCount == 3)
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])

        // Zurück zum gespeicherten Stand vergisst Lesezeichen zurückgenommener Seiten.
        store = workspace.openStore()
        store.goToPage(2)
        store.addBlankPage()
        Self.toggle(3, in: store)
        #expect(store.undoLastChange())
        #expect(!store.isDirty)
        #expect(workspace.bookmarksAfterRestart() == [0])
    }

    @Test("Mit der Seite zurückgeholt und dann selbst entfernt: bleibt trotz weiterer Änderungen weg")
    func removedAfterUndo() throws {
        let workspace = try Workspace()
        let store = workspace.openStore()
        Self.toggle(0, 3, in: store)
        store.rotateCurrentPage(clockwise: true)
        Self.delete(3, in: store)
        #expect(store.undoLastChange())
        #expect(store.isDirty)
        Self.toggle(3, in: store)
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])
    }

    @Test("Mehrere gelöschte Seiten und eine Ersatzseite mit eigenem Lesezeichen")
    func severalPages() throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        Self.toggle(2, in: store)
        Self.delete(2, in: store)
        #expect(workspace.bookmarksAfterRestart() == [0, 2, 3])

        // Dieses Lesezeichen gehört zur neuen dritten Seite, nicht zur gelöschten.
        store.goToPage(1)
        store.addBlankPage()
        Self.toggle(2, in: store)
        Self.toggle(2, in: store)
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.map(\.pageIndex) == [0, 2, 3])
    }

    @Test("Ersatzseite mit Lesezeichen, zurückgenommen: kein Lesezeichen taucht ungefragt auf", arguments: [false, true])
    func replacementPageTakenBack(toggledByHand: Bool) throws {
        let workspace = try Workspace()
        let store = workspace.openStore()
        store.rotateCurrentPage(clockwise: true)
        Self.delete(3, in: store)
        Self.addPageAtEnd(of: store)
        Self.toggle(3, in: store)
        #expect(store.undoLastChange())
        #expect(store.undoLastChange())
        #expect(store.isDirty)
        #expect(store.pageBookmarks.isEmpty)
        if toggledByHand { Self.toggle(3, 3, in: store) }
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.isEmpty)
    }

    @Test("Nach einer zurückgenommenen Ersatzseite lässt sich das ursprüngliche Lesezeichen entfernen")
    func originalRemovedAfterReplacement() throws {
        let workspace = try Workspace()
        let store = workspace.openStore()
        Self.toggle(3, in: store)
        store.rotateCurrentPage(clockwise: true)
        Self.delete(3, in: store)
        Self.addPageAtEnd(of: store)
        Self.toggle(3, in: store)
        #expect(store.undoLastChange())
        #expect(store.undoLastChange())
        #expect(store.pageBookmarks.map(\.pageIndex) == [3])
        Self.toggle(3, in: store)
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.isEmpty)
    }

    @Test("Ersatzseite mit Lesezeichen verdrängt das der Datei nicht", arguments: [false, true])
    func replacementPageBroughtBack(withRedo: Bool) throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        Self.addPageAtEnd(of: store)
        Self.toggle(3, in: store)
        if withRedo {
            #expect(store.undoLastChange())
            #expect(store.redoLastChange())
        } else {
            Self.delete(3, in: store)
            #expect(store.undoLastChange())
        }
        Self.toggle(3, in: store)
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.map(\.pageIndex) == [0, 3])
    }

    @Test("Nach verrutschten Seiten von Hand entfernt: genau dieses Lesezeichen bleibt weg", arguments: [false, true])
    func removedOnShiftedPages(reopened: Bool) throws {
        let workspace = try Workspace()
        var store = workspace.openStore()
        Self.toggle(1, 2, in: store)
        if reopened { store = workspace.openStore() }
        Self.delete(0, in: store)
        Self.toggle(1, in: store)
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.map(\.pageIndex) == [2])
    }

    @Test("Nach verrutschten Seiten gesetzt und entfernt: die übrigen bleiben")
    func toggledOnShiftedPages() throws {
        let workspace = try Workspace()
        Self.toggle(1, in: workspace.openStore())
        let store = workspace.openStore()
        Self.delete(0, in: store)
        Self.toggle(0, 0, in: store)
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.map(\.pageIndex) == [1])
    }

    @Test("Neue Seite mit Lesezeichen: zurückgenommen, wiederholt und gespeichert")
    func newPageUndoneRedoneAndSaved() throws {
        let workspace = try Workspace()
        let store = workspace.openStore()
        store.goToPage(0)
        store.addBlankPage()
        Self.toggle(1, in: store)
        #expect(workspace.bookmarksAfterRestart().isEmpty)
        #expect(store.undoLastChange())
        #expect(store.redoLastChange())
        #expect(store.pageBookmarks.map(\.pageIndex) == [1])
        #expect(store.saveDocument())
        #expect(workspace.bookmarksAfterRestart() == [1])
    }

    @Test("Wiederherstellen überschreibt keine neueren Lesezeichen des Originals")
    func recoveryKeepsNewerBookmarks() throws {
        let workspace = try Workspace()
        let root = workspace.directory.appendingPathComponent("Recovery", isDirectory: true)
        do {
            let store = workspace.storeWithDeletedPage(recovery: RecoveryStore(rootDirectory: root))
            Self.addPageAtEnd(of: store)
            Self.addPageAtEnd(of: store)
            Self.toggle(4, in: store)
            #expect(store.backUpUnsavedChanges())
        }
        Self.toggle(0, 1, in: workspace.openStore())

        let store = PDFDocumentStore(preferences: workspace.preferences, recovery: RecoveryStore(rootDirectory: root))
        #expect(store.offerRecovery { _ in .restore })
        #expect(store.saveDocument(as: workspace.url))
        #expect(store.pageBookmarks.map(\.pageIndex) == [1, 4])
    }

    @Test("Selbst gesetzte und entfernte Lesezeichen bleiben auch nach Verwerfen")
    func ownBookmarksSurvive() throws {
        let workspace = try Workspace()
        let store = workspace.storeWithDeletedPage()
        Self.toggle(0, 1, in: store)
        #expect(store.confirmClosingDocumentWindow())
        #expect(store.pageBookmarks.map(\.pageIndex) == [1, 3])
    }

    @Test("Absturz: Lesezeichen sind da, ob verworfen oder nach Wiederherstellen gespeichert wird", arguments: [true, false])
    func afterACrash(restoring: Bool) throws {
        let workspace = try Workspace()
        let root = workspace.directory.appendingPathComponent("Recovery", isDirectory: true)
        // Ohne Aufräumen freigegeben, wie bei einem beendeten Prozess.
        do {
            let store = workspace.storeWithDeletedPage(recovery: RecoveryStore(rootDirectory: root))
            // Die neue vierte Seite darf das Lesezeichen der gelöschten nicht erben.
            Self.addPageAtEnd(of: store)
            #expect(store.backUpUnsavedChanges())
        }

        let recovery = RecoveryStore(rootDirectory: root)
        let store = PDFDocumentStore(
            preferences: workspace.preferences, unsavedChangesDecisionProvider: { _ in .discard }, recovery: recovery
        )
        #expect(store.offerRecovery { _ in restoring ? .restore : .discard })
        #expect(workspace.bookmarksAfterRestart() == [0, 3])
        guard restoring else { return }
        #expect(store.pageCount == 4)
        // Auch eine Sicherung des wiederhergestellten Dokuments kennt sie noch.
        #expect(store.backUpUnsavedChanges())
        #expect(store.saveDocument(as: workspace.url))
        #expect(store.pageBookmarks.map(\.pageIndex) == [0])
        #expect(workspace.bookmarksAfterRestart() == [0])
    }
}
