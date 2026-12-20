import Foundation
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

/// Öffnen, Suchen, Ausfüllen und Speichern mit großem und formularreichem
/// Dokument. Die Zeiten werden ausgegeben; die Obergrenzen sind bewusst weit
/// und fangen nur grobe Rückschritte, keine Messschwankungen.
@Suite("Große und formularreiche PDFs", .serialized)
@MainActor
struct PDFPerformanceTests {
    @Test("600 Seiten: öffnen, durchsuchen, Anmerkung ergänzen, speichern")
    func largeDocument() throws {
        try withStore(.largeDocument) { store, copy in
            try measure("600 Seiten öffnen", limit: .seconds(15)) {
                #expect(store.loadDocument(from: copy))
            }
            #expect(store.pageCount == 600)

            store.searchText = "Klarfolio-Nadel"
            try measure("600 Seiten durchsuchen", limit: .seconds(30)) {
                store.runSearch()
            }
            #expect(store.searchResultCount == 6)

            store.setWorkspaceMode(.editing)
            store.addNoteAnnotation()
            #expect(store.isDirty)
            try measure("600 Seiten automatisch sichern", limit: .seconds(5)) {
                #expect(store.backUpUnsavedChanges())
            }
            try measure("600 Seiten speichern", limit: .seconds(30)) {
                #expect(store.saveDocument())
            }
            let saved = try #require(PDFDocument(url: copy))
            #expect(saved.pageCount == 600)
            // Die Suche springt zum ersten Treffer; dort landet die Notiz.
            #expect(saved.page(at: 99)?.annotations.isEmpty == false)
        }
    }

    @Test("600 Formularfelder: öffnen, durchsuchen, ausfüllen, speichern")
    func formHeavyDocument() throws {
        try withStore(.formHeavy) { store, copy in
            try measure("600 Felder öffnen", limit: .seconds(15)) {
                #expect(store.loadDocument(from: copy))
            }
            #expect(store.formFields.count == 600)

            store.searchText = "Formularseite"
            try measure("20 Formularseiten nach Überschrift durchsuchen", limit: .seconds(30)) {
                store.runSearch()
            }
            #expect(store.searchResultCount == 20)

            store.setWorkspaceMode(.editing)
            let fields = store.formFields
            try measure("600 Felder ausfüllen", limit: .seconds(60)) {
                for field in fields {
                    switch field.kind {
                    case .text:
                        #expect(store.updateFormTextField(field.id, value: "Wert \(field.name)"))
                    case .checkbox:
                        #expect(store.updateFormCheckbox(field.id, isOn: true))
                    }
                }
            }
            try measure("600 Felder automatisch sichern", limit: .seconds(5)) {
                #expect(store.backUpUnsavedChanges())
            }
            try measure("600 Felder speichern", limit: .seconds(30)) {
                #expect(store.saveDocument())
            }

            let saved = try #require(PDFDocument(url: copy))
            let widgets = (0..<saved.pageCount).flatMap { saved.page(at: $0)?.annotations ?? [] }
                .filter { $0.fieldName != nil }
            #expect(widgets.count == 600)
            #expect(widgets.filter { $0.widgetStringValue == "Wert \($0.fieldName ?? "")" }.count == 300)
            #expect(widgets.filter { $0.widgetFieldType == .button && $0.buttonWidgetState == .onState }.count == 300)
        }
    }

    private func withStore(
        _ fixture: PDFTestFixture,
        _ body: (PDFDocumentStore, URL) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioPerformance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("\(fixture.rawValue).pdf")
        try FileManager.default.copyItem(at: fixture.url, to: copy)

        let suiteName = "at.ostheimer.klarfoliopdf.Performance.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suiteName))
        defer { preferences.removePersistentDomain(forName: suiteName) }

        let store = PDFDocumentStore(
            preferences: preferences,
            recovery: RecoveryStore(rootDirectory: directory.appendingPathComponent("Recovery"))
        )
        // Mit angeschlossener Ansicht zählen auch Trefferhervorhebung und
        // Neuzeichnen mit; die übrige Oberfläche misst dieser Test nicht.
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 900))
        store.attach(pdfView: view)
        try withExtendedLifetime(view) { try body(store, copy) }
    }

    private func measure(_ label: String, limit: Duration, _ work: () throws -> Void) rethrows {
        let duration = try ContinuousClock().measure(work)
        print("MESSUNG \(label): \(duration.formatted(.units(allowed: [.milliseconds], width: .narrow)))")
        #expect(duration < limit, "\(label) dauert zu lange")
    }
}
