import AppKit
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

/// PDFKit legt die Ansicht nach Drehen und Zuschneiden erst in einem späteren
/// Block der Hauptschleife neu aus. Verschwindet die Ansicht davor über einen
/// Hintergrund-Thread, stürzt PDFKit dort ab (#40).
@Suite("Lebensdauer der PDF-Ansicht")
@MainActor
struct PDFViewLifetimeTests {
    /// Nur Drehen: Beim Zuschneiden hält schon der Sprung zur Seite die
    /// Ansicht fest, ein Testfall dafür würde den Schutz nicht prüfen.
    @Test("Nach dem Drehen lebt die Ansicht, bis PDFKit sie neu ausgelegt hat")
    func viewOutlivesDeferredLayout() async throws {
        let store = PDFDocumentStore(preferences: TestPreferences())
        #expect(store.loadDocument(from: PDFTestFixture.searchableThreePages.url))
        store.setWorkspaceMode(.editing)

        var created: PDFView? = PDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        weak var view = created
        store.attach(pdfView: try #require(created))
        // Eine frisch angehängte Ansicht hält PDFKit kurz selbst fest; das
        // würde die Prüfung verfälschen.
        try await Task.sleep(for: .seconds(1))

        let lastReference = BackgroundRelease(try #require(created))
        created = nil
        autoreleasepool { store.rotateCurrentPage(clockwise: true) }
        lastReference.releaseOnBackgroundThread()
        #expect(view != nil, "PDFKit legt gleich eine freigegebene Ansicht aus")

        // Danach darf der Schutz die Ansicht nicht weiter festhalten.
        for _ in 0..<250 where view != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view == nil)
        #expect(store.document != nil)
    }
}

/// Gibt die letzte eigene Referenz im Hintergrund frei, wie es vermutlich auch
/// PDFKit nach dem Zeichnen im Hintergrund tut.
private struct BackgroundRelease: @unchecked Sendable {
    private let reference: Unmanaged<PDFView>

    init(_ view: PDFView) {
        reference = Unmanaged.passRetained(view)
    }

    func releaseOnBackgroundThread() {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            reference.release()
            done.signal()
        }
        done.wait()
    }
}
