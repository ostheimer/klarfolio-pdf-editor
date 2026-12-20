import Foundation
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

@Suite("Sicheres Speichern")
@MainActor
struct SafeSavingTests {
    private final class Workspace {
        let directory: URL
        let suiteName = "at.ostheimer.klarfoliopdf.SafeSaving.\(UUID().uuidString)"
        let preferences: UserDefaults

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("KlarfolioSafeSaving-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = try #require(UserDefaults(suiteName: suiteName))
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
            preferences.removePersistentDomain(forName: suiteName)
        }

        func copy(_ fixture: PDFTestFixture, as name: String = "Original.pdf") throws -> URL {
            let url = directory.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture.url, to: url)
            return url
        }

        var fileNames: [String] {
            get throws { try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() }
        }
    }

    private func openAndEdit(
        _ url: URL,
        in workspace: Workspace,
        writer: @escaping SafePDFWriter.DocumentWriter = { $0.write(to: $1) }
    ) -> PDFDocumentStore {
        let store = PDFDocumentStore(
            preferences: workspace.preferences,
            pdfWriter: SafePDFWriter(writeDocument: writer)
        )
        #expect(store.loadDocument(from: url))
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        #expect(store.isDirty)
        return store
    }

    @Test("Speichern ersetzt die Datei vollständig und lässt keine Reste liegen")
    func savesCompletely() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let store = openAndEdit(url, in: workspace)

        #expect(store.saveDocument())
        #expect(!store.isDirty)
        #expect(PDFDocument(url: url)?.pageCount == 4)
        #expect(try workspace.fileNames == ["Original.pdf"])

        // The open document must stay usable after its source was exchanged.
        store.addBlankPage()
        #expect(store.saveDocument())
        let reopened = try #require(PDFDocument(url: url))
        #expect(reopened.pageCount == 5)
        #expect(reopened.string?.contains("Klarfolio-Testwort") == true)
    }

    /// What PDFKit really does on a full disk: target deleted, `false` returned.
    @Test("Schreibfehler lässt das Original bytegleich und die Änderungen offen")
    func failedWriteKeepsOriginal() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let original = try Data(contentsOf: url)
        let store = openAndEdit(url, in: workspace) { _, target in
            try? FileManager.default.removeItem(at: target)
            return false
        }

        #expect(!store.saveDocument())
        #expect(store.isDirty && store.pageCount == 4)
        #expect(try Data(contentsOf: url) == original)
        #expect(try workspace.fileNames == ["Original.pdf"])
    }

    @Test("Abgeschnittene Ausgabe ersetzt das Original nicht, auch wenn PDFKit Erfolg meldet", arguments: [0, 200, 900])
    func truncatedOutputKeepsOriginal(length: Int) throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let original = try Data(contentsOf: url)
        let store = openAndEdit(url, in: workspace) { document, target in
            guard let data = document.dataRepresentation() else { return false }
            return (try? data.prefix(length).write(to: target)) != nil
        }

        #expect(!store.saveDocument())
        #expect(store.isDirty)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Fehlende Seiten in der Ausgabe ersetzen das Original nicht")
    func missingPagesKeepOriginal() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let original = try Data(contentsOf: url)
        let store = openAndEdit(url, in: workspace) { _, target in
            (try? FileManager.default.copyItem(at: PDFTestFixture.mergeTwoPages.url, to: target)) != nil
        }

        #expect(!store.saveDocument())
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Während des Schreibens liegt das Original unverändert am Platz")
    func originalStaysInPlaceWhileWriting() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let original = try Data(contentsOf: url)
        var seenWhileWriting: Data?
        var target: URL?
        let store = openAndEdit(url, in: workspace) { document, stagedURL in
            let didWrite = document.write(to: stagedURL)
            seenWhileWriting = try? Data(contentsOf: url)
            target = stagedURL
            return didWrite
        }

        #expect(store.saveDocument())
        #expect(seenWhileWriting == original)
        #expect(target != nil && target != url)
    }

    @Test("Rechte, Markierungen und Erstelldatum der Datei bleiben erhalten")
    func keepsFileMetadata() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o640, .creationDate: created], ofItemAtPath: url.path)
        let tag = Data("Rechnung".utf8)
        let didTag = tag.withUnsafeBytes { setxattr(url.path, "at.ostheimer.test", $0.baseAddress, tag.count, 0, 0) }
        #expect(didTag == 0)
        let store = openAndEdit(url, in: workspace)

        #expect(store.saveDocument())

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o640)
        #expect(attributes[.creationDate] as? Date == created)
        #expect(getxattr(url.path, "at.ostheimer.test", nil, 0, 0, 0) == tag.count)
    }

    @Test("Über eine Verknüpfung wird die Zieldatei ersetzt, nicht die Verknüpfung")
    func savesThroughSymbolicLink() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let link = workspace.directory.appendingPathComponent("Verknüpfung.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let store = openAndEdit(link, in: workspace)

        #expect(store.saveDocument())
        #expect(PDFDocument(url: url)?.pageCount == 4)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == url.path)
    }

    @Test("Eine schreibgeschützte Datei wird nicht umgangen")
    func respectsReadOnlyFile() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let original = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let store = openAndEdit(url, in: workspace)

        #expect(!store.saveDocument())
        #expect(store.isDirty)
        #expect(store.statusMessage.contains("schreibgeschützt"))
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Seiten exportieren überschreibt eine vorhandene Datei nur vollständig")
    func failedExportKeepsExistingTarget() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let target = try workspace.copy(.mergeTwoPages, as: "Vorhanden.pdf")
        let existing = try Data(contentsOf: target)
        let store = openAndEdit(url, in: workspace) { _, stagedURL in
            try? FileManager.default.removeItem(at: stagedURL)
            return false
        }

        #expect(!store.writePages(in: 0...0, to: target))
        #expect(try Data(contentsOf: target) == existing)
    }

    @Test("Großes Dokument und Formular überstehen mehrfaches Speichern", arguments: [
        PDFTestFixture.largeDocument, .formHeavy, .interactiveForm, .outlinedFourPages
    ])
    func repeatedSavesKeepContent(fixture: PDFTestFixture) throws {
        let workspace = try Workspace()
        let url = try workspace.copy(fixture)
        let source = try #require(PDFDocument(url: fixture.url))
        let store = PDFDocumentStore(preferences: workspace.preferences)
        #expect(store.loadDocument(from: url))
        store.setWorkspaceMode(.editing)
        for _ in 0..<3 {
            store.addNoteAnnotation()
            #expect(store.saveDocument())
        }

        let saved = try #require(PDFDocument(url: url))
        #expect(saved.pageCount == source.pageCount)
        func words(_ document: PDFDocument) -> [Substring] {
            (document.string ?? "").split(whereSeparator: \.isWhitespace)
        }
        #expect(words(saved) == words(source))
        let notes = saved.page(at: 0)?.annotations.filter { $0.type == "Text" }.count ?? 0
        let originalNotes = source.page(at: 0)?.annotations.filter { $0.type == "Text" }.count ?? 0
        #expect(notes == originalNotes + 3)
    }

    @Test("Scheitert der Austausch, bleibt immer eine Fassung des Originals erhalten")
    func failedReplacementNeverLosesOriginal() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioReplacement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("Original.pdf")
        try FileManager.default.copyItem(at: PDFTestFixture.searchableThreePages.url, to: target)
        let original = try Data(contentsOf: target)
        let document = try #require(PDFDocument(url: PDFTestFixture.mergeTwoPages.url))
        var displaced: URL?

        // The system names the place of the displaced original: it comes back.
        let reporting = SafePDFWriter(replaceOriginal: { old, new in
            let aside = new.deletingLastPathComponent().appendingPathComponent("beiseite.pdf")
            try FileManager.default.moveItem(at: old, to: aside)
            throw NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: ["NSFileOriginalItemLocationKey": aside])
        })
        #expect(throws: SafePDFWriter.Failure.replacementFailed) { try reporting.write(document, to: target) }
        #expect(try Data(contentsOf: target) == original)

        // It does not: the copies must survive the cleanup.
        let silent = SafePDFWriter(replaceOriginal: { old, new in
            let aside = new.deletingLastPathComponent().appendingPathComponent("beiseite.pdf")
            try FileManager.default.moveItem(at: old, to: aside)
            displaced = aside
            throw CocoaError(.fileWriteUnknown)
        })
        #expect(throws: SafePDFWriter.Failure.replacementFailed) { try silent.write(document, to: target) }
        let kept = try #require(displaced)
        #expect(try Data(contentsOf: kept) == original)
        try? FileManager.default.removeItem(at: kept.deletingLastPathComponent())
    }
}
