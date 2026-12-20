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
    enum PageChange: CaseIterable {
        case rotate, crop
    }

    @Test("Nach Drehen und Zuschneiden lebt die Ansicht, bis PDFKit sie neu ausgelegt hat", arguments: PageChange.allCases)
    func viewOutlivesDeferredLayout(change: PageChange) async throws {
        let store = PDFDocumentStore()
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
        try autoreleasepool {
            switch change {
            case .rotate:
                store.rotateCurrentPage(clockwise: true)
            case .crop:
                let session = try #require(store.beginPageCrop())
                #expect(store.applyPageCrop(session.originalCrop.insetBy(dx: 40, dy: 40), session: session))
            }
        }
        lastReference.releaseOnBackgroundThread()
        #expect(view != nil, "PDFKit legt gleich eine freigegebene Ansicht aus")

        // Danach darf der Schutz die Ansicht nicht weiter festhalten.
        for _ in 0..<50 where view != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view == nil)
        #expect(store.document != nil)
    }
}

/// Gibt die letzte eigene Referenz wie PDFKits Kachel-Thread im Hintergrund frei.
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
