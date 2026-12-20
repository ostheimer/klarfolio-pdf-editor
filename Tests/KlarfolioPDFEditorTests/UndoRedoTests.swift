import AppKit
import Foundation
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

@Suite("Rückgängig und Wiederholen")
@MainActor
struct UndoRedoTests {
    /// Jede Änderung, die die App an einem PDF vornehmen kann.
    enum Action: String, CaseIterable {
        case blankPage, images, merge, deletePage, deleteLinkTarget, movePage, rotateRight, rotateLeft
        case crop, resetCrop
        case freeText, note, stamp, signature, webLink, pageLink, highlight, underline, strikeOut
        case editFreeText, editNote, editHighlight, editLink, moveAnnotation, dragAnnotation
        case deleteSelected, deleteLast
        case formText, formCheckbox

        var name: String {
            switch self {
            case .blankPage: "Leere Seite einfügen"
            case .images: "Bilder einfügen"
            case .merge: "PDF zusammenführen"
            case .deletePage, .deleteLinkTarget: "Seite löschen"
            case .movePage: "Seite verschieben"
            case .rotateRight, .rotateLeft: "Seite drehen"
            case .crop: "Seite zuschneiden"
            case .resetCrop: "Zuschnitt zurücksetzen"
            case .freeText: "Textfeld einfügen"
            case .note: "Notiz einfügen"
            case .stamp: "Stempel einfügen"
            case .signature: "Signaturfeld einfügen"
            case .webLink, .pageLink: "Link einfügen"
            case .highlight: "Hervorheben"
            case .underline: "Unterstreichen"
            case .strikeOut: "Durchstreichen"
            case .editFreeText: "Textfeld ändern"
            case .editNote: "Notiz ändern"
            case .editHighlight: "Hervorhebung ändern"
            case .editLink: "Link ändern"
            case .moveAnnotation, .dragAnnotation: "Anmerkung verschieben"
            case .deleteSelected: "Notiz löschen"
            case .deleteLast: "Anmerkung löschen"
            case .formText: "Formularfeld ausfüllen"
            case .formCheckbox: "Checkbox ändern"
            }
        }
    }

