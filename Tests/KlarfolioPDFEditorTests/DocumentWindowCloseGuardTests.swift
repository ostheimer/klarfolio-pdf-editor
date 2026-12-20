import AppKit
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
