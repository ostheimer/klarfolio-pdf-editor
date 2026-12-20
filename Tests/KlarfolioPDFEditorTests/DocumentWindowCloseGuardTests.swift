import AppKit
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

@Suite("Schutz beim Schließen des Dokumentfensters")
@MainActor
struct DocumentWindowCloseGuardTests {
    private func makeDirtyStore(
        decision: PDFDocumentStore.UnsavedChangesDecision,
        onQuestion: @escaping () -> Void
    ) throws -> (PDFDocumentStore, UserDefaults, String) {
        let suiteName = "at.ostheimer.klarfoliopdf.CloseGuard.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suiteName))
        let store = PDFDocumentStore(preferences: preferences, unsavedChangesDecisionProvider: { _ in
            onQuestion()
            return decision
        })
        #expect(store.createBlankDocument())
        #expect(store.isDirty)
        return (store, preferences, suiteName)
    }

    @Test("Abbrechen hält das Fenster offen und fragt genau einmal")
    func cancelKeepsWindowOpen() throws {
        var questions = 0
        let (store, preferences, suiteName) = try makeDirtyStore(decision: .cancel) { questions += 1 }
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let coordinator = DocumentWindowObserver.Coordinator(store: store)

        #expect(!coordinator.windowShouldClose(NSWindow()))
        #expect(questions == 1)
        #expect(store.isDirty)
    }

    @Test("Verwerfen erlaubt das Schließen")
    func discardAllowsClosing() throws {
        var questions = 0
        let (store, preferences, suiteName) = try makeDirtyStore(decision: .discard) { questions += 1 }
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let coordinator = DocumentWindowObserver.Coordinator(store: store)

        #expect(coordinator.windowShouldClose(NSWindow()))
        #expect(questions == 1)
    }

    @Test("Verwerfen stellt den gespeicherten Stand der Datei wieder her")
    func discardRestoresSavedFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioDiscard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Verwerfen.pdf")
        try FileManager.default.copyItem(at: PDFTestFixture.searchableThreePages.url, to: url)
        let originalBytes = try Data(contentsOf: url)

        let suiteName = "at.ostheimer.klarfoliopdf.CloseGuard.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suiteName))
        defer { preferences.removePersistentDomain(forName: suiteName) }
        var questions = 0
        let store = PDFDocumentStore(preferences: preferences, unsavedChangesDecisionProvider: { _ in
            questions += 1
            return .discard
        })
        #expect(store.loadDocument(from: url))
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        store.addFreeTextAnnotation()
        #expect(store.isDirty && store.pageCount == 4)
        let coordinator = DocumentWindowObserver.Coordinator(store: store)

        #expect(coordinator.windowShouldClose(NSWindow()))

        // The store outlives the window, so a new window shows this state.
        #expect(!store.isDirty)
        #expect(store.fileURL == url)
        #expect(store.pageCount == 3)
        #expect(store.selectedAnnotation == nil)
        #expect(store.workspaceMode == .reading)
        #expect((0..<3).allSatisfy { store.document?.page(at: $0)?.annotations.isEmpty == true })
        #expect(try Data(contentsOf: url) == originalBytes)
        // Neither closing again nor quitting may ask a second time.
        #expect(coordinator.windowShouldClose(NSWindow()))
        #expect(store.confirmDiscardingUnsavedChanges())
        #expect(questions == 1)
    }

    @Test("Verwerfen entfernt ein nie gespeichertes Dokument")
    func discardClearsNeverSavedDocument() throws {
        var questions = 0
        let (store, preferences, suiteName) = try makeDirtyStore(decision: .discard) { questions += 1 }
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let coordinator = DocumentWindowObserver.Coordinator(store: store)

        #expect(coordinator.windowShouldClose(NSWindow()))

        #expect(store.document == nil)
        #expect(store.fileURL == nil)
        #expect(!store.isDirty)
        #expect(store.formFields.isEmpty && store.documentOutline.isEmpty)
        #expect(coordinator.windowShouldClose(NSWindow()))
        #expect(questions == 1)
    }

    @Test("Ist die Datei nicht mehr lesbar, bleibt nach Verwerfen kein Dokument zurück")
    func discardWithMissingFileClearsDocument() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioDiscard-\(UUID().uuidString).pdf")
        try FileManager.default.copyItem(at: PDFTestFixture.searchableThreePages.url, to: url)
        let suiteName = "at.ostheimer.klarfoliopdf.CloseGuard.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suiteName))
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let store = PDFDocumentStore(preferences: preferences, unsavedChangesDecisionProvider: { _ in .discard })
        #expect(store.loadDocument(from: url))
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        try FileManager.default.removeItem(at: url)

        #expect(DocumentWindowObserver.Coordinator(store: store).windowShouldClose(NSWindow()))
        #expect(store.document == nil && store.fileURL == nil && !store.isDirty)
    }

    @Test("Ein Nein des vorherigen Fenster-Delegates gilt ohne Rückfrage")
    func previousDelegateCanVeto() throws {
        var questions = 0
        let (store, preferences, suiteName) = try makeDirtyStore(decision: .discard) { questions += 1 }
        defer { preferences.removePersistentDomain(forName: suiteName) }
        let coordinator = DocumentWindowObserver.Coordinator(store: store)
        let previous = VetoingWindowDelegate()
        let window = NSWindow()
        window.delegate = previous
        coordinator.observe(window)

        #expect(!coordinator.windowShouldClose(window))
        #expect(questions == 0)
    }
}

private final class VetoingWindowDelegate: NSObject, NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool { false }
}