    @Test("Jede Änderung: ausführen, zurücknehmen, wiederholen, speichern, neu öffnen", arguments: Action.allCases)
    func roundTrip(_ action: Action) throws {
        let workspace = try Workspace()
        let store = workspace.store
        let original = try Self.fingerprint(of: #require(store.document))
        let originalFile = try workspace.written()
        #expect(store.undoName == nil)
        #expect(store.redoName == nil)

        try perform(action, in: workspace)
        let changed = try Self.fingerprint(of: #require(store.document))
        let changedFile = try workspace.written()
        #expect(changed != original)
        #expect(changedFile != originalFile)
        #expect(store.undoName == action.name)
        #expect(store.redoName == nil)
        #expect(store.isDirty)

        #expect(store.undoLastChange())
        #expect(try Self.fingerprint(of: #require(store.document)) == original)
        #expect(try workspace.written() == originalFile)
        #expect(!store.isDirty)
        #expect(store.undoName == nil)
        #expect(store.redoName == action.name)
        #expect(!store.undoLastChange())

        #expect(store.redoLastChange())
        #expect(try Self.fingerprint(of: #require(store.document)) == changed)
        #expect(store.isDirty)
        #expect(store.redoName == nil)
        #expect(store.saveDocument())
        #expect(!store.isDirty)
        #expect(try workspace.reopened() == changedFile)

        // Nach dem Speichern weicht ein Rückgängig wieder von der Datei ab.
        #expect(store.undoLastChange())
        #expect(store.isDirty)
        #expect(try Self.fingerprint(of: #require(store.document)) == original)
        #expect(store.saveDocument())
        #expect(try workspace.reopened() == originalFile)
        #expect(store.redoLastChange())
        #expect(store.isDirty)
    }

    @Test("Alle Änderungen nacheinander lassen sich einzeln zurücknehmen und wiederholen")
    func longSequence() throws {
        let workspace = try Workspace()
        let store = workspace.store
        var states = [try Self.fingerprint(of: #require(store.document))]
        // Der Zuschnitt wird auf der Seite zurückgesetzt, die vorher beschnitten war.
        for action in Action.allCases where action != .resetCrop && action != .deleteLinkTarget {
            try perform(action, in: workspace)
            states.append(try Self.fingerprint(of: #require(store.document)))
        }
        for _ in 0..<2 {
            for state in states.dropLast().reversed() {
                #expect(store.undoLastChange())
                #expect(try Self.fingerprint(of: #require(store.document)) == state)
            }
            #expect(!store.undoLastChange())
            #expect(!store.isDirty)
            for state in states.dropFirst() {
                #expect(store.redoLastChange())
                #expect(try Self.fingerprint(of: #require(store.document)) == state)
            }
            #expect(!store.redoLastChange())
            #expect(store.isDirty)
        }
    }

    @Test("Eine neue Änderung verwirft das Wiederholen, auch zum gespeicherten Stand")
    func newChangeDropsRedo() throws {
        let workspace = try Workspace()
        let store = workspace.store
        store.rotateCurrentPage(clockwise: true)
        #expect(store.saveDocument())
        #expect(store.undoLastChange())
        store.addNoteAnnotation()
        #expect(store.redoName == nil)
        #expect(!store.redoLastChange())
        // Der gespeicherte Stand ist nicht mehr erreichbar.
        #expect(store.undoLastChange())
        #expect(store.isDirty)
    }

    @Test("Beim Dokumentwechsel ist der Verlauf leer")
    func otherDocumentStartsEmpty() throws {
        let workspace = try Workspace()
        let store = workspace.store
        store.rotateCurrentPage(clockwise: true)
        store.addNoteAnnotation()
        #expect(store.undoLastChange())
        #expect(store.loadDocument(from: PDFTestFixture.searchableThreePages.url))
        store.setWorkspaceMode(.editing)
        #expect(store.undoName == nil)
        #expect(store.redoName == nil)
        #expect(!store.undoLastChange())
        #expect(!store.redoLastChange())
        #expect(store.pageCount == 3)
        #expect(!store.isDirty)

        // Verwerfen beim Schließen öffnet die Datei neu.
        store.rotateCurrentPage(clockwise: true)
        #expect(store.confirmClosingDocumentWindow())
        store.setWorkspaceMode(.editing)
        #expect(store.undoName == nil)
    }

    @Test("Ein neues PDF bleibt ungespeichert und verliert seine erste Seite nicht")
    func newDocument() throws {
        let blank = PDFDocumentStore()
        #expect(blank.createBlankDocument())
        blank.setWorkspaceMode(.editing)
        #expect(blank.undoName == nil)
        blank.addBlankPage()
        #expect(blank.undoLastChange())
        #expect(blank.pageCount == 1)
        #expect(blank.isDirty)

        let empty = PDFDocumentStore()
        empty.setWorkspaceMode(.editing)
        empty.addBlankPage()
        #expect(empty.pageCount == 1)
        #expect(empty.undoName == nil)
        #expect(!empty.undoLastChange())
        #expect(empty.isDirty)
    }

    @Test("Im Lesemodus und in geschützten PDFs ändert Rückgängig nichts")
    func protectionHolds() throws {
        let workspace = try Workspace()
        let store = workspace.store
        store.rotateCurrentPage(clockwise: true)
        store.addNoteAnnotation()
        #expect(store.undoLastChange())
        let state = try Self.fingerprint(of: #require(store.document))
        store.setWorkspaceMode(.reading)
        #expect(store.undoName == nil)
        #expect(store.redoName == nil)
        #expect(!store.undoLastChange())
        #expect(!store.redoLastChange())
        #expect(try Self.fingerprint(of: #require(store.document)) == state)
        // Der Verlauf überlebt einen Blick in den Lesemodus.
        store.setWorkspaceMode(.editing)
        #expect(store.undoName == "Seite drehen")
        #expect(store.redoName == "Notiz einfügen")

        for fixture in [PDFTestFixture.signed, .restricted, .formOnly] {
            #expect(store.loadDocument(from: fixture.url))
            store.setWorkspaceMode(.editing)
            store.rotateCurrentPage(clockwise: true)
            store.addNoteAnnotation()
            #expect(store.undoName == nil)
            #expect(!store.undoLastChange())
            #expect(!store.redoLastChange())
            #expect(!store.isDirty)
        }
    }

    @Test("Tippen in einem Feld ist ein Schritt; Zurücktippen hebt ihn auf")
    func typingIsOneStep() throws {
        let workspace = try Workspace()
        let store = workspace.store
        let field = try #require(store.formFields.first { $0.kind == .text })
        let start = field.textValue
        for text in ["A", "An", "Ann", "Anna"] { #expect(store.updateFormTextField(field.id, value: text)) }
        #expect(store.undoLastChange())
        #expect(store.formFields.first { $0.id == field.id }?.textValue == start)
        #expect(!store.isDirty)
        #expect(store.redoLastChange())
        #expect(store.formFields.first { $0.id == field.id }?.textValue == "Anna")

        // Nach dem Speichern beginnt ein neuer Schritt.
        #expect(store.saveDocument())
        #expect(store.updateFormTextField(field.id, value: "Annas"))
        #expect(store.isDirty)
        #expect(store.updateFormTextField(field.id, value: "Anna"))
        #expect(!store.isDirty)
        #expect(store.updateFormTextField(field.id, value: "Annab"))
        #expect(store.undoLastChange())
        #expect(store.formFields.first { $0.id == field.id }?.textValue == "Anna")
        #expect(!store.isDirty)
        #expect(store.undoLastChange())
        #expect(store.formFields.first { $0.id == field.id }?.textValue == start)
        #expect(store.isDirty)

        // Auch wenn ohne Unterbrechung weitergetippt wird.
        #expect(store.updateFormTextField(field.id, value: "B"))
        #expect(store.saveDocument())
        #expect(store.updateFormTextField(field.id, value: "Be"))
        #expect(store.isDirty)
        #expect(store.undoLastChange())
        #expect(store.formFields.first { $0.id == field.id }?.textValue == "B")
        #expect(!store.isDirty)
    }

    @Test("Vom Textfeld zurückgenommener Text lässt sich auch danach wiederholen")
    func typingSurvivesFurtherUndo() throws {
        let workspace = try Workspace()
        let store = workspace.store
        let field = try #require(store.formFields.first { $0.kind == .text })
        let start = field.textValue
        func value() -> String? { store.formFields.first { $0.id == field.id }?.textValue }
        func type(_ text: String) { #expect(store.updateFormTextField(field.id, value: text)) }
        /// Wie ⌘Z oder ⇧⌘Z im Textfeld selbst.
        func replay(_ text: String) { store.replayTyping { type(text) } }

        store.rotateCurrentPage(clockwise: true)
        type("Eins")
        type("Eins zwei")
        replay("Eins")
        replay(start)
        #expect(store.undoName == "Seite drehen")
        #expect(store.undoLastChange())
        #expect(!store.isDirty)
        #expect(!store.backUpUnsavedChanges())
        #expect(store.redoLastChange())
        #expect(value() == start)
        #expect(store.redoName == "Formularfeld ausfüllen")
        #expect(store.redoLastChange())
        #expect(value() == "Eins zwei")
        #expect(store.isDirty)
        #expect(store.backUpUnsavedChanges())
        #expect(store.redoName == nil)

        // Das Textfeld wiederholt selbst einen Teil, dann geht es am PDF weiter.
        #expect(store.undoLastChange())
        type("Eins")
        type("Eins zwei")
        replay(start)
        replay("Eins")
        #expect(store.undoLastChange())
        #expect(value() == start)
        #expect(store.redoLastChange())
        #expect(value() == "Eins zwei")

        // Speichern, während ein Teil zurückgenommen ist.
        #expect(store.undoLastChange())
        type("Eins")
        type("Eins zwei")
        replay("Eins")
        #expect(store.saveDocument())
        #expect(!store.isDirty)
        #expect(store.redoLastChange())
        #expect(value() == "Eins zwei")
        #expect(store.isDirty)
        #expect(store.undoLastChange())
        #expect(value() == "Eins")
        #expect(!store.isDirty)

        // Eine neue Änderung verwirft das Zurückgenommene.
        type("Eins drei")
        type("Eins drei vier")
        replay("Eins drei")
        store.rotateCurrentPage(clockwise: true)
        #expect(store.undoLastChange())
        #expect(store.undoLastChange())
        #expect(value() == "Eins")
        #expect(store.redoLastChange())
        #expect(value() == "Eins drei")

        // Von Hand bis zum Anfang gelöscht: nichts zu wiederholen.
        #expect(store.undoLastChange())
        type("Einsa")
        type("Eins")
        #expect(store.redoName == nil)
        #expect(!store.isDirty)

        // Im Feld zurück und wieder vor: Das Gelöschte kommt nicht von selbst wieder.
        replay("Einsa")
        replay("Eins")
        #expect(store.redoName == nil)
        #expect(!store.isDirty)
        replay("Einsa")
        #expect(store.undoLastChange())
        #expect(value() == "Eins")
        #expect(store.redoName == nil)
        #expect(!store.isDirty)

        // Teilweise zurückgenommen, dann das Feld verlassen.
        type("Eins a")
        type("Eins a b")
        replay("Eins a")
        #expect(store.redoName == "Formularfeld ausfüllen")
        #expect(store.redoLastChange())
        #expect(value() == "Eins a b")
        #expect(store.redoName == nil)
        #expect(store.undoLastChange())
        #expect(value() == "Eins a")
        #expect(store.undoLastChange())
        #expect(value() == "Eins")
        #expect(!store.isDirty)
        #expect(store.redoLastChange())
        #expect(store.redoLastChange())
        #expect(value() == "Eins a b")
    }

    @Test("Ein Ziehvorgang ist ein Schritt, zwei Ziehvorgänge sind zwei")
    func draggingIsOneStep() throws {
        let workspace = try Workspace()
        let store = workspace.store
        let (note, page) = try workspace.annotation(.text)
        store.selectAnnotation(note, on: page)
        let start = note.bounds
        func drag(_ offsets: [CGFloat]) {
            let from = note.bounds
            for (index, offset) in offsets.enumerated() {
                #expect(store.moveAnnotation(note, on: page, to: from.offsetBy(dx: offset, dy: 0), continuing: index > 0))
            }
        }
        drag([5, 10, 20])
        let middle = note.bounds
        drag([5, 10, 20])
        #expect(store.undoLastChange())
        #expect(note.bounds == middle)
        #expect(store.undoLastChange())
        #expect(note.bounds == start)
        #expect(!store.isDirty)

        // Zurück zum Ausgangspunkt und weiter: gehört nicht zum vorigen Schritt.
        drag([5, 10])
        drag([5, 0, 7])
        #expect(store.undoLastChange())
        #expect(note.bounds == start.offsetBy(dx: 10, dy: 0))
    }

    @Test("Persönliche Lesezeichen kommen mit ihrer Seite zurück")
    func bookmarksReturn() throws {
        let workspace = try Workspace()
        let store = workspace.store
        store.goToPage(store.pageCount - 1)
        store.toggleBookmarkForCurrentPage()
        let bookmarks = store.pageBookmarks
        #expect(bookmarks.count == 1)
        store.goToPage(1)
        store.deleteCurrentPage()
        #expect(store.pageBookmarks.isEmpty)
        #expect(store.undoLastChange())
        #expect(store.pageBookmarks == bookmarks)
        #expect(store.redoLastChange())
        #expect(store.pageBookmarks.isEmpty)
        #expect(store.undoLastChange())
        #expect(store.pageBookmarks == bookmarks)

        // Ebenso für eine eingefügte Seite, deren Einfügen zurückgenommen wird.
        store.goToPage(store.pageCount - 1)
        store.addBlankPage()
        store.toggleBookmarkForCurrentPage()
        #expect(store.pageBookmarks.count == 2)
        #expect(store.undoLastChange())
        #expect(store.pageBookmarks == bookmarks)
        #expect(store.redoLastChange())
        #expect(store.pageBookmarks.count == 2)
    }

    @Test("Sicherung: zurück zum gespeicherten Stand löscht sie, danach entsteht sie neu")
    func recoveryFollowsUndo() throws {
        let workspace = try Workspace()
        let store = workspace.store
        store.rotateCurrentPage(clockwise: true)
        #expect(store.backUpUnsavedChanges())
        #expect(workspace.hasBackup)
        #expect(store.undoLastChange())
        #expect(!workspace.hasBackup)
        #expect(!store.backUpUnsavedChanges())
        #expect(store.redoLastChange())
        #expect(store.backUpUnsavedChanges())
        #expect(workspace.hasBackup)
        #expect(store.saveDocument())
        #expect(!workspace.hasBackup)
        #expect(store.undoLastChange())
        #expect(store.isDirty)
        #expect(store.backUpUnsavedChanges())
        #expect(workspace.hasBackup)
    }

    @Test("Auswahl und Inspektor folgen einer zurückgenommenen Änderung")
    func selectionFollows() throws {
        let workspace = try Workspace()
        let store = workspace.store
        let (text, page) = try workspace.annotation(.freeText)
        store.selectAnnotation(text, on: page)
        let contents = store.selectedAnnotationText
        store.selectedAnnotationText = "Neu"
        store.applySelectedAnnotationEdits()
        #expect(store.undoLastChange())
        #expect(store.selectedAnnotation === text)
        #expect(store.selectedAnnotationText == contents)
        #expect(store.redoLastChange())
        #expect(store.selectedAnnotationText == "Neu")
        #expect(page.annotations.contains { $0 === store.selectedAnnotation })

        store.removeSelectedAnnotation()
        #expect(store.undoLastChange())
        #expect(!store.hasSelectedAnnotation)

        store.addNoteAnnotation()
        #expect(store.hasSelectedAnnotation)
        #expect(store.undoLastChange())
        #expect(!store.hasSelectedAnnotation)

        // Eine Seite mit der Auswahl verschwindet.
        store.addBlankPage()
        store.addStamp(text: "Test")
        #expect(store.undoLastChange())
        store.selectAnnotation(nil)
        #expect(store.undoLastChange())
        #expect(!store.hasSelectedAnnotation)
    }

    @Test("Zurückgenommene Änderungen sehen aus wie vorher",
          arguments: [Action.editFreeText, .editNote, .editHighlight, .deleteSelected, .rotateRight, .crop])
    func appearanceReturns(_ action: Action) throws {
        let workspace = try Workspace()
        let store = workspace.store
        // Gezeichnet wird die gespeicherte Fassung: In einer offenen Ansicht
        // umrandet PDFKit jede wieder eingefügte Notiz hauchdünn.
        func images() throws -> [Data] {
            let copy = workspace.directory.appendingPathComponent("\(UUID().uuidString).pdf")
            #expect(store.document?.write(to: copy) == true)
            let document = try #require(PDFDocument(url: copy))
            return try (0..<document.pageCount).map {
                try #require(document.page(at: $0)?.thumbnail(of: CGSize(width: 900, height: 900), for: .cropBox)
                    .tiffRepresentation)
            }
        }
        let before = try images()
        try perform(action, in: workspace)
        #expect(try images() != before)
        #expect(store.undoLastChange())
        #expect(try images() == before)
    }

    enum FormPageChange: CaseIterable { case edit, editNote, delete, deleteTarget }

    /// PDFKit trägt ein entferntes und wieder eingefügtes Textfeld nicht mehr
    /// ins Formular ein; auf der Seite sieht man davon nichts.
    @Test("Formularfelder bleiben im Formular, wenn Anmerkungen davor geändert werden", arguments: FormPageChange.allCases)
    func formStaysComplete(_ change: FormPageChange) throws {
        let workspace = try Workspace()
        let store = workspace.store
        try Self.formBehindAnnotations.write(to: workspace.file)
        #expect(store.loadDocument(from: workspace.file))
        store.setWorkspaceMode(.editing)
        let names = ["Name", "Ort", "Zusage"]
        #expect(try Self.formFieldNames(in: workspace.file) == names)
        let original = try workspace.written().sorted()

        func perform() throws {
            switch change {
            case .edit, .editNote, .delete:
                let (annotation, page) = try workspace.annotation(change == .editNote ? .text : .highlight)
                store.selectAnnotation(annotation, on: page)
                store.selectedAnnotationText = "Geändert"
                change == .delete ? store.removeSelectedAnnotation() : store.applySelectedAnnotationEdits()
            case .deleteTarget:
                store.goToPage(1)
                store.deleteCurrentPage()
            }
        }
        try perform()
        let changed = try workspace.written()
        #expect(changed.sorted() != original)
        if change == .editNote {
            // Auch das zugehörige Popup zeigt den neuen Text.
            #expect(!changed.contains { $0.contains("Notiztext") })
        }
        #expect(store.saveDocument())
        #expect(try Self.formFieldNames(in: workspace.file) == names)
        #expect(store.undoLastChange())
        #expect(try workspace.written().sorted() == original)
        #expect(store.saveDocument())
        #expect(try Self.formFieldNames(in: workspace.file) == names)
        #expect(store.redoLastChange())
        // Die Reihenfolge gegenüber den Formularfeldern darf sich ändern.
        #expect(try workspace.written().sorted() == changed.sorted())
        #expect(store.saveDocument())
        #expect(try Self.formFieldNames(in: workspace.file) == names)
    }

    // MARK: - Hilfen

    /// Zwei Seiten; auf der ersten stehen Markierung, Notiz und Link in der
    /// Liste vor den Formularfeldern.
    private static var formBehindAnnotations: Data {
        let objects = [
            "<</Type/Catalog/Pages 2 0 R/AcroForm<</Fields[5 0 R 6 0 R 7 0 R]/DA(/Helv 12 Tf 0 g)/DR<</Font<</Helv 12 0 R>>>>>>>>",
            "<</Type/Pages/Kids[3 0 R 4 0 R]/Count 2>>",
            "<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 800]/Annots[8 0 R 9 0 R 10 0 R 11 0 R 5 0 R 6 0 R 7 0 R]>>",
            "<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 800]>>",
            "<</Type/Annot/Subtype/Widget/FT/Tx/T(Name)/V(Alt)/DA(/Helv 12 Tf 0 g)/Rect[50 100 250 120]/F 4/P 3 0 R>>",
            "<</Type/Annot/Subtype/Widget/FT/Tx/T(Ort)/DA(/Helv 12 Tf 0 g)/Rect[50 200 250 220]/F 4/P 3 0 R>>",
            "<</Type/Annot/Subtype/Widget/FT/Btn/T(Zusage)/V/Off/AS/Off/Rect[50 150 70 170]/F 4/P 3 0 R/AP<</N<</Ja 13 0 R/Off 13 0 R>>>>>>",
            "<</Type/Annot/Subtype/Highlight/Rect[50 690 300 750]/QuadPoints[50 750 300 750 50 690 300 690]/C[1 1 0]/Contents(Marke)/F 4/P 3 0 R>>",
            "<</Type/Annot/Subtype/Text/Rect[400 700 424 724]/Contents(Notiztext)/C[1 1 0]/Popup 10 0 R/F 4/P 3 0 R>>",
            "<</Type/Annot/Subtype/Popup/Rect[430 650 580 720]/Parent 9 0 R>>",
            "<</Type/Annot/Subtype/Link/Rect[50 50 100 70]/Border[0 0 0]/Dest[4 0 R/XYZ 0 800 0]/P 3 0 R>>",
            "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>",
            "<</Type/XObject/Subtype/Form/BBox[0 0 20 20]/Length 0>>stream\n\nendstream",
        ]
        var pdf = "%PDF-1.7\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let start = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        pdf += offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        pdf += "trailer<</Size \(objects.count + 1)/Root 1 0 R>>\nstartxref\n\(start)\n%%EOF"
        return Data(pdf.utf8)
    }

    /// Das Formularverzeichnis der Datei, gelesen ohne PDFKit.
    private static func formFieldNames(in url: URL) throws -> [String] {
        let document = try #require(CGPDFDocument(url as CFURL))
        var form: CGPDFDictionaryRef?, fields: CGPDFArrayRef?
        guard let catalog = document.catalog, CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &fields), let fields else { return [] }
        return (0..<CGPDFArrayGetCount(fields)).compactMap { index in
            var field: CGPDFDictionaryRef?, name: CGPDFStringRef?
            guard CGPDFArrayGetDictionary(fields, index, &field), let field,
                  CGPDFDictionaryGetString(field, "T", &name), let name else { return nil }
            return CGPDFStringCopyTextString(name) as String?
        }.sorted()
    }

    private func perform(_ action: Action, in workspace: Workspace) throws {
        let store = workspace.store
        func select(_ subtype: PDFAnnotationSubtype) throws {
            let (annotation, page) = try workspace.annotation(subtype)
            store.selectAnnotation(annotation, on: page)
        }
        func selectText() throws {
            let page = try #require(store.document?.page(at: 1))
            store.goToPage(1)
            let length = try #require(page.string).utf16.count
            workspace.view.setCurrentSelection(page.selection(for: NSRange(location: 0, length: min(12, length))), animate: false)
        }
        func crop(_ change: (PDFCropSession) -> CGRect) throws {
            let session = try #require(store.beginPageCrop())
            #expect(store.applyPageCrop(change(session), session: session))
        }

        switch action {
        case .blankPage: store.addBlankPage()
        case .images: #expect(store.importImages(from: [workspace.image, workspace.image]) == 2)
        case .merge: #expect(store.mergeDocuments(from: [PDFTestFixture.mergeTwoPages.url]) == 2)
        case .deletePage:
            store.goToPage(1)
            store.deleteCurrentPage()
        case .deleteLinkTarget:
            let links = try workspace.internalLinkCount()
            #expect(links > 0)
            store.goToPage(2)
            store.deleteCurrentPage()
            #expect(try workspace.internalLinkCount() == 0)
        case .movePage:
            store.goToPage(0)
            store.moveCurrentPage(by: 1)
        case .rotateRight: store.rotateCurrentPage(clockwise: true)
        case .rotateLeft: store.rotateCurrentPage(clockwise: false)
        case .crop:
            store.goToPage(0)
            try crop { $0.originalCrop.insetBy(dx: 36, dy: 48) }
        case .resetCrop:
            store.goToPage(3)
            try crop { $0.geometry.mediaBox }
        case .freeText: store.addFreeTextAnnotation()
        case .note: store.addNoteAnnotation()
        case .stamp: store.addStamp(text: "Genehmigt")
        case .signature: store.addSignaturePlaceholder()
        case .webLink:
            workspace.view.clearSelection()
            store.linkTargetMode = .website
            store.linkURLString = "https://example.com/neu"
            store.addLinkAnnotation()
        case .pageLink:
            workspace.view.clearSelection()
            store.linkTargetMode = .page
            store.linkDestinationPage = 2
            store.addLinkAnnotation()
        case .highlight: try selectText(); store.addMarkupAnnotation(.highlight)
        case .underline: try selectText(); store.addMarkupAnnotation(.underline)
        case .strikeOut: try selectText(); store.addMarkupAnnotation(.strikeOut)
        case .editFreeText, .editNote, .editHighlight:
            try select(action == .editFreeText ? .freeText : action == .editNote ? .text : .highlight)
            store.selectedAnnotationText = "Bearbeitet"
            store.fontSize = 24
            store.annotationColor = .red
            store.applySelectedAnnotationEdits()
        case .editLink:
            try select(.link)
            store.linkTargetMode = .website
            store.linkURLString = "https://example.com/geaendert"
            store.applySelectedAnnotationEdits()
        case .moveAnnotation:
            try select(.text)
            store.moveSelectedAnnotationBy(x: 12, y: -8)
        case .dragAnnotation:
            try select(.freeText)
            let annotation = try #require(store.selectedAnnotation), page = try #require(annotation.page)
            let start = annotation.bounds
            for step in 1...5 {
                #expect(store.moveAnnotation(annotation, on: page, to: start.offsetBy(dx: CGFloat(step) * 3, dy: 5),
                                             continuing: step > 1))
            }
        case .deleteSelected:
            try select(.text)
            store.removeSelectedAnnotation()
        case .deleteLast:
            store.goToPage(0)
            store.removeLastAnnotationOnCurrentPage()
        case .formText:
            let field = try #require(store.formFields.first { $0.kind == .text })
            #expect(store.updateFormTextField(field.id, value: "Ausgefüllt"))
        case .formCheckbox:
            let field = try #require(store.formFields.first { $0.kind == .checkbox })
            #expect(store.updateFormCheckbox(field.id, isOn: !field.isChecked))
        }
    }

    /// Alles, was die App an einem PDF ändern kann, in lesbarer Form.
    private static func fingerprint(of document: PDFDocument) -> [String] {
        func target(_ destination: PDFDestination?) -> String {
            guard let page = destination?.page else { return "-" }
            return "S\(document.index(for: page))"
        }
        func box(_ rect: CGRect) -> String {
            [rect.minX, rect.minY, rect.width, rect.height].map { String(format: "%.1f", $0) }.joined(separator: ",")
        }
        var lines: [String] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            lines.append("Seite \(index): \(page.rotation) \(box(page.bounds(for: .cropBox))) \(page.string?.prefix(60) ?? "")")
            for annotation in page.annotations {
                var parts = [annotation.type ?? "?", box(annotation.bounds), annotation.contents ?? ""]
                if annotation.hasSubtype(.widget) {
                    parts += [annotation.fieldName ?? "", annotation.widgetStringValue ?? "",
                              "\(annotation.buttonWidgetState.rawValue)"]
                }
                if annotation.hasSubtype(.link) {
                    parts += [annotation.url?.absoluteString ?? "", target(annotation.destination)]
                }
                if annotation.hasSubtype(.freeText) {
                    parts.append("\(annotation.font?.pointSize ?? 0)")
                }
                if let color = annotation.color.usingColorSpace(.deviceRGB) {
                    parts.append(String(format: "%.2f %.2f %.2f", color.redComponent, color.greenComponent, color.blueComponent))
                }
                lines.append("  " + parts.joined(separator: " | "))
            }
        }
        func outline(_ item: PDFOutline, _ depth: Int) {
            for index in 0..<item.numberOfChildren {
                guard let child = item.child(at: index) else { continue }
                lines.append("Gliederung \(depth) \(child.label ?? "") \(target(child.destination))")
                outline(child, depth + 1)
            }
        }
        if let root = document.outlineRoot { outline(root, 0) }
        return lines
    }

    /// Ein gespeichertes und neu geöffnetes PDF mit Text, Gliederung, Formular,
    /// Zuschnitt, internen Links und fertigen Anmerkungen.
    @MainActor
    private final class Workspace {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioUndo-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "at.ostheimer.klarfoliopdf.Undo.\(UUID().uuidString)"
        let preferences: UserDefaults
        let store: PDFDocumentStore
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 900))
        let file: URL
        let image: URL

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            file = directory.appendingPathComponent("Start.pdf")
            image = directory.appendingPathComponent("Bild.png")
            preferences = try #require(UserDefaults(suiteName: suiteName))
            store = PDFDocumentStore(
                preferences: preferences,
                unsavedChangesDecisionProvider: { _ in .discard },
                recovery: RecoveryStore(rootDirectory: directory.appendingPathComponent("Recovery"))
            )
            try Self.writeImage(to: image)
            try FileManager.default.copyItem(at: PDFTestFixture.outlinedFourPages.url, to: file)

            store.attach(pdfView: view)
            #expect(store.loadDocument(from: file))
            store.setWorkspaceMode(.editing)
            #expect(store.mergeDocuments(from: [PDFTestFixture.interactiveForm.url]) > 0)
            store.goToPage(3)
            let session = try #require(store.beginPageCrop())
            #expect(store.applyPageCrop(session.originalCrop.insetBy(dx: 20, dy: 20), session: session))
            store.goToPage(0)
            store.addFreeTextAnnotation(text: "Textfeld")
            store.moveSelectedAnnotationBy(x: -80, y: 200)
            store.linkTargetMode = .page
            store.linkDestinationPage = 3
            store.addLinkAnnotation()
            let page = try #require(store.currentPage)
            let highlight = PDFAnnotation(bounds: CGRect(x: 80, y: 300, width: 120, height: 18), forType: .highlight, withProperties: nil)
            highlight.color = NSColor.systemYellow.withAlphaComponent(0.45)
            page.addAnnotation(highlight)
            store.addNoteAnnotation()
            store.moveSelectedAnnotationBy(x: 100, y: -150)
            #expect(store.saveDocument())
            #expect(store.loadDocument(from: file))
            store.setWorkspaceMode(.editing)
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
            preferences.removePersistentDomain(forName: suiteName)
        }

        var hasBackup: Bool {
            let root = directory.appendingPathComponent("Recovery")
            let found = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL]
            return found?.contains { $0.pathExtension == "pdf" } ?? false
        }

        func annotation(_ subtype: PDFAnnotationSubtype) throws -> (PDFAnnotation, PDFPage) {
            let document = try #require(store.document)
            for index in 0..<document.pageCount {
                if let page = document.page(at: index),
                   let annotation = page.annotations.first(where: { $0.hasSubtype(subtype) }) {
                    return (annotation, page)
                }
            }
            throw CocoaError(.featureUnsupported)
        }

        func internalLinkCount() throws -> Int {
            let document = try #require(store.document)
            return (0..<document.pageCount).flatMap { document.page(at: $0)?.annotations ?? [] }
                .filter { $0.hasSubtype(.link) && $0.url == nil }.count
        }

        /// Der jetzige Stand, wie er nach Schreiben und Öffnen aussieht.
        func written() throws -> [String] {
            let copy = directory.appendingPathComponent("\(UUID().uuidString).pdf")
            #expect(store.document?.write(to: copy) == true)
            return UndoRedoTests.fingerprint(of: try #require(PDFDocument(url: copy)))
        }

        func reopened() throws -> [String] {
            UndoRedoTests.fingerprint(of: try #require(PDFDocument(url: file)))
        }

        private static func writeImage(to url: URL) throws {
            let image = NSImage(size: NSSize(width: 40, height: 30), flipped: false) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
                return true
            }
            let data = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?
                .representation(using: .png, properties: [:]))
            try data.write(to: url)
        }
    }
}
