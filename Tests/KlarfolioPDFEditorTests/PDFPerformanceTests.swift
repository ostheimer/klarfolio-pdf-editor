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

    @Test("Rückgängig bleibt bei 600 Seiten schnell und klein")
    func undoInLargeDocument() throws {
        try withStore(.largeDocument) { store, copy in
            #expect(store.loadDocument(from: copy))
            store.setWorkspaceMode(.editing)
            // Blättern allein füllt PDFKits eigenen Zwischenspeicher.
            let memoryUnused = footprint()
            for step in 0..<100 { store.goToPage(step * 5) }
            reportMemory("600 Seiten: nur blättern", since: memoryUnused)
            let memoryBefore = footprint()
            measure("600 Seiten: 100 Änderungen", limit: .seconds(60)) {
                for step in 0..<100 {
                    store.goToPage(step * 5)
                    switch step % 4 {
                    case 0: store.rotateCurrentPage(clockwise: true)
                    case 1: store.deleteCurrentPage()
                    case 2: store.addNoteAnnotation()
                    default: store.moveCurrentPage(by: 1)
                    }
                }
            }
            reportMemory("600 Seiten: 100 Schritte im Verlauf", since: memoryBefore)
            #expect(store.pageCount == 575)
            measure("600 Seiten: 100-mal Rückgängig", limit: .seconds(60)) {
                while store.undoLastChange() {}
            }
            #expect(store.pageCount == 600)
            #expect(!store.isDirty)
            measure("600 Seiten: 100-mal Wiederholen", limit: .seconds(60)) {
                while store.redoLastChange() {}
            }
            #expect(store.pageCount == 575)
            reportMemory("600 Seiten: nach Rückgängig und Wiederholen", since: memoryBefore)
        }
    }

    @Test("Rückgängig bleibt bei 600 Formularfeldern schnell und klein")
    func undoInFormHeavyDocument() throws {
        try withStore(.formHeavy) { store, copy in
            #expect(store.loadDocument(from: copy))
            store.setWorkspaceMode(.editing)
            let fields = store.formFields.filter { $0.kind == .text }
            let memoryBefore = footprint()
            for field in fields { #expect(store.updateFormTextField(field.id, value: "Wert \(field.name)")) }
            reportMemory("600 Felder: 300 Schritte im Verlauf", since: memoryBefore)
            var steps = 0
            measure("600 Felder: 300-mal Rückgängig", limit: .seconds(60)) {
                while store.undoLastChange() { steps += 1 }
            }
            #expect(steps == 300)
            #expect(!store.isDirty)
            #expect(store.formFields.filter { $0.kind == .text }.map(\.textValue) == fields.map(\.textValue))
        }
    }

    private func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// Nur zur Auskunft: Andere Tests laufen im selben Prozess mit.
    private func reportMemory(_ label: String, since start: Int) {
        print("MESSUNG \(label): \((footprint() - start) / 1_048_576) MB mehr Speicher")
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
