import AppKit
import Foundation
import KlarfolioPDFTestFixtures
import PDFKit
import Testing
@testable import KlarfolioPDFEditor

@Suite("Sicherung ungespeicherter Änderungen")
@MainActor
struct RecoveryTests {
    private final class Workspace {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KlarfolioRecovery-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "at.ostheimer.klarfoliopdf.Recovery.\(UUID().uuidString)"
        let preferences: UserDefaults
        var recoveryRoot: URL { directory.appendingPathComponent("Recovery", isDirectory: true) }

        init() throws {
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

        var sessions: [URL] {
            (try? FileManager.default.contentsOfDirectory(
                at: recoveryRoot, includingPropertiesForKeys: nil
            )) ?? []
        }

        @MainActor
        func makeStore(
            decision: PDFDocumentStore.UnsavedChangesDecision = .cancel,
            writer: SafePDFWriter = SafePDFWriter()
        ) -> (store: PDFDocumentStore, recovery: RecoveryStore) {
            let recovery = RecoveryStore(rootDirectory: recoveryRoot, writer: writer)
            let store = PDFDocumentStore(
                preferences: preferences,
                unsavedChangesDecisionProvider: { _ in decision },
                recovery: recovery
            )
            return (store, recovery)
        }

        /// Dropping the stores releases the lock without cleaning up, just as
        /// the system does when a process is killed.
        @MainActor
        func crashAfterEditing(_ url: URL?) throws {
            let (store, _) = makeStore()
            if let url {
                #expect(store.loadDocument(from: url))
            } else {
                #expect(store.createBlankDocument())
            }
            store.setWorkspaceMode(.editing)
            store.addBlankPage()
            #expect(store.backUpUnsavedChanges())
        }
    }

    @Test("Nach einem Absturz ist die Änderung da und das Original bytegleich")
    func restoresAfterCrash() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        let original = try Data(contentsOf: url)
        try workspace.crashAfterEditing(url)

        let (store, recovery) = workspace.makeStore()
        let pending = try #require(recovery.pending().first)
        #expect(pending.info.displayName == "Original.pdf")
        #expect(pending.info.originalPath == url.path)
        #expect(store.restore(pending))

        #expect(store.pageCount == 4)
        #expect(store.document?.string?.contains("Klarfolio-Testwort") == true)
        #expect(store.isDirty)
        #expect(store.workspaceMode == .reading)
        #expect(store.documentTitle == "Original.pdf")
        // No file: Save must ask and can never silently replace the original.
        #expect(store.fileURL == nil)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Wiederhergestelltes bleibt gesichert, auch bei einem zweiten Absturz")
    func survivesSecondCrash() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
        do {
            let (store, recovery) = workspace.makeStore()
            #expect(store.restore(try #require(recovery.pending().first)))
            #expect(recovery.pending().isEmpty)
        }

        let (store, recovery) = workspace.makeStore()
        #expect(recovery.pending().count == 1)
        #expect(store.restore(try #require(recovery.pending().first)))
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        #expect(store.backUpUnsavedChanges())
        #expect(workspace.sessions.count == 1)
        #expect(store.pageCount == 5)
    }

    @Test("Speichern löscht die Sicherung")
    func savingRemovesBackup() throws {
        let workspace = try Workspace()
        let (store, _) = workspace.makeStore()
        #expect(store.loadDocument(from: try workspace.copy(.searchableThreePages)))
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        #expect(store.backUpUnsavedChanges())
        #expect(workspace.sessions.count == 1)

        #expect(store.saveDocument())
        #expect(workspace.sessions.isEmpty)
        #expect(!store.backUpUnsavedChanges())
    }

    @Test("Fehlgeschlagenes Speichern behält die Sicherung")
    func failedSaveKeepsBackup() throws {
        let workspace = try Workspace()
        let recovery = RecoveryStore(rootDirectory: workspace.recoveryRoot)
        let store = PDFDocumentStore(
            preferences: workspace.preferences,
            pdfWriter: SafePDFWriter(writeDocument: { _, _ in false }),
            recovery: recovery
        )
        #expect(store.loadDocument(from: try workspace.copy(.searchableThreePages)))
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        #expect(store.backUpUnsavedChanges())

        #expect(!store.saveDocument())
        #expect(workspace.sessions.count == 1)
    }

    @Test("Verwerfen beim Schließen löscht die Sicherung, Abbrechen behält sie")
    func discardOnCloseRemovesBackup() throws {
        for (decision, remaining) in [(PDFDocumentStore.UnsavedChangesDecision.discard, 0), (.cancel, 1)] {
            let workspace = try Workspace()
            let (store, _) = workspace.makeStore(decision: decision)
            #expect(store.loadDocument(from: try workspace.copy(.searchableThreePages)))
            store.setWorkspaceMode(.editing)
            store.addBlankPage()
            #expect(store.backUpUnsavedChanges())

            _ = DocumentWindowObserver.Coordinator(store: store).windowShouldClose(NSWindow())
            #expect(workspace.sessions.count == remaining)
        }
    }

    @Test("Verwerfen beim Öffnen, bei Neu und beim Beenden löscht die Sicherung")
    func otherDiscardsRemoveBackup() throws {
        let actions: [(PDFDocumentStore, URL) -> Void] = [
            { store, other in #expect(store.loadDocument(from: other)) },
            { store, _ in #expect(store.createBlankDocument()) },
            { store, _ in
                let delegate = AppDelegate(windowPresenter: nil)
                delegate.register(documentStore: store)
                #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
            }
        ]
        for action in actions {
            let workspace = try Workspace()
            let (store, _) = workspace.makeStore(decision: .discard)
            let other = try workspace.copy(.mergeTwoPages, as: "Anderes.pdf")
            #expect(store.loadDocument(from: try workspace.copy(.searchableThreePages)))
            store.setWorkspaceMode(.editing)
            store.addBlankPage()
            #expect(store.backUpUnsavedChanges())

            action(store, other)
            #expect(workspace.sessions.isEmpty)
        }
    }

    @Test("Verworfene Sicherungen werden nicht noch einmal angeboten")
    func removedBackupIsGone() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
        let (_, recovery) = workspace.makeStore()
        recovery.remove(try #require(recovery.pending().first))
        #expect(recovery.pending().isEmpty && workspace.sessions.isEmpty)
    }

    @Test("Die Sicherung einer noch laufenden App wird nicht angeboten oder gelöscht")
    func ignoresRunningSession() throws {
        let workspace = try Workspace()
        let (running, _) = workspace.makeStore()
        #expect(running.createBlankDocument())
        running.setWorkspaceMode(.editing)
        running.addBlankPage()
        #expect(running.backUpUnsavedChanges())

        let (_, second) = workspace.makeStore()
        #expect(second.pending().isEmpty)
        #expect(workspace.sessions.count == 1)
    }

    @Test("Geschützte und unveränderte PDFs werden nie gesichert", arguments: [
        PDFTestFixture.password, .restricted, .formOnly, .assemblyOnly, .commentOnly, .signed
    ])
    func neverBacksUpProtectedDocuments(fixture: PDFTestFixture) throws {
        let workspace = try Workspace()
        let recovery = RecoveryStore(rootDirectory: workspace.recoveryRoot)
        let store = PDFDocumentStore(
            preferences: workspace.preferences,
            passwordProvider: { _, _ in "klarfolio-test-open" },
            recovery: recovery
        )
        #expect(store.loadDocument(from: fixture.url))
        store.setWorkspaceMode(.editing)
        #expect(!store.backUpUnsavedChanges())
        // Even a wrongly set flag must not write decrypted contents to disk.
        store.isDirty = true
        #expect(!store.backUpUnsavedChanges())
        #expect(workspace.sessions.isEmpty)
    }

    @Test("Scheitert eine neue Sicherung, bleibt die vorherige brauchbar")
    func failedBackupKeepsPreviousOne() throws {
        let workspace = try Workspace()
        var fails = false
        do {
            let (store, _) = workspace.makeStore(writer: SafePDFWriter(writeDocument: { document, url in
                document.write(to: url) && !fails
            }))
            #expect(store.loadDocument(from: try workspace.copy(.searchableThreePages)))
            store.setWorkspaceMode(.editing)
            store.addBlankPage()
            #expect(store.backUpUnsavedChanges())
            store.addBlankPage()
            fails = true
            #expect(!store.backUpUnsavedChanges())
        }

        let (store, recovery) = workspace.makeStore()
        #expect(store.restore(try #require(recovery.pending().first)))
        #expect(store.pageCount == 4)
    }

    @Test("Beschädigte Reste werden entfernt statt angeboten")
    func removesUnusableLeftovers() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
        let session = try #require(workspace.sessions.first)
        for file in try FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: nil)
        where file.pathExtension == "pdf" {
            try Data("%PDF-1.4".utf8).write(to: file)
        }

        #expect(workspace.makeStore().recovery.pending().isEmpty)
        #expect(workspace.sessions.isEmpty)
    }

    @Test("Was gerade nicht lesbar ist, wird weder angeboten noch gelöscht", arguments: ["pdf", "json"])
    func keepsUnreadableBackup(fileExtension: String) throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
        let session = try #require(workspace.sessions.first)
        let file = try #require(FileManager.default.contentsOfDirectory(
            at: session, includingPropertiesForKeys: nil
        ).first { $0.pathExtension == fileExtension })

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(workspace.makeStore().recovery.pending().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(workspace.makeStore().recovery.pending().count == 1)
    }

    @Test("Ein unbekanntes Format wird behalten, ein halb gelöschter Rest entfernt")
    func distinguishesUnknownFromIncomplete() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
        let session = try #require(workspace.sessions.first)
        let record = session.appendingPathComponent("info.json")
        try Data("{\"version\":99}".utf8).write(to: record)
        #expect(workspace.makeStore().recovery.pending().isEmpty)
        #expect(workspace.sessions.count == 1)

        try FileManager.default.removeItem(at: record)
        try FileManager.default.removeItem(at: session.appendingPathComponent("lock"))
        #expect(workspace.makeStore().recovery.pending().isEmpty)
        #expect(workspace.sessions.isEmpty)
    }

    @Test("Wurde das Original nach dem Absturz geändert, warnt der Hinweis und schlägt einen anderen Namen vor")
    func recognisesNewerOriginal() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        try workspace.crashAfterEditing(url)
        let (_, recovery) = workspace.makeStore()
        let info = try #require(recovery.pending().first).info
        #expect(info.original == .unchanged)
        #expect(info.suggestedFileName == "Original.pdf")
        #expect(RecoveryPrompt.message(for: info).hasSuffix("Das Original ist unverändert."))

        do {
            let (later, _) = workspace.makeStore()
            #expect(later.loadDocument(from: url))
            later.setWorkspaceMode(.editing)
            later.addBlankPage()
            #expect(later.saveDocument())
        }
        #expect(info.original == .changed)
        #expect(info.suggestedFileName == "Original (wiederhergestellt).pdf")
        #expect(RecoveryPrompt.message(for: info).hasSuffix("Achtung: Das Original wurde inzwischen geändert."))

        try FileManager.default.removeItem(at: url)
        #expect(info.original == .missing)
    }

    @Test("Bei einer Verknüpfung zählt die Änderung der Datei dahinter")
    func recognisesChangeBehindSymbolicLink() throws {
        let workspace = try Workspace()
        let target = try workspace.copy(.searchableThreePages)
        let link = workspace.directory.appendingPathComponent("Verknüpfung.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try workspace.crashAfterEditing(link)
        let info = try #require(workspace.makeStore().recovery.pending().first).info
        #expect(info.original == .unchanged)

        try Data(contentsOf: PDFTestFixture.mergeTwoPages.url).write(to: target)
        #expect(info.original == .changed)
    }

    @Test("Ändert sich die Datei während einer Rückfrage beim Öffnen, gilt das Original als geändert")
    func recordsStateBeforeQuestions() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        do {
            let store = PDFDocumentStore(
                preferences: workspace.preferences,
                unsavedChangesDecisionProvider: { _ in
                    try? Data(contentsOf: PDFTestFixture.mergeTwoPages.url).write(to: url)
                    return .discard
                },
                recovery: RecoveryStore(rootDirectory: workspace.recoveryRoot)
            )
            #expect(store.createBlankDocument())
            store.isDirty = true
            #expect(store.loadDocument(from: url))
            store.setWorkspaceMode(.editing)
            store.addBlankPage()
            #expect(store.backUpUnsavedChanges())
        }
        #expect(try #require(workspace.makeStore().recovery.pending().first).info.original == .changed)
    }

    @Test("Während ein Dokument geöffnet wird, wartet die Frage")
    func waitsForOpeningDocument() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
        var offer: (() -> Bool)?
        var offeredWhileOpening: Bool?
        let store = PDFDocumentStore(
            preferences: workspace.preferences,
            passwordProvider: { _, _ in
                offeredWhileOpening = offer?()
                return nil
            },
            recovery: RecoveryStore(rootDirectory: workspace.recoveryRoot)
        )
        var questions = 0
        offer = { store.offerRecovery { _ in questions += 1; return .later } }
        #expect(!store.loadDocument(from: PDFTestFixture.password.url))
        #expect(offeredWhileOpening == false && questions == 0)
        #expect(offer?() == true && questions == 1)
        offer = nil
    }

    @Test("Wird der Sicherungsordner von außen gelöscht, legt die nächste Sicherung ihn neu an")
    func survivesRemovedFolder() throws {
        let workspace = try Workspace()
        let (store, _) = workspace.makeStore()
        #expect(store.createBlankDocument())
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        #expect(store.backUpUnsavedChanges())
        try FileManager.default.removeItem(at: workspace.recoveryRoot)
        #expect(store.backUpUnsavedChanges())
        #expect(workspace.sessions.count == 1)
    }

    @Test("Eigenes Speichern vor dem Absturz gilt nicht als fremde Änderung")
    func savingUpdatesOriginalState() throws {
        let workspace = try Workspace()
        let url = try workspace.copy(.searchableThreePages)
        do {
            let (store, _) = workspace.makeStore()
            #expect(store.loadDocument(from: url))
            store.setWorkspaceMode(.editing)
            store.addBlankPage()
            #expect(store.saveDocument())
            store.addBlankPage()
            #expect(store.backUpUnsavedChanges())
        }
        #expect(try #require(workspace.makeStore().recovery.pending().first).info.original == .unchanged)
    }

    @Test("Wiederherstellen, Verwerfen und Später wirken wie beschriftet")
    func appliesDecision() throws {
        for (decision, pages, remaining) in [(RecoveryDecision.restore, 4, 1), (.discard, 0, 0), (.later, 0, 1)] {
            let workspace = try Workspace()
            try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages))
            do {
                let (store, _) = workspace.makeStore()
                var questions = 0
                store.offerRecovery { _ in
                    questions += 1
                    return decision
                }
                #expect(questions == 1)
                #expect(store.pageCount == pages)
                #expect(store.isDirty == (decision == .restore))
            }
            #expect(workspace.sessions.count == remaining)
        }
    }

    @Test("Nach Wiederherstellen bleiben ältere Sicherungen für den nächsten Start")
    func keepsOlderBackups() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(try workspace.copy(.searchableThreePages, as: "Alt.pdf"))
        try workspace.crashAfterEditing(try workspace.copy(.mergeTwoPages, as: "Neu.pdf"))
        let (store, recovery) = workspace.makeStore()
        var asked: [String] = []
        store.offerRecovery { asked.append($0.displayName); return .restore }
        #expect(asked == ["Neu.pdf"])
        #expect(store.documentTitle == "Neu.pdf")
        #expect(recovery.pending().map(\.info.displayName) == ["Alt.pdf"])
    }

    @Test("Die App fragt je Start nur einmal, ohne Sicherung gar nicht")
    func offersOncePerLaunch() throws {
        let workspace = try Workspace()
        let (store, _) = workspace.makeStore()
        var scheduled = 0
        let delegate = AppDelegate(windowPresenter: nil, scheduleRecoveryOffer: { work in
            scheduled += 1
            work()
        })
        delegate.register(documentStore: store)
        delegate.register(documentStore: store)
        #expect(scheduled == 1)
        store.offerRecovery { _ in
            Issue.record("Ohne Sicherung darf keine Frage kommen")
            return .later
        }
    }

    @Test("Der Hinweis nennt Dokument und Zeitpunkt verständlich")
    func describesBackup() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Vienna"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 15)))
        func message(hoursAgo: Double, name: String = "Muster.pdf") -> String {
            RecoveryPrompt.message(
                for: RecoveryInfo(
                    displayName: name, originalPath: nil,
                    savedAt: now.addingTimeInterval(-hoursAgo * 3_600), pageCount: 1, currentPageIndex: 0
                ),
                now: now, calendar: calendar
            )
        }
        #expect(message(hoursAgo: 5.5) == "Klarfolio wurde unerwartet beendet. Deine Änderungen an „Muster.pdf“ "
            + "sind gesichert, Stand heute um 09:30 Uhr.")
        #expect(message(hoursAgo: 24).contains("Stand gestern um 15:00 Uhr"))
        #expect(message(hoursAgo: 72).contains("Stand 17.12.2026 um 15:00 Uhr"))
        let long = message(hoursAgo: 1, name: String(repeating: "Vertrag ", count: 40) + "Ende.pdf")
        #expect(long.contains("Ende.pdf“") && long.count < 190)
    }

    @Test("Sicherungen sind nur für den Benutzer lesbar und von Time Machine ausgenommen")
    func keepsBackupPrivate() throws {
        let workspace = try Workspace()
        try workspace.crashAfterEditing(nil)
        let root = workspace.recoveryRoot
        #expect(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int == 0o700)
        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try #require(workspace.makeStore().recovery.pending().first).info.displayName == "Unbenannt.pdf")
    }

    @Test("Mehrere Abstürze: die neueste Sicherung kommt zuerst")
    func listsNewestFirst() throws {
        let workspace = try Workspace()
        // Enough of them that the random directory order cannot match by chance.
        let names = (1...6).map { "\($0).pdf" }
        for name in names {
            try workspace.crashAfterEditing(try workspace.copy(.mergeTwoPages, as: name))
        }
        #expect(workspace.makeStore().recovery.pending().map(\.info.displayName) == names.reversed())
    }

    @Test("Die Sicherung läuft nach einer Änderung von selbst")
    func backsUpAutomatically() async throws {
        let workspace = try Workspace()
        let (store, _) = workspace.makeStore()
        #expect(store.createBlankDocument())
        store.setWorkspaceMode(.editing)
        store.addBlankPage()
        #expect(workspace.sessions.isEmpty)
        for _ in 0..<60 where workspace.sessions.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(workspace.sessions.count == 1)
    }

    @Test("Der Zeitplan wartet auf eine Pause, aber nicht beliebig lange")
    func scheduleWaitsForPause() {
        var schedule = RecoverySchedule()
        let start = Date(timeIntervalSince1970: 0)
        #expect(schedule.change(at: start) == 2)
        #expect(schedule.change(at: start.addingTimeInterval(10)) == 2)
        #expect(schedule.change(at: start.addingTimeInterval(19)) == 1)
        #expect(schedule.change(at: start.addingTimeInterval(25)) == 0)

        // A backup that takes a second must not run every few seconds.
        schedule.finished(duration: 1)
        #expect(schedule.change(at: start) == 5)
        #expect(schedule.change(at: start.addingTimeInterval(48)) == 2)
    }
}
