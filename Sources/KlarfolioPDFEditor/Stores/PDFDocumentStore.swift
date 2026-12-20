import AppKit
import CryptoKit
import os
import PDFKit
import UniformTypeIdentifiers

@MainActor
final class PDFDocumentStore: ObservableObject {
    static let workspaceModeDefaultsKey = "at.ostheimer.klarfoliopdf.workspaceMode"
    static let readingPositionDefaultsPrefix = "at.ostheimer.klarfoliopdf.readingPosition."
    static let pageBookmarksDefaultsPrefix = "at.ostheimer.klarfoliopdf.pageBookmarks."

    enum UnsavedChangesDecision {
        case save
        case discard
        case cancel
    }

    private let preferences: UserDefaults
    private let unsavedChangesDecisionProvider: ((PDFDocumentStore) -> UnsavedChangesDecision)?
    private let saveChangesHandler: ((PDFDocumentStore) -> Bool)?
    private let passwordProvider: ((URL, Bool) -> String?)?
    private let pdfWriter: SafePDFWriter
    private let recovery: RecoveryStore?
    private var recoverySchedule = RecoverySchedule()
    private var recoveryTimer: Timer?
    private let recoveryRetryDelay: TimeInterval = 30
    /// The file as it was when it was opened or last saved here.
    private var savedFileState: FileState?
    /// Set while a restored backup has not been saved to a file yet.
    @Published private(set) var restoredFrom: RecoveryInfo?
    private var formAnnotations: [String: PDFAnnotation] = [:]
    private var activeReadingDocumentIdentifier: String?
    private var isRestoringReadingState = false
    private var history = PDFChangeHistory()
    private var isReplayingTyping = false

    @Published private(set) var workspaceMode: PDFWorkspaceMode {
        didSet {
            preferences.set(workspaceMode.rawValue, forKey: Self.workspaceModeDefaultsKey)
        }
    }
    @Published var document: PDFDocument? {
        didSet { protection = document.map(PDFDocumentProtection.init(document:)) ?? PDFDocumentProtection() }
    }
    @Published private(set) var protection = PDFDocumentProtection()
    @Published var fileURL: URL?
    @Published var currentPageIndex = 0 {
        didSet {
            persistCurrentReadingPosition()
        }
    }
    @Published var selectedTool: PDFInteractionTool = .select
    @Published var sidebarPanel: SidebarPanel = .pages
    @Published var annotationColor: AnnotationSwatch = .yellow
    @Published var fontSize = 16.0
    @Published var layoutMode: PageLayoutMode = .singleContinuous
    @Published var searchText = ""
    @Published var searchResultCount = 0
    @Published var zoomPercent = 100
    @Published var isDirty = false {
        didSet {
            // Saved or discarded: nothing is left that a crash could cost.
            if !isDirty {
                history.markSaved()
                discardRecoveryBackup()
                adoptBookmarksForFile()
            }
        }
    }
    @Published var statusMessage = "Bereit"
    @Published var revision = 0
    @Published private(set) var documentOutline: [PDFOutlineItem] = []
    @Published private(set) var pageBookmarks: [PDFPageBookmark] = []
    /// The bookmarks that fit the file as it was last saved. Only these are
    /// stored, so they are right after Discard and after a crash.
    private var fileBookmarks: [PDFPageBookmark] = []
    /// The pages of that file, to tell them from pages not saved yet.
    private var filePages: [PDFPage] = []
    /// Bookmarks on pages not saved yet. Their number may belong to a deleted
    /// page of the file, whose bookmark must not be touched.
    private var unsavedPageBookmarks: Set<Int> = []
    @Published private(set) var formFields: [PDFFormField] = []
    @Published private(set) var selectedAnnotation: PDFAnnotation?
    @Published private(set) var selectedAnnotationPageIndex: Int?
    @Published var selectedAnnotationText = ""
    @Published var linkTargetMode: PDFLinkTargetMode = .website
    @Published var linkURLString = "https://"
    @Published var linkDestinationPage = 1
    @Published var extractionStartPage = 1
    @Published var extractionEndPage = 1

    weak var pdfView: PDFView?
    private var isOpeningDocument = false

    func canPerform(_ operation: PDFOperation) -> Bool {
        if operation != .save && operation != .copy && operation != .print,
           workspaceMode != .editing { return false }
        guard let document else { return operation == .assemblePages && workspaceMode == .editing }
        return !document.isLocked && protection.allows(operation)
    }

    func fileDropAction(for urls: [URL]) -> PDFFileDropAction? {
        let action = PDFFileDropAction.resolve(urls, workspaceMode: workspaceMode)
        if case .importImages = action, !canPerform(.assemblePages) { return nil }
        return action
    }

    @discardableResult
    func requirePermission(_ operation: PDFOperation) -> Bool {
        guard canPerform(operation) else {
            statusMessage = protection.readOnlyReason
                ?? (workspaceMode == .reading && operation != .save && operation != .copy && operation != .print
                    ? "Diese Aktion benötigt den Bearbeitungsmodus."
                    : "Die PDF-Berechtigungen erlauben diese Aktion nicht.")
            return false
        }
        return true
    }

    func canEditAnnotation(_ annotation: PDFAnnotation, on page: PDFPage) -> Bool {
        canPerform(.annotate) && page.document === document
            && page.annotations.contains(where: { $0 === annotation })
            && !annotation.hasSubtype(.widget) && !annotation.hasSubtype(.popup)
    }

    /// The view must never mutate bounds before this central check. With
    /// `continuing`, the move belongs to the same drag or held key as the last
    /// one and is undone together with it.
    @discardableResult
    func moveAnnotation(
        _ annotation: PDFAnnotation, on page: PDFPage, to bounds: CGRect, continuing: Bool = false
    ) -> Bool {
        guard canEditAnnotation(annotation, on: page), annotation === selectedAnnotation,
              bounds.origin.x.isFinite, bounds.origin.y.isFinite else { return false }
        let constrained = constrainedAnnotationBounds(bounds, on: page)
        guard constrained != annotation.bounds else { return false }
        let previousBounds = annotation.bounds
        let previousDate = annotation.modificationDate
        let date = Date()
        annotation.bounds = constrained
        annotation.modificationDate = date
        pdfView?.annotationsChanged(on: page)
        record(.moveAnnotation(annotation, on: page, from: previousBounds, to: constrained,
                               previousDate: previousDate, date: date),
               name: "Anmerkung verschieben", merging: continuing)
        markChanged("Anmerkung verschoben")
        return true
    }

    init(
        preferences: UserDefaults = .standard,
        unsavedChangesDecisionProvider: ((PDFDocumentStore) -> UnsavedChangesDecision)? = nil,
        saveChangesHandler: ((PDFDocumentStore) -> Bool)? = nil,
        passwordProvider: ((URL, Bool) -> String?)? = nil,
        pdfWriter: SafePDFWriter = SafePDFWriter(),
        recovery: RecoveryStore? = nil
    ) {
        self.preferences = preferences
        self.unsavedChangesDecisionProvider = unsavedChangesDecisionProvider
        self.saveChangesHandler = saveChangesHandler
        self.passwordProvider = passwordProvider
        self.pdfWriter = pdfWriter
        self.recovery = recovery
        workspaceMode = .reading
    }

    func setWorkspaceMode(_ mode: PDFWorkspaceMode) {
        guard workspaceMode != mode else {
            return
        }

        workspaceMode = mode

        if mode == .reading {
            clearAnnotationSelection()
            selectedTool = .select
        }
    }

    func toggleWorkspaceMode() {
        setWorkspaceMode(workspaceMode == .reading ? .editing : .reading)
    }

    var hasDocument: Bool {
        document != nil
    }

    var pageCount: Int {
        document?.pageCount ?? 0
    }

    var isCurrentPageBookmarked: Bool {
        pageBookmarks.contains { $0.pageIndex == currentPageIndex }
    }

    var documentTitle: String {
        if fileURL == nil, let restoredFrom {
            return restoredFrom.displayName
        }
        return PDFUtilities.displayName(for: fileURL)
    }

    var currentPage: PDFPage? {
        if let page = pdfView?.currentPage, page.document === document {
            return page
        }

        guard let document, currentPageIndex >= 0, currentPageIndex < document.pageCount else {
            return nil
        }

        return document.page(at: currentPageIndex)
    }

    var currentPageSizeLabel: String {
        PDFUtilities.pageSizeLabel(for: currentPage)
    }

    var hasSelectedAnnotation: Bool {
        selectedAnnotation != nil
    }

    var selectedAnnotationIsLink: Bool {
        guard let selectedAnnotation else {
            return false
        }

        return selectedAnnotation.hasSubtype(.link)
    }

    var selectedAnnotationTypeTitle: String {
        guard let annotation = selectedAnnotation, let type = annotation.type else {
            return "Keine Auswahl"
        }

        if annotation.hasSubtype(.freeText) { return "Textfeld" }
        if annotation.hasSubtype(.text) { return "Notiz" }
        if annotation.hasSubtype(.highlight) { return "Hervorhebung" }
        if annotation.hasSubtype(.underline) { return "Unterstreichung" }
        if annotation.hasSubtype(.strikeOut) { return "Durchstreichung" }
        if annotation.hasSubtype(.link) { return "Link" }
        if annotation.hasSubtype(.stamp) { return "Stempel" }
        if annotation.hasSubtype(.ink) { return "Zeichnung" }
        if annotation.hasSubtype(.square) { return "Rechteck" }
        if annotation.hasSubtype(.circle) { return "Ellipse" }
        return type
    }

    func attach(pdfView: PDFView) {
        self.pdfView = pdfView
        configure(pdfView)
        pdfView.document = document
        goToPage(currentPageIndex)
        syncFromPDFView(pdfView)
    }

    func configure(_ pdfView: PDFView) {
        pdfView.autoScales = true
        pdfView.displayMode = layoutMode.pdfDisplayMode
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        if #unavailable(macOS 15) {
            pdfView.enableDataDetectors = true
        }
        pdfView.backgroundColor = .windowBackgroundColor
    }

    func openDocument() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "PDF-Datei öffnen"

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        loadDocument(from: url)
    }

    @discardableResult
    func loadDocument(from url: URL) -> Bool {
        guard !isOpeningDocument else { return false }
        isOpeningDocument = true
        defer { isOpeningDocument = false }
        let previousDocument = document
        let previousRevision = revision
        // Before reading and before any question, which may stay open long.
        let fileState = FileState(path: url.path)
        guard let pdfDocument = PDFDocument(url: url) else {
            statusMessage = "Die Datei konnte nicht geöffnet werden."
            return false
        }

        var retry = false
        while pdfDocument.isLocked {
            // The password lives only in this loop iteration and the secure
            // native input; never in Published state, preferences or logs.
            let enteredPassword: String?
            if let passwordProvider { enteredPassword = passwordProvider(url, retry) }
            else { enteredPassword = presentPasswordAlert(for: url, retry: retry) }
            guard let password = enteredPassword else {
                statusMessage = "Öffnen abgebrochen"
                return false
            }
            _ = pdfDocument.unlock(withPassword: password)
            retry = true
        }
        guard document === previousDocument, revision == previousRevision,
              pdfDocument.pageCount > 0 else { return false }

        guard confirmDiscardingUnsavedChanges() else {
            return false
        }

        guard document === previousDocument else { return false }
        setDocument(pdfDocument, url: url, dirty: false, fileState: fileState)
        setWorkspaceMode(.reading)
        statusMessage = "\(url.lastPathComponent) geöffnet"
        return true
    }

    private func presentPasswordAlert(for url: URL, retry: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = retry ? "Das Passwort ist nicht korrekt." : "Passwortgeschütztes PDF"
        alert.informativeText = "Gib das Passwort für „\(url.lastPathComponent)“ ein."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        field.placeholderString = "Passwort"
        field.setAccessibilityIdentifier("documentPassword.input")
        alert.accessoryView = field
        alert.addButton(withTitle: "Öffnen")
        alert.addButton(withTitle: "Abbrechen")
        alert.buttons[0].setAccessibilityIdentifier("documentPassword.open")
        alert.buttons[1].setAccessibilityIdentifier("documentPassword.cancel")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = field
        defer { field.stringValue = "" }
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    @discardableResult
    func createBlankDocument() -> Bool {
        guard confirmDiscardingUnsavedChanges() else {
            return false
        }

        setDocument(PDFUtilities.blankDocument(), url: nil, dirty: true)
        statusMessage = "Neues PDF erstellt"
        return true
    }

    @discardableResult
    func saveDocument() -> Bool {
        guard requirePermission(.save) else { return false }
        guard let document else {
            return false
        }

        if let fileURL {
            guard replaceFile(at: fileURL, with: document) else { return false }
            savedFileState = FileState(path: fileURL.path)
            isDirty = false
            UndoMenuModel.forgetTyping()
            statusMessage = "\(fileURL.lastPathComponent) gespeichert"
            return true
        }

        return saveDocumentAs()
    }

    @discardableResult
    func saveDocumentAs() -> Bool {
        guard requirePermission(.save) else { return false }
        guard let document else {
            return false
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = documentTitle
        if fileURL == nil, let restoredFrom {
            panel.nameFieldStringValue = restoredFrom.suggestedFileName
            if let originalPath = restoredFrom.originalPath {
                panel.directoryURL = URL(fileURLWithPath: originalPath).deletingLastPathComponent()
            }
        }
        panel.message = "PDF sichern"

        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }

        guard self.document === document else { return false }
        return saveDocument(as: url)
    }

    /// The part after the save panel.
    @discardableResult
    func saveDocument(as url: URL) -> Bool {
        guard let document, requirePermission(.save) else { return false }
        guard replaceFile(at: url, with: document) else { return false }
        fileURL = url
        savedFileState = FileState(path: url.path)
        if let restoredFrom, let originalPath = restoredFrom.originalPath,
           readingIdentifier(for: URL(fileURLWithPath: originalPath)) == readingIdentifier(for: url) {
            applyBookmarkChanges(from: restoredFrom, for: readingIdentifier(for: url))
        }
        restoredFrom = nil
        activateReadingState(for: url, document: document)
        persistCurrentReadingPosition()
        isDirty = false
        UndoMenuModel.forgetTyping()
        statusMessage = "\(url.lastPathComponent) gespeichert"
        return true
    }

    private func replaceFile(at url: URL, with document: PDFDocument) -> Bool {
        do {
            try pdfWriter.write(document, to: url)
            return true
        } catch SafePDFWriter.Failure.destinationIsReadOnly {
            statusMessage = "Das PDF konnte nicht gespeichert werden: Die Datei ist schreibgeschützt."
        } catch {
            statusMessage = "Das PDF konnte nicht gespeichert werden."
        }
        return false
    }

    @discardableResult
    func confirmDiscardingUnsavedChanges() -> Bool {
        guard document != nil, isDirty else {
            return true
        }

        let decision = unsavedChangesDecisionProvider?(self) ?? presentUnsavedChangesAlert()

        switch decision {
        case .save:
            let didSave = saveChangesHandler?(self) ?? saveDocument()
            return didSave && !isDirty
        case .discard:
            return true
        case .cancel:
            return false
        }
    }

    /// Closing a window leaves the app and this shared store running, so a
    /// chosen „Verwerfen“ must really drop the changes here: otherwise the
    /// next window shows them again and Save would still write them.
    func confirmClosingDocumentWindow() -> Bool {
        guard confirmDiscardingUnsavedChanges() else {
            return false
        }

        // Still dirty after approval means the user chose to discard.
        if document != nil, isDirty {
            revertToSavedState()
        }
        return true
    }

    private func revertToSavedState() {
        // Only unprotected PDFs can be edited, so a file that now needs a
        // password or cannot be read has no saved state to return to.
        let fileState = fileURL.flatMap { FileState(path: $0.path) }
        if let fileURL,
           let savedDocument = PDFDocument(url: fileURL),
           !savedDocument.isLocked,
           savedDocument.pageCount > 0 {
            setDocument(savedDocument, url: fileURL, dirty: false, fileState: fileState)
        } else {
            setDocument(nil, url: nil, dirty: false)
        }
        setWorkspaceMode(.reading)
        statusMessage = "Änderungen verworfen"
    }

    // MARK: - Backup of unsaved changes

    private func scheduleRecoveryBackup(minimumDelay: TimeInterval = 0) {
        guard recovery != nil else { return }
        let delay = max(minimumDelay, recoverySchedule.change(at: Date()))
        recoveryTimer?.invalidate()
        // Default mode only: never during scrolling, dragging or a dialog.
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.backUpUnsavedChanges() }
        }
    }

    /// Never touches the original. Protected PDFs cannot become dirty; the
    /// check keeps decrypted contents out of the backup in any case.
    @discardableResult
    func backUpUnsavedChanges() -> Bool {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        guard let recovery, let document, isDirty, document.pageCount > 0,
              !protection.isEncrypted, protection.allows(.save) else {
            return false
        }

        let started = Date()
        do {
            try recovery.save(document, info: RecoveryInfo(
                displayName: documentTitle,
                originalPath: fileURL?.path ?? restoredFrom?.originalPath,
                originalState: fileURL == nil ? restoredFrom?.originalState : savedFileState,
                savedAt: started,
                pageCount: document.pageCount,
                currentPageIndex: currentPageIndex,
                bookmarks: fileURL == nil ? restoredFrom?.bookmarks : pageBookmarks,
                originalBookmarks: fileURL == nil ? restoredFrom?.originalBookmarks : fileBookmarks
            ))
            recoverySchedule.finished(duration: Date().timeIntervalSince(started))
            return true
        } catch {
            recoverySchedule.finished(duration: Date().timeIntervalSince(started))
            // For example a full disk. No document details in the log.
            scheduleRecoveryBackup(minimumDelay: recoveryRetryDelay)
            Logger(subsystem: "at.ostheimer.klarfoliopdf", category: "recovery")
                .error("Backup of unsaved changes failed")
            return false
        }
    }

    /// Also called when the app quits regularly.
    func discardRecoveryBackup() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        recoverySchedule.reset()
        recovery?.discardCurrent()
    }

    /// Shows a backup as an unsaved document. It has no file on purpose: the
    /// original is only replaced when the user chooses it while saving.
    @discardableResult
    func restore(_ pending: RecoveryStore.Pending) -> Bool {
        guard let recovery, !isOpeningDocument else { return false }
        guard let restored = recovery.document(of: pending),
              !restored.isLocked, restored.pageCount > 0 else {
            statusMessage = "Die gesicherten Änderungen konnten nicht geöffnet werden."
            return false
        }
        guard confirmDiscardingUnsavedChanges() else { return false }

        setDocument(restored, url: nil, dirty: true)
        recovery.adopt(pending)
        restoredFrom = pending.info
        setWorkspaceMode(.reading)
        goToPage(min(max(pending.info.currentPageIndex, 0), restored.pageCount - 1))
        statusMessage = "\(pending.info.displayName) wiederhergestellt"
        return true
    }

    /// Offers backups of an unexpectedly ended session, newest first. Only
    /// one document is open at a time, so restoring one keeps the others for
    /// the next start, just like „Später“.
    /// Returns false while a document is being opened: then ask again later.
    @discardableResult
    func offerRecovery(decide: @MainActor (RecoveryInfo) -> RecoveryDecision = RecoveryPrompt.ask) -> Bool {
        guard let recovery else { return true }
        guard !isOpeningDocument else { return false }
        for pending in recovery.pending() {
            switch decide(pending.info) {
            case .restore:
                restore(pending)
                return true
            case .discard:
                recovery.remove(pending)
            case .later:
                return true
            }
        }
        return true
    }

    private func presentUnsavedChangesAlert() -> UnsavedChangesDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Möchtest du die Änderungen an „\(documentTitle)“ speichern?"
        alert.informativeText = "Wenn du die Änderungen nicht speicherst, gehen sie verloren."
        alert.addButton(withTitle: "Speichern")
        alert.addButton(withTitle: "Verwerfen")
        alert.addButton(withTitle: "Abbrechen")
        alert.buttons[0].setAccessibilityIdentifier("documentSafety.save")
        alert.buttons[1].setAccessibilityIdentifier("documentSafety.discard")
        alert.buttons[2].setAccessibilityIdentifier("documentSafety.cancel")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[2].keyEquivalent = "\u{1b}"

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .save
        case .alertSecondButtonReturn:
            return .discard
        default:
            return .cancel
        }
    }

    func addBlankPage() {
        guard requirePermission(.assemblePages) else { return }
        let createsDocument = document == nil
        ensureDocument()
        guard let document, let page = PDFUtilities.blankPage() else {
            return
        }

        let insertionIndex = min(currentPageIndex + 1, document.pageCount)
        document.insert(page, at: insertionIndex)
        if !createsDocument {
            record(.insertPages([page], at: insertionIndex), name: "Leere Seite einfügen")
        }
        markChanged("Leere Seite eingefügt", refreshDocumentOutline: true)
        goToPage(insertionIndex)
    }

    func importImagesAsPages() {
        guard requirePermission(.assemblePages) else { return }
        let expectedDocument = document
        let expectedRevision = revision
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Bilder als PDF-Seiten einfügen"

        guard panel.runModal() == .OK, !panel.urls.isEmpty else {
            return
        }

        guard document === expectedDocument, revision == expectedRevision else { return }
        importImages(from: panel.urls)
    }

    @discardableResult
    func importImages(from urls: [URL]) -> Int {
        guard requirePermission(.assemblePages) else { return 0 }
        guard !urls.isEmpty else {
            return 0
        }

        let createsDocument = document == nil
        ensureDocument()
        guard let document else {
            return 0
        }

        let firstInsertedIndex = document.pageCount
        var insertedPages: [PDFPage] = []

        for url in urls {
            guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else {
                continue
            }

            document.insert(page, at: document.pageCount)
            insertedPages.append(page)
        }

        let inserted = insertedPages.count
        if inserted > 0 {
            if !createsDocument {
                record(.insertPages(insertedPages, at: firstInsertedIndex),
                       name: inserted == 1 ? "Bild einfügen" : "Bilder einfügen")
            }
            markChanged("\(inserted) Bildseiten eingefügt", refreshDocumentOutline: true)
            goToPage(firstInsertedIndex)
        } else {
            statusMessage = "Keine lesbaren Bilder gefunden."
        }

        return inserted
    }

    func mergePDFs() {
        guard requirePermission(.assemblePages) else { return }
        let expectedDocument = document
        let expectedRevision = revision
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "PDFs zusammenführen"

        guard panel.runModal() == .OK, !panel.urls.isEmpty else {
            return
        }

        guard document === expectedDocument, revision == expectedRevision else { return }
        _ = mergeDocuments(from: panel.urls)
    }

    @discardableResult
    func mergeDocuments(from urls: [URL]) -> Int {
        guard requirePermission(.assemblePages), !urls.isEmpty else { return 0 }
        // Prepare every source before changing the destination. Protected sources
        // are not rewritten as unprotected pages or partially imported.
        var pages: [PDFPage] = []
        var preparedSources: [PDFDocument] = []
        for url in urls {
            guard let source = PDFDocument(url: url),
                  PDFDocumentProtection(document: source).allows(.exportPages), source.pageCount > 0 else {
                statusMessage = "Zusammenführen abgebrochen: Eine Quelle ist geschützt oder nicht lesbar."
                return 0
            }
            let prepared = PDFDocument()
            var copiedPages: [(source: PDFPage, copy: PDFPage)] = []
            for index in 0..<source.pageCount {
                guard let original = source.page(at: index),
                      let copy = original.copy() as? PDFPage else { return 0 }
                prepared.insert(copy, at: prepared.pageCount)
                copiedPages.append((original, copy))
                pages.append(copy)
            }
            // Keep each original alive until its destinations refer to the
            // corresponding copied pages, never to another source or target page.
            remapInternalLinks(in: copiedPages, sourceDocument: source, sourceRange: 0...(source.pageCount - 1))
            preparedSources.append(prepared)
        }
        let createsDocument = document == nil
        ensureDocument()
        guard let document else {
            return 0
        }

        let firstInsertedIndex = document.pageCount
        let inserted = pages.count
        withExtendedLifetime(preparedSources) {
            for page in pages { document.insert(page, at: document.pageCount) }
        }

        if inserted > 0 {
            if !createsDocument {
                record(.insertPages(pages, at: firstInsertedIndex), name: "PDF zusammenführen")
            }
            markChanged("\(inserted) Seiten zusammengeführt", refreshDocumentOutline: true)
            goToPage(firstInsertedIndex)
        } else {
            statusMessage = "Keine PDF-Seiten gefunden."
        }
        return inserted
    }

    func extractPages() {
        guard requirePermission(.exportPages) else { return }
        let expectedRevision = revision
        guard let document else {
            return
        }

        let startIndex = extractionStartPage - 1
        let endIndex = extractionEndPage - 1
        guard startIndex >= 0,
              endIndex >= startIndex,
              endIndex < document.pageCount,
              let extractedDocument = documentByCopyingPages(in: startIndex...endIndex) else {
            statusMessage = "Bitte einen gültigen Seitenbereich wählen."
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = exportName(
            suffix: startIndex == endIndex
                ? "Seite-\(startIndex + 1)"
                : "Seiten-\(startIndex + 1)-\(endIndex + 1)"
        )
        panel.message = "Ausgewählte Seiten als neues PDF sichern"

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        guard self.document === document, revision == expectedRevision else { return }
        _ = writePages(in: startIndex...endIndex, to: url, preparedDocument: extractedDocument)
    }

    func useCurrentPageForExtraction() {
        let pageNumber = min(max(currentPageIndex + 1, 1), max(pageCount, 1))
        extractionStartPage = pageNumber
        extractionEndPage = pageNumber
    }

    func splitDocumentAfterCurrentPage() {
        guard requirePermission(.exportPages) else { return }
        let expectedRevision = revision
        guard let document, document.pageCount > 1 else {
            statusMessage = "Zum Teilen werden mindestens zwei Seiten benötigt."
            return
        }

        let splitIndex = min(max(currentPageIndex, 0), document.pageCount - 1)
        guard splitIndex < document.pageCount - 1,
              let firstPart = documentByCopyingPages(in: 0...splitIndex),
              let secondPart = documentByCopyingPages(in: (splitIndex + 1)...(document.pageCount - 1)) else {
            statusMessage = "Nach der letzten Seite kann das Dokument nicht geteilt werden."
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Auswählen"
        panel.message = "Zielordner für die beiden PDF-Teile auswählen"

        guard panel.runModal() == .OK, let directoryURL = panel.url else {
            return
        }

        let baseName = fileURL?.deletingPathExtension().lastPathComponent ?? "Dokument"
        let firstURL = directoryURL.appendingPathComponent("\(baseName)-Teil-1.pdf")
        let secondURL = directoryURL.appendingPathComponent("\(baseName)-Teil-2.pdf")

        guard confirmOverwriteIfNeeded([firstURL, secondURL]) else {
            statusMessage = "Teilen abgebrochen"
            return
        }

        guard self.document === document, revision == expectedRevision else { return }
        _ = writeSplitDocument(
            afterPageAt: splitIndex,
            firstPartURL: firstURL,
            secondPartURL: secondURL,
            preparedParts: (firstPart, secondPart)
        )
    }

    func documentByCopyingPages(in range: ClosedRange<Int>) -> PDFDocument? {
        guard requirePermission(.exportPages) else { return nil }
        guard let document,
              range.lowerBound >= 0,
              range.upperBound < document.pageCount else {
            return nil
        }

        let result = PDFDocument()
        var copiedPages: [(source: PDFPage, copy: PDFPage)] = []
        for pageIndex in range {
            guard let page = document.page(at: pageIndex),
                  let pageCopy = page.copy() as? PDFPage else {
                return nil
            }

            result.insert(pageCopy, at: result.pageCount)
            copiedPages.append((page, pageCopy))
        }

        remapInternalLinks(in: copiedPages, sourceDocument: document, sourceRange: range)
        return result.pageCount > 0 ? result : nil
    }

    @discardableResult
    func writePages(in range: ClosedRange<Int>, to url: URL) -> Bool {
        guard requirePermission(.exportPages) else { return false }
        guard let extractedDocument = documentByCopyingPages(in: range) else {
            statusMessage = "Bitte einen gültigen Seitenbereich wählen."
            return false
        }

        return writePages(in: range, to: url, preparedDocument: extractedDocument)
    }

    @discardableResult
    func writeSplitDocument(
        afterPageAt splitIndex: Int,
        firstPartURL: URL,
        secondPartURL: URL
    ) -> Bool {
        guard requirePermission(.exportPages) else { return false }
        guard let document,
              splitIndex >= 0,
              splitIndex < document.pageCount - 1,
              let firstPart = documentByCopyingPages(in: 0...splitIndex),
              let secondPart = documentByCopyingPages(in: (splitIndex + 1)...(document.pageCount - 1)) else {
            statusMessage = "Bitte eine Teilung vor der letzten Seite wählen."
            return false
        }

        return writeSplitDocument(
            afterPageAt: splitIndex,
            firstPartURL: firstPartURL,
            secondPartURL: secondPartURL,
            preparedParts: (firstPart, secondPart)
        )
    }

    func deleteCurrentPage() {
        guard requirePermission(.assemblePages) else { return }
        guard let document, document.pageCount > 1 else {
            statusMessage = "Die letzte Seite kann nicht gelöscht werden."
            return
        }

        let deleteIndex = min(max(currentPageIndex, 0), document.pageCount - 1)
        if selectedAnnotationPageIndex == deleteIndex {
            clearAnnotationSelection()
        }
        guard let deletedPage = document.page(at: deleteIndex) else { return }
        let links = removeInternalLinks(targeting: deletedPage, in: document)
        document.removePage(at: deleteIndex)
        record(.removePage(deletedPage, at: deleteIndex, links: links), name: "Seite löschen")
        let nextIndex = min(deleteIndex, document.pageCount - 1)
        markChanged("Seite \(deleteIndex + 1) gelöscht", refreshDocumentOutline: true)
        goToPage(nextIndex)
    }

    var canBeginPageCrop: Bool {
        guard canPerform(.cropPage), let document,
              let page = currentPage,
              pageIndex(of: page, in: document) != nil else { return false }
        return PDFCropGeometry(mediaBox: page.bounds(for: .mediaBox), rotation: page.rotation) != nil
    }

    func beginPageCrop() -> PDFCropSession? {
        guard requirePermission(.cropPage), let document,
              let page = currentPage,
              let index = pageIndex(of: page, in: document),
              let geometry = PDFCropGeometry(mediaBox: page.bounds(for: .mediaBox), rotation: page.rotation)
        else { return nil }
        return PDFCropSession(document: document, page: page, pageIndex: index, geometry: geometry,
                              originalCrop: page.bounds(for: .cropBox), originalRotation: page.rotation)
    }

    @discardableResult
    func applyPageCrop(_ crop: CGRect, session: PDFCropSession) -> Bool {
        guard requirePermission(.cropPage), let document, document === session.document,
              currentPage === session.page, document.page(at: session.pageIndex) === session.page,
              session.page.rotation == session.originalRotation,
              session.page.bounds(for: .mediaBox) == session.geometry.mediaBox,
              session.page.bounds(for: .cropBox) == session.originalCrop,
              session.geometry.isValid(crop), crop != session.originalCrop else { return false }
        setCropBox(crop, of: session.page)
        record(.cropPage(session.page, from: session.originalCrop, to: crop),
               name: crop == session.geometry.mediaBox ? "Zuschnitt zurücksetzen" : "Seite zuschneiden")
        markChanged(crop == session.geometry.mediaBox ? "Seitengröße wiederhergestellt" : "Seite zugeschnitten")
        goToPage(session.pageIndex)
        return true
    }

    @discardableResult
    func resetPageCrop(session: PDFCropSession) -> Bool {
        applyPageCrop(session.geometry.mediaBox, session: session)
    }

    private func setCropBox(_ crop: CGRect, of page: PDFPage) {
        page.setBounds(crop, for: .cropBox)
        keepViewAliveForDeferredLayout()
        // PDFKit must recalculate page layout after box changes; retain page identity,
        // annotations, outline destinations and the user's current page.
        pdfView?.layoutDocumentView()
    }

    private func setRotation(_ rotation: Int, of page: PDFPage) {
        page.rotation = rotation
        keepViewAliveForDeferredLayout()
    }

    func rotateCurrentPage(clockwise: Bool) {
        guard requirePermission(.assemblePages) else { return }
        guard let page = currentPage else {
            return
        }

        let delta = clockwise ? 90 : -90
        let previousRotation = page.rotation
        let rotation = (previousRotation + delta + 360) % 360
        setRotation(rotation, of: page)
        record(.rotatePage(page, from: previousRotation, to: rotation), name: "Seite drehen")
        markChanged("Seite gedreht")
    }

    /// Call right after changing a page's rotation or boxes. PDFKit then lays
    /// the view out again in a later main queue block and crashes there if the
    /// view lost its last reference on a background thread in between, for
    /// example one that was still rendering tiles (#40). This block is queued
    /// behind PDFKit's and keeps the view until that layout is done.
    private func keepViewAliveForDeferredLayout() {
        guard let pdfView else { return }
        DispatchQueue.main.async { withExtendedLifetime(pdfView) {} }
    }

    func moveCurrentPage(by offset: Int) {
        guard requirePermission(.assemblePages) else { return }
        guard let document, let page = currentPage else {
            return
        }

        guard let oldIndex = pageIndex(of: page, in: document) else {
            return
        }
        let newIndex = oldIndex + offset
        guard document.pageCount > 0, (0..<document.pageCount).contains(newIndex) else {
            return
        }

        document.removePage(at: oldIndex)
        document.insert(page, at: newIndex)
        record(.movePage(page, from: oldIndex, to: newIndex), name: "Seite verschieben")
        if selectedAnnotation?.page === page {
            selectedAnnotationPageIndex = newIndex
        }
        markChanged("Seite verschoben", refreshDocumentOutline: true)
        goToPage(newIndex)
    }

    func goToPage(_ index: Int) {
        guard let document, index >= 0, index < document.pageCount else {
            return
        }

        currentPageIndex = index
        if let page = document.page(at: index) {
            pdfView?.go(to: page)
        }
    }

    func toggleBookmarkForCurrentPage() {
        guard activeReadingDocumentIdentifier != nil,
              let document,
              (0..<document.pageCount).contains(currentPageIndex) else {
            return
        }

        if let existingBookmark = pageBookmarks.first(where: { $0.pageIndex == currentPageIndex }) {
            removeBookmark(existingBookmark.id)
            return
        }

        pageBookmarks.append(PDFPageBookmark(pageIndex: currentPageIndex))
        pageBookmarks.sort { $0.pageIndex < $1.pageIndex }
        if isPageInFile(currentPageIndex) {
            unsavedPageBookmarks.remove(currentPageIndex)
            if !fileBookmarks.contains(where: { $0.pageIndex == currentPageIndex }) {
                fileBookmarks.append(PDFPageBookmark(pageIndex: currentPageIndex))
                fileBookmarks.sort { $0.pageIndex < $1.pageIndex }
            }
        } else {
            unsavedPageBookmarks.insert(currentPageIndex)
        }
        bookmarksChangedByUser()
    }

    func removeBookmark(_ bookmarkID: String) {
        guard let bookmarkIndex = pageBookmarks.firstIndex(where: { $0.id == bookmarkID }) else {
            return
        }

        let pageIndex = pageBookmarks.remove(at: bookmarkIndex).pageIndex
        if unsavedPageBookmarks.remove(pageIndex) == nil || isPageInFile(pageIndex) {
            fileBookmarks.removeAll { $0.pageIndex == pageIndex }
        }
        bookmarksChangedByUser()
    }

    private func bookmarksChangedByUser() {
        persistFileBookmarks()
        // The backup contains the bookmarks of the unsaved document.
        if isDirty { scheduleRecoveryBackup() }
    }

    private func isPageInFile(_ index: Int) -> Bool {
        guard let page = document?.page(at: index) else { return false }
        return filePages.contains { $0 === page }
    }

    func goToBookmark(_ bookmarkID: String) {
        guard let bookmark = pageBookmarks.first(where: { $0.id == bookmarkID }) else {
            return
        }

        goToPage(bookmark.pageIndex)
    }

    func goToOutline(_ item: PDFOutlineItem) {
        guard let pageIndex = item.pageIndex else {
            return
        }

        goToPage(pageIndex)
    }

    @discardableResult
    func updateFormTextField(_ fieldID: String, value: String) -> Bool {
        guard requirePermission(.fillForms) else { return false }
        guard workspaceMode == .editing,
              let field = formFields.first(where: { $0.id == fieldID }),
              field.kind == .text,
              !field.isReadOnly,
              let annotation = formAnnotations[fieldID],
              annotation.page?.document === document,
              annotation.hasSubtype(.widget),
              annotation.widgetFieldType == .text,
              !annotation.isPasswordField,
              !annotation.isReadOnly else {
            return false
        }

        let maximumLength = max(annotation.maximumLength, 0)
        let boundedValue = maximumLength > 0 ? String(value.prefix(maximumLength)) : value
        guard annotation.widgetStringValue ?? "" != boundedValue else {
            return false
        }

        // Typing arrives character by character and is one step.
        changeFormField(annotation, name: "Formularfeld ausfüllen", merging: true) {
            annotation.widgetStringValue = boundedValue
        }
        if let page = annotation.page {
            pdfView?.annotationsChanged(on: page)
        }
        markChanged("Formularfeld „\(field.title)“ aktualisiert")
        return true
    }

    @discardableResult
    func updateFormCheckbox(_ fieldID: String, isOn: Bool) -> Bool {
        guard requirePermission(.fillForms) else { return false }
        guard workspaceMode == .editing,
              let field = formFields.first(where: { $0.id == fieldID }),
              field.kind == .checkbox,
              !field.isReadOnly,
              let annotation = formAnnotations[fieldID],
              annotation.page?.document === document,
              annotation.hasSubtype(.widget),
              annotation.widgetFieldType == .button,
              annotation.widgetControlType == .checkBoxControl,
              !annotation.isReadOnly else {
            return false
        }

        let requestedState: PDFWidgetCellState = isOn ? .onState : .offState
        guard annotation.buttonWidgetState != requestedState else {
            return false
        }

        changeFormField(annotation, name: "Checkbox ändern") {
            annotation.buttonWidgetState = requestedState
        }
        if let page = annotation.page {
            pdfView?.annotationsChanged(on: page)
        }
        markChanged("Checkbox „\(field.title)“ aktualisiert")
        return true
    }

    /// PDFKit may carry a value over to other widgets of the same field, so
    /// all of them belong to the step.
    private func changeFormField(
        _ annotation: PDFAnnotation, name: String, merging: Bool = false, _ change: () -> Void
    ) {
        let fieldName = annotation.fieldName
        let others = formAnnotations.values.filter {
            $0 !== annotation && fieldName != nil && $0.fieldName == fieldName
        }.sorted { $0.hash < $1.hash }
        let widgets = [annotation] + others
        let before = widgets.map(formValue(of:))
        change()
        annotation.modificationDate = Date()
        record(.formValues(zip(widgets, before).map {
            PDFFormValueChange(annotation: $0, before: $1, after: formValue(of: $0))
        }), name: name, merging: merging)
    }

    private func formValue(of widget: PDFAnnotation) -> PDFFormValueChange.Value {
        PDFFormValueChange.Value(text: widget.widgetStringValue, state: widget.buttonWidgetState,
                                 modificationDate: widget.modificationDate)
    }

    func goToFormField(_ fieldID: String) {
        guard let annotation = formAnnotations[fieldID],
              let page = annotation.page,
              let document,
              let pageIndex = pageIndex(of: page, in: document) else {
            return
        }

        goToPage(pageIndex)
        pdfView?.go(to: annotation.bounds, on: page)
    }

    func goToPreviousPage() {
        goToPage(currentPageIndex - 1)
    }

    func goToNextPage() {
        goToPage(currentPageIndex + 1)
    }

    func zoomIn() {
        pdfView?.zoomIn(nil)
        syncFromPDFView(pdfView)
    }

    func zoomOut() {
        pdfView?.zoomOut(nil)
        syncFromPDFView(pdfView)
    }

    func fitToWindow() {
        guard let pdfView else {
            return
        }

        pdfView.autoScales = true
        syncFromPDFView(pdfView)
        statusMessage = "Ansicht angepasst"
    }

    func applyLayoutMode() {
        guard let pdfView else {
            return
        }

        pdfView.displayMode = layoutMode.pdfDisplayMode
        pdfView.autoScales = true
        syncFromPDFView(pdfView)
    }

    func runSearch() {
        guard let document else {
            return
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            clearSearch()
            return
        }

        let selections = document.findString(query, withOptions: [.caseInsensitive])
        searchResultCount = selections.count
        pdfView?.highlightedSelections = selections

        if let first = selections.first {
            pdfView?.setCurrentSelection(first, animate: true)
            pdfView?.go(to: first)
            syncFromPDFView(pdfView)
            statusMessage = "\(selections.count) Treffer"
        } else {
            statusMessage = "Keine Treffer"
        }
    }

    func clearSearch() {
        searchResultCount = 0
        pdfView?.highlightedSelections = nil
        statusMessage = "Suche zurückgesetzt"
    }

    func selectAnnotation(_ annotation: PDFAnnotation?, on page: PDFPage? = nil) {
        if let annotation {
            guard let page = page ?? annotation.page, canEditAnnotation(annotation, on: page) else { return }
        }
        selectedAnnotation = annotation

        guard let annotation else {
            selectedAnnotationPageIndex = nil
            selectedAnnotationText = ""
            pdfView?.needsDisplay = true
            return
        }

        let annotationPage = page ?? annotation.page
        if let annotationPage,
           let document,
           let pageIndex = pageIndex(of: annotationPage, in: document) {
            selectedAnnotationPageIndex = pageIndex
            goToPage(pageIndex)
        } else {
            selectedAnnotationPageIndex = nil
        }

        selectedAnnotationText = annotation.contents ?? ""
        loadStyle(from: annotation)
        loadLinkTarget(from: annotation)
        selectedTool = .select
        statusMessage = "\(selectedAnnotationTypeTitle) ausgewählt"
        pdfView?.needsDisplay = true
    }

    func clearAnnotationSelection() {
        selectAnnotation(nil)
    }

    func applySelectedAnnotationEdits() {
        guard let original = selectedAnnotation, let page = original.page,
              canEditAnnotation(original, on: page),
              let index = page.annotations.firstIndex(where: { $0 === original }) else { return }
        // The edited copy takes the place of the original, which stays as it
        // is for undo: a removed appearance cannot be put back by PDFKit.
        guard let annotation = original.copy() as? PDFAnnotation else {
            statusMessage = "Die Anmerkung konnte nicht geändert werden."
            return
        }

        if selectedAnnotationIsLink, !applyLinkTarget(to: annotation) {
            return
        }

        if annotation.hasAppearanceStream && canRegenerateAppearance(for: annotation) {
            annotation.removeValue(forAnnotationKey: .appearanceDictionary)
            annotation.removeValue(forAnnotationKey: .appearanceState)
        }
        annotation.contents = selectedAnnotationText
        applyCurrentStyle(to: annotation)
        annotation.modificationDate = Date()

        let before = page.annotations
        var after = before
        after[index] = annotation
        // The copy brings its own popup, which shows the new text.
        if let popup = original.popup, let newPopup = annotation.popup,
           let popupIndex = before.firstIndex(where: { $0 === popup }) {
            after[popupIndex] = newPopup
        }
        setAnnotations(after, on: page)
        selectedAnnotation = annotation
        record(.annotations([PDFAnnotationListChange(page: page, before: before, after: after)]),
               name: "\(selectedAnnotationTypeTitle) ändern")
        pdfView?.annotationsChanged(on: page)
        markChanged("\(selectedAnnotationTypeTitle) aktualisiert")
    }

    func moveSelectedAnnotationBy(x: CGFloat, y: CGFloat, continuing: Bool = false) {
        guard let annotation = selectedAnnotation, let page = annotation.page else { return }
        moveAnnotation(annotation, on: page, to: annotation.bounds.offsetBy(dx: x, dy: y), continuing: continuing)
    }

    func removeSelectedAnnotation() {
        guard let annotation = selectedAnnotation, let page = annotation.page,
              canEditAnnotation(annotation, on: page) else { return }

        let name = "\(selectedAnnotationTypeTitle) löschen"
        changeAnnotations(on: [page], name: name) { page.removeAnnotation(annotation) }
        clearAnnotationSelection()
        pdfView?.annotationsChanged(on: page)
        markChanged("Anmerkung entfernt")
    }

    func addLinkAnnotation() {
        guard requirePermission(.annotate) else { return }
        guard currentPage != nil else {
            return
        }

        let locations = linkAnnotationLocations()
        guard !locations.isEmpty else {
            statusMessage = "Für den Link wurde keine gültige Position gefunden."
            return
        }

        var addedAnnotations: [(annotation: PDFAnnotation, page: PDFPage)] = []
        for location in locations {
            let annotation = PDFAnnotation(
                bounds: location.bounds,
                forType: .link,
                withProperties: nil
            )
            annotation.contents = linkTargetDescription
            annotation.color = NSColor.systemBlue
            annotation.border = border(lineWidth: 1)

            guard applyLinkTarget(to: annotation, reportErrors: addedAnnotations.isEmpty) else {
                continue
            }

            addedAnnotations.append((annotation, location.page))
        }

        guard let first = addedAnnotations.first else {
            return
        }
        changeAnnotations(on: addedAnnotations.map(\.page), name: "Link einfügen") {
            for added in addedAnnotations { added.page.addAnnotation(added.annotation) }
        }

        selectedTool = .link
        selectAnnotation(first.annotation, on: first.page)
        selectedTool = .link
        markChanged(
            addedAnnotations.count == 1
                ? "Link hinzugefügt"
                : "\(addedAnnotations.count) Link-Bereiche hinzugefügt"
        )
    }

    func addFreeTextAnnotation(text: String = "Text") {
        guard requirePermission(.annotate) else { return }
        guard let page = currentPage else {
            return
        }

        let annotation = PDFAnnotation(
            bounds: defaultAnnotationBounds(on: page, width: 220, height: 56),
            forType: .freeText,
            withProperties: nil
        )
        annotation.contents = text
        annotation.font = .systemFont(ofSize: fontSize)
        annotation.fontColor = annotationColor.nsColor
        annotation.color = .clear
        annotation.border = border(lineWidth: 0)
        changeAnnotations(on: [page], name: "Textfeld einfügen") { page.addAnnotation(annotation) }
        selectedTool = .text
        selectAnnotation(annotation, on: page)
        selectedTool = .text
        markChanged("Textfeld eingefügt")
    }

    func addNoteAnnotation() {
        guard requirePermission(.annotate) else { return }
        guard let page = currentPage else {
            return
        }

        let annotation = PDFAnnotation(
            bounds: defaultAnnotationBounds(on: page, width: 32, height: 32),
            forType: .text,
            withProperties: nil
        )
        annotation.contents = "Notiz"
        annotation.color = annotationColor.nsColor
        changeAnnotations(on: [page], name: "Notiz einfügen") { page.addAnnotation(annotation) }
        selectedTool = .note
        selectAnnotation(annotation, on: page)
        selectedTool = .note
        markChanged("Notiz eingefügt")
    }

    func addMarkupAnnotation(_ kind: MarkupAnnotationKind) {
        guard requirePermission(.annotate) else { return }
        guard let pdfView, let selection = pdfView.currentSelection else {
            statusMessage = kind.fallbackStatus
            return
        }

        let lineSelections = selection.selectionsByLine()
        guard !lineSelections.isEmpty else {
            statusMessage = kind.fallbackStatus
            return
        }

        var markups: [(annotation: PDFAnnotation, page: PDFPage)] = []
        for lineSelection in lineSelections {
            for page in lineSelection.pages {
                guard page.document === document else { continue }
                let bounds = lineSelection.bounds(for: page).insetBy(dx: -1, dy: -1)
                guard !bounds.isEmpty else {
                    continue
                }

                let annotation = PDFAnnotation(bounds: bounds, forType: kind.pdfSubtype, withProperties: nil)
                annotation.color = annotationColor.nsColor.withAlphaComponent(kind == .highlight ? 0.45 : 0.85)
                markups.append((annotation, page))
            }
        }

        if !markups.isEmpty {
            changeAnnotations(on: markups.map(\.page), name: kind.changeName) {
                for markup in markups { markup.page.addAnnotation(markup.annotation) }
            }
            selectedTool = .highlight
            markChanged("Anmerkung hinzugefügt")
        } else {
            statusMessage = kind.fallbackStatus
        }
    }

    func addStamp(text: String) {
        guard requirePermission(.annotate) else { return }
        guard let page = currentPage else {
            return
        }

        let annotation = PDFAnnotation(
            bounds: defaultAnnotationBounds(on: page, width: 168, height: 44),
            forType: .freeText,
            withProperties: nil
        )
        annotation.contents = text
        annotation.font = .boldSystemFont(ofSize: 15)
        annotation.fontColor = annotationColor.nsColor
        annotation.color = annotationColor.nsColor.withAlphaComponent(0.12)
        annotation.border = border(lineWidth: 1.5)
        changeAnnotations(on: [page], name: "Stempel einfügen") { page.addAnnotation(annotation) }
        selectedTool = .stamp
        selectAnnotation(annotation, on: page)
        selectedTool = .stamp
        markChanged("Stempel eingefügt")
    }

    func addSignaturePlaceholder() {
        guard requirePermission(.annotate) else { return }
        guard let page = currentPage else {
            return
        }

        let annotation = PDFAnnotation(
            bounds: defaultAnnotationBounds(on: page, width: 240, height: 72),
            forType: .freeText,
            withProperties: nil
        )
        annotation.contents = "Unterschrift"
        annotation.font = .systemFont(ofSize: 22, weight: .light)
        annotation.fontColor = annotationColor.nsColor
        annotation.color = .clear
        annotation.border = border(lineWidth: 1)
        changeAnnotations(on: [page], name: "Signaturfeld einfügen") { page.addAnnotation(annotation) }
        selectedTool = .sign
        selectAnnotation(annotation, on: page)
        selectedTool = .sign
        markChanged("Signaturfeld eingefügt")
    }

    func removeLastAnnotationOnCurrentPage() {
        guard requirePermission(.annotate) else { return }
        guard let page = currentPage,
              let annotation = page.annotations.last(where: { !$0.hasSubtype(.popup) && !$0.hasSubtype(.widget) }) else {
            statusMessage = "Keine Anmerkung auf dieser Seite."
            return
        }

        changeAnnotations(on: [page], name: "Anmerkung löschen") { page.removeAnnotation(annotation) }
        if annotation === selectedAnnotation {
            clearAnnotationSelection()
        }
        markChanged("Anmerkung entfernt")
    }

    func thumbnail(for pageIndex: Int, size: CGSize) -> NSImage? {
        document?.page(at: pageIndex)?.thumbnail(of: size, for: .cropBox)
    }

    func syncFromPDFView(_ view: PDFView?) {
        guard let view, view === pdfView else {
            return
        }

        if let page = view.currentPage,
           let document,
           let index = pageIndex(of: page, in: document) {
            currentPageIndex = index
        }

        zoomPercent = Int((view.scaleFactor * 100).rounded())
    }

    func constrainedAnnotationBounds(_ proposedBounds: CGRect, on page: PDFPage) -> CGRect {
        var result = proposedBounds
        result.origin = clampedAnnotationOrigin(for: proposedBounds, on: page)
        return result
    }

    // MARK: - Undo and redo

    /// The name of the step that can be undone now, nil when there is none or
    /// the current mode or protection does not allow it.
    var undoName: String? {
        history.undoStack.last.flatMap { canPerform($0.edit.operation) ? $0.name : nil }
    }

    var redoName: String? {
        history.nextRedo.flatMap { canPerform($0.edit.operation) ? $0.name : nil }
    }

    @discardableResult
    func undoLastChange() -> Bool {
        guard let change = history.undoStack.last, requirePermission(change.edit.operation),
              checkStillFits(change.edit, undoing: true) else { return false }
        UndoMenuModel.forgetTyping()
        apply(change.edit, undoing: true)
        restorePageBookmarks(change.droppedBookmarks)
        history.finishUndo(droppedBookmarks: discardInvalidPageBookmarks())
        finishStep(change, undoing: true)
        statusMessage = "Rückgängig: \(change.name)"
        return true
    }

    @discardableResult
    func redoLastChange() -> Bool {
        history.separateUndoneTyping()
        guard let change = history.redoStack.last, requirePermission(change.edit.operation),
              checkStillFits(change.edit, undoing: false) else { return false }
        UndoMenuModel.forgetTyping()
        apply(change.edit, undoing: false)
        restorePageBookmarks(change.droppedBookmarks)
        history.finishRedo(droppedBookmarks: discardInvalidPageBookmarks())
        finishStep(change, undoing: false)
        statusMessage = "Wiederholt: \(change.name)"
        return true
    }

    /// Runs the undo or redo of a text field, whose changes to form fields
    /// arrive here like typing.
    func replayTyping(_ replay: () -> Void) {
        isReplayingTyping = true
        defer { isReplayingTyping = false }
        replay()
    }

    private func finishStep(_ change: PDFChangeHistory.Change, undoing: Bool) {
        markChanged("", refreshDocumentOutline: change.edit.changesPageOrder)
        let target = pageIndex(toShowAfter: change, undoing: undoing)
        if change.edit.changesPageOrder || target != currentPageIndex { goToPage(target) }
    }

    /// Call after the change and before `markChanged`.
    private func record(_ edit: PDFEdit, name: String, merging: Bool = false) {
        let withoutEffect = history.record(edit, name: name, pageIndexBefore: currentPageIndex, merging: merging,
                                           replayingTyping: isReplayingTyping)
        // Also puts the modification dates back.
        if let withoutEffect { apply(withoutEffect, undoing: true) }
        // Typing in a form field keeps its own undo while it goes on.
        if merging, case .formValues = edit { return }
        UndoMenuModel.forgetTyping()
    }

    private func changeAnnotations(on pages: [PDFPage], name: String, _ change: () -> Void) {
        var seen: Set<ObjectIdentifier> = []
        let uniquePages = pages.filter { seen.insert(ObjectIdentifier($0)).inserted }
        let before = uniquePages.map(\.annotations)
        change()
        record(.annotations(zip(uniquePages, before).map {
            PDFAnnotationListChange(page: $0, before: $1, after: $0.annotations)
        }), name: name)
    }

    /// The history is linear, so this always holds. Should PDFKit ever hand
    /// out other pages, the steps are dropped instead of changing the wrong one.
    private func checkStillFits(_ edit: PDFEdit, undoing: Bool) -> Bool {
        guard let document else { return false }
        func isHere(_ page: PDFPage) -> Bool { pageIndex(of: page, in: document) != nil }
        func isAt(_ page: PDFPage, _ index: Int) -> Bool {
            (0..<document.pageCount).contains(index) && document.page(at: index) === page
        }

        let fits: Bool
        switch edit {
        case let .insertPages(pages, index):
            fits = undoing
                ? pages.count < document.pageCount
                    && pages.enumerated().allSatisfy { isAt($0.element, index + $0.offset) }
                : index <= document.pageCount
        case let .removePage(page, index, links):
            fits = (undoing ? index <= document.pageCount : document.pageCount > 1 && isAt(page, index))
                && links.allSatisfy { isHere($0.page) || $0.page === page }
        case let .movePage(page, from, to):
            fits = isAt(page, undoing ? to : from)
        case let .rotatePage(page, _, _), let .cropPage(page, _, _):
            fits = isHere(page)
        case let .annotations(changes):
            fits = changes.allSatisfy { isHere($0.page) }
        case let .moveAnnotation(annotation, page, _, _, _, _):
            fits = isHere(page) && page.annotations.contains { $0 === annotation }
        case let .formValues(changes):
            fits = changes.allSatisfy { $0.annotation.page.map(isHere) ?? false }
        }
        if !fits {
            history.reset()
            statusMessage = "Dieser Schritt kann nicht mehr geändert werden."
            objectWillChange.send()
        }
        return fits
    }

    private func apply(_ edit: PDFEdit, undoing: Bool) {
        guard let document else { return }
        func insert(_ pages: [PDFPage], at index: Int) {
            for (offset, page) in pages.enumerated() { document.insert(page, at: index + offset) }
        }
        func remove(_ count: Int, at index: Int) {
            if let selected = selectedAnnotation?.page,
               (index..<index + count).contains(document.index(for: selected)) { clearAnnotationSelection() }
            for _ in 0..<count { document.removePage(at: index) }
        }

        switch edit {
        case let .insertPages(pages, index):
            if undoing { remove(pages.count, at: index) } else { insert(pages, at: index) }
        case let .removePage(page, index, links):
            if undoing {
                insert([page], at: index)
                applyAnnotationLists(links, undoing: true)
            } else {
                applyAnnotationLists(links, undoing: false)
                remove(1, at: index)
            }
        case let .movePage(page, from, to):
            document.removePage(at: undoing ? to : from)
            document.insert(page, at: undoing ? from : to)
        case let .rotatePage(page, from, to):
            setRotation(undoing ? from : to, of: page)
        case let .cropPage(page, from, to):
            setCropBox(undoing ? from : to, of: page)
        case let .annotations(changes):
            applyAnnotationLists(changes, undoing: undoing)
        case let .moveAnnotation(annotation, page, from, to, previousDate, date):
            annotation.bounds = undoing ? from : to
            annotation.modificationDate = undoing ? previousDate : date
            pdfView?.annotationsChanged(on: page)
        case let .formValues(changes):
            for change in changes {
                let value = undoing ? change.before : change.after
                let widget = change.annotation
                if widget.widgetFieldType == .text {
                    if widget.widgetStringValue != value.text { widget.widgetStringValue = value.text }
                } else if widget.buttonWidgetState != value.state {
                    widget.buttonWidgetState = value.state
                }
                widget.modificationDate = value.modificationDate
                if let page = widget.page { pdfView?.annotationsChanged(on: page) }
            }
        }
    }

    private func applyAnnotationLists(_ changes: [PDFAnnotationListChange], undoing: Bool) {
        for change in changes {
            let old = undoing ? change.after : change.before
            let new = undoing ? change.before : change.after
            setAnnotations(new, on: change.page)
            pdfView?.annotationsChanged(on: change.page)

            guard let selectedAnnotation, !new.contains(where: { $0 === selectedAnnotation }),
                  let index = old.firstIndex(where: { $0 === selectedAnnotation }) else { continue }
            if old.count == new.count {
                // The edited and the original version take each other's place.
                let replacement = new[index]
                self.selectedAnnotation = replacement
                selectedAnnotationText = replacement.contents ?? ""
                loadStyle(from: replacement)
                loadLinkTarget(from: replacement)
            } else {
                clearAnnotationSelection()
            }
        }
    }

    /// Gives the page these annotations in this order. Form fields stay where
    /// they are: PDFKit leaves a text field that was removed and added again
    /// out of the form when saving. They can therefore move below others.
    private func setAnnotations(_ annotations: [PDFAnnotation], on page: PDFPage) {
        let annotations = annotations.filter { !$0.hasSubtype(.widget) }
        let current = page.annotations.filter { !$0.hasSubtype(.widget) }
        let unchanged = zip(current, annotations).prefix { $0 === $1 }.count
        for annotation in current.dropFirst(unchanged).reversed() { page.removeAnnotation(annotation) }
        for annotation in annotations.dropFirst(unchanged) {
            page.addAnnotation(annotation)
            // PDFKit adds the popup of a note along with it. Where it belongs
            // to the list, it has its own turn.
            if let popup = annotation.popup, popup !== annotation,
               page.annotations.last === popup { page.removeAnnotation(popup) }
        }
    }

    private func pageIndex(toShowAfter change: PDFChangeHistory.Change, undoing: Bool) -> Int {
        func index(_ page: PDFPage?) -> Int {
            guard let page, let document else { return currentPageIndex }
            return pageIndex(of: page, in: document) ?? currentPageIndex
        }

        switch change.edit {
        case let .insertPages(_, first):
            return undoing ? min(change.pageIndexBefore, max(pageCount - 1, 0)) : first
        case let .removePage(_, removed, _):
            return undoing ? removed : min(removed, max(pageCount - 1, 0))
        case let .movePage(page, _, _), let .rotatePage(page, _, _), let .cropPage(page, _, _):
            return index(page)
        case let .moveAnnotation(_, page, _, _, _, _):
            return index(page)
        case let .annotations(changes):
            return index(changes.first?.page)
        case let .formValues(changes):
            return index(changes.first?.annotation.page)
        }
    }

    private func restorePageBookmarks(_ dropped: [PDFPageBookmark]) {
        let restored = dropped.filter { bookmark in
            (0..<pageCount).contains(bookmark.pageIndex)
                && !pageBookmarks.contains { $0.pageIndex == bookmark.pageIndex || $0.id == bookmark.id }
        }
        guard !restored.isEmpty else { return }
        pageBookmarks = (pageBookmarks + restored).sorted { $0.pageIndex < $1.pageIndex }
    }

    private func setDocument(_ document: PDFDocument?, url: URL?, dirty: Bool, fileState: FileState? = nil) {
        isRestoringReadingState = true
        activeReadingDocumentIdentifier = nil
        selectedAnnotation = nil
        selectedAnnotationPageIndex = nil
        selectedAnnotationText = ""
        // The replaced document was saved or deliberately discarded before.
        discardRecoveryBackup()
        restoredFrom = nil
        history.reset()
        self.document = document
        self.fileURL = url
        self.savedFileState = fileState
        self.isDirty = dirty
        self.currentPageIndex = 0
        self.searchText = ""
        self.searchResultCount = 0
        self.linkDestinationPage = 1
        self.extractionStartPage = 1
        self.extractionEndPage = 1
        self.documentOutline = document.map(readDocumentOutline(from:)) ?? []
        activateReadingState(for: url, document: document)
        let restoredPageIndex = document.map(restoredReadingPosition(in:)) ?? 0
        refreshFormFields()
        self.revision += 1
        pdfView?.document = document
        pdfView?.highlightedSelections = nil
        pdfView?.autoScales = true
        goToPage(restoredPageIndex)
        syncFromPDFView(pdfView)
        isRestoringReadingState = false
        persistCurrentReadingPosition()
    }

    private func ensureDocument() {
        if document == nil {
            setDocument(PDFDocument(), url: nil, dirty: true)
        }
    }

    private func markChanged(_ message: String, refreshDocumentOutline: Bool = false) {
        refreshSelectedAnnotationLocation()
        refreshFormFields()
        history.noteDroppedBookmarks(discardInvalidPageBookmarks())
        if refreshDocumentOutline, let document {
            documentOutline = readDocumentOutline(from: document)
        }
        // Undoing back to the saved state leaves nothing to save or back up.
        isDirty = !history.isAtSavedState
        revision += 1
        if isDirty { scheduleRecoveryBackup() }
        statusMessage = message
        pdfView?.needsDisplay = true
        syncFromPDFView(pdfView)
    }

    private func activateReadingState(for url: URL?, document: PDFDocument?) {
        guard let url,
              let document,
              url.isFileURL,
              document.pageCount > 0 else {
            activeReadingDocumentIdentifier = nil
            pageBookmarks = []
            fileBookmarks = []
            filePages = []
            unsavedPageBookmarks = []
            return
        }

        let identifier = readingIdentifier(for: url)
        // Saved under its own name, the visible bookmarks fit the file. Under
        // another name, the former file keeps its stored ones.
        if identifier != activeReadingDocumentIdentifier {
            activeReadingDocumentIdentifier = identifier
            pageBookmarks = restoredPageBookmarks(for: identifier, pageCount: document.pageCount)
        }
        adoptBookmarksForFile()
    }

    private func readingIdentifier(for url: URL) -> String {
        let normalizedPath = url.standardizedFileURL.resolvingSymlinksInPath().path
        let pathDigest = SHA256.hash(data: Data(normalizedPath.utf8))
        return pathDigest.map { String(format: "%02x", $0) }.joined()
    }

    private func restoredReadingPosition(in document: PDFDocument) -> Int {
        guard document.pageCount > 0,
              let identifier = activeReadingDocumentIdentifier,
              let storedPageIndex = preferences.object(
                  forKey: Self.readingPositionDefaultsPrefix + identifier
              ) as? Int else {
            return 0
        }

        return min(max(storedPageIndex, 0), document.pageCount - 1)
    }

    private func persistCurrentReadingPosition() {
        guard !isRestoringReadingState,
              let identifier = activeReadingDocumentIdentifier,
              let document,
              (0..<document.pageCount).contains(currentPageIndex) else {
            return
        }

        preferences.set(currentPageIndex, forKey: Self.readingPositionDefaultsPrefix + identifier)
    }

    private func restoredPageBookmarks(for identifier: String, pageCount: Int) -> [PDFPageBookmark] {
        let defaultsKey = Self.pageBookmarksDefaultsPrefix + identifier
        guard let storedBookmarks = preferences.data(forKey: defaultsKey) else {
            return []
        }

        guard let decodedBookmarks = try? JSONDecoder().decode(
            [PDFPageBookmark].self,
            from: storedBookmarks
        ) else {
            preferences.removeObject(forKey: defaultsKey)
            return []
        }

        var bookmarkedPageIndices: Set<Int> = []
        let validBookmarks = decodedBookmarks.filter { bookmark in
            guard (0..<pageCount).contains(bookmark.pageIndex),
                  !bookmark.id.isEmpty,
                  !bookmarkedPageIndices.contains(bookmark.pageIndex) else {
                return false
            }

            bookmarkedPageIndices.insert(bookmark.pageIndex)
            return true
        }.sorted { $0.pageIndex < $1.pageIndex }

        if validBookmarks != decodedBookmarks {
            if validBookmarks.isEmpty {
                preferences.removeObject(forKey: defaultsKey)
            } else if let normalizedBookmarks = try? JSONEncoder().encode(validBookmarks) {
                preferences.set(normalizedBookmarks, forKey: defaultsKey)
            }
        }

        return validBookmarks
    }

    private func persistFileBookmarks() {
        guard let identifier = activeReadingDocumentIdentifier else { return }
        storeBookmarks(fileBookmarks, for: identifier)
    }

    /// The stored bookmarks still fit the original that was just replaced and
    /// may be newer than the backup, so only its differences are applied.
    private func applyBookmarkChanges(from info: RecoveryInfo, for identifier: String) {
        guard let bookmarks = info.bookmarks, let originalBookmarks = info.originalBookmarks else { return }
        let gone = originalBookmarks.filter { old in !bookmarks.contains { $0.pageIndex == old.pageIndex } }
        let added = bookmarks.filter { new in !originalBookmarks.contains { $0.pageIndex == new.pageIndex } }
        let kept = restoredPageBookmarks(for: identifier, pageCount: .max).filter { stored in
            !(gone + added).contains { $0.pageIndex == stored.pageIndex }
        }
        storeBookmarks((kept + added).sorted { $0.pageIndex < $1.pageIndex }, for: identifier)
    }

    private func storeBookmarks(_ bookmarks: [PDFPageBookmark], for identifier: String) {
        let defaultsKey = Self.pageBookmarksDefaultsPrefix + identifier
        guard !bookmarks.isEmpty else {
            preferences.removeObject(forKey: defaultsKey)
            return
        }

        guard let encodedBookmarks = try? JSONEncoder().encode(bookmarks) else {
            return
        }

        preferences.set(encodedBookmarks, forKey: defaultsKey)
    }

    /// The file and the document are the same now.
    private func adoptBookmarksForFile() {
        guard activeReadingDocumentIdentifier != nil, let document else { return }
        filePages = (0..<document.pageCount).compactMap(document.page(at:))
        unsavedPageBookmarks = []
        guard fileBookmarks != pageBookmarks else { return }
        fileBookmarks = pageBookmarks
        persistFileBookmarks()
    }

    private func discardInvalidPageBookmarks() -> [PDFPageBookmark] {
        guard let document else {
            return []
        }

        let validBookmarks = pageBookmarks.filter { (0..<document.pageCount).contains($0.pageIndex) }
        guard validBookmarks != pageBookmarks else {
            return []
        }

        let dropped = pageBookmarks.filter { !validBookmarks.contains($0) }
        pageBookmarks = validBookmarks
        return dropped
    }

    private func readDocumentOutline(from document: PDFDocument) -> [PDFOutlineItem] {
        guard let outlineRoot = document.outlineRoot else {
            return []
        }

        var visitedOutlines: Set<ObjectIdentifier> = [ObjectIdentifier(outlineRoot)]
        var remainingItemBudget = 2_000

        func readChildren(of outline: PDFOutline, path: String, depth: Int) -> [PDFOutlineItem] {
            guard depth < 32, remainingItemBudget > 0 else {
                return []
            }

            var items: [PDFOutlineItem] = []

            for childIndex in 0..<outline.numberOfChildren {
                guard remainingItemBudget > 0 else {
                    break
                }

                guard let child = outline.child(at: childIndex),
                      visitedOutlines.insert(ObjectIdentifier(child)).inserted else {
                    continue
                }

                remainingItemBudget -= 1
                let childPath = "\(path).\(childIndex)"
                let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination
                let destinationPage = destination?.page
                let targetPageIndex = destinationPage.flatMap { pageIndex(of: $0, in: document) }
                let trimmedLabel = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                items.append(
                    PDFOutlineItem(
                        id: childPath,
                        title: trimmedLabel.isEmpty ? "Ohne Titel" : trimmedLabel,
                        pageIndex: targetPageIndex,
                        children: readChildren(of: child, path: childPath, depth: depth + 1)
                    )
                )
            }

            return items
        }

        return readChildren(of: outlineRoot, path: "outline", depth: 0)
    }

    private func refreshFormFields() {
        guard let document else {
            formAnnotations = [:]
            formFields = []
            return
        }

        var updatedAnnotations: [String: PDFAnnotation] = [:]
        var updatedFields: [PDFFormField] = []

        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else {
                continue
            }

            for (annotationIndex, annotation) in page.annotations.enumerated() {
                guard annotation.hasSubtype(.widget) else {
                    continue
                }

                let kind: PDFFormField.Kind
                switch annotation.widgetFieldType {
                case .text:
                    guard !annotation.isPasswordField else {
                        continue
                    }
                    kind = .text
                case .button:
                    guard annotation.widgetControlType == .checkBoxControl else {
                        continue
                    }
                    kind = .checkbox
                default:
                    continue
                }

                let declaredName = annotation.fieldName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = declaredName?.isEmpty == false
                    ? declaredName!
                    : "Feld \(updatedFields.count + 1)"
                let identifier = "\(pageIndex):\(annotationIndex):\(name)"
                let field = PDFFormField(
                    id: identifier,
                    name: name,
                    title: name,
                    pageIndex: pageIndex,
                    kind: kind,
                    textValue: kind == .text ? annotation.widgetStringValue ?? "" : "",
                    isChecked: kind == .checkbox && annotation.buttonWidgetState == .onState,
                    isReadOnly: annotation.isReadOnly,
                    maximumLength: kind == .text ? max(annotation.maximumLength, 0) : 0
                )
                updatedAnnotations[identifier] = annotation
                updatedFields.append(field)
            }
        }

        formAnnotations = updatedAnnotations
        formFields = updatedFields
    }

    private var linkTargetDescription: String {
        switch linkTargetMode {
        case .website:
            return linkURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        case .page:
            return "Seite \(linkDestinationPage)"
        }
    }

    private func linkAnnotationLocations() -> [(page: PDFPage, bounds: CGRect)] {
        if let selection = pdfView?.currentSelection {
            let locations = selection.selectionsByLine().flatMap { lineSelection in
                lineSelection.pages.compactMap { page -> (page: PDFPage, bounds: CGRect)? in
                    guard page.document === document else { return nil }
                    let bounds = lineSelection.bounds(for: page).insetBy(dx: -1.5, dy: -1.5)
                    return bounds.isEmpty ? nil : (page, bounds)
                }
            }

            if !locations.isEmpty {
                return locations
            }
        }

        guard let page = currentPage else {
            return []
        }

        return [(page, defaultAnnotationBounds(on: page, width: 240, height: 32))]
    }

    private func applyLinkTarget(to annotation: PDFAnnotation, reportErrors: Bool = true) -> Bool {
        switch linkTargetMode {
        case .website:
            guard let url = normalizedLinkURL(from: linkURLString) else {
                if reportErrors {
                    statusMessage = "Bitte eine gültige Webadresse eingeben."
                }
                return false
            }

            annotation.destination = nil
            annotation.url = url

        case .page:
            guard let document,
                  linkDestinationPage >= 1,
                  linkDestinationPage <= document.pageCount,
                  let targetPage = document.page(at: linkDestinationPage - 1) else {
                if reportErrors {
                    statusMessage = "Bitte eine gültige Zielseite wählen."
                }
                return false
            }

            let pageBounds = targetPage.bounds(for: .cropBox)
            annotation.url = nil
            annotation.destination = PDFDestination(
                page: targetPage,
                at: CGPoint(x: pageBounds.minX, y: pageBounds.maxY)
            )
        }

        return true
    }

    private func loadLinkTarget(from annotation: PDFAnnotation) {
        guard annotation.hasSubtype(.link) else {
            return
        }

        if let url = annotation.url {
            linkTargetMode = .website
            linkURLString = url.absoluteString
            return
        }

        linkTargetMode = .page
        if let targetPage = annotation.destination?.page,
           let document,
           let targetIndex = pageIndex(of: targetPage, in: document) {
            linkDestinationPage = targetIndex + 1
        } else {
            linkDestinationPage = min(max(currentPageIndex + 1, 1), max(pageCount, 1))
        }
    }

    private func loadStyle(from annotation: PDFAnnotation) {
        if let selectedFont = annotation.font {
            fontSize = Double(selectedFont.pointSize)
        }

        let selectedColor: NSColor?
        if annotation.hasSubtype(.freeText) {
            selectedColor = annotation.fontColor
        } else {
            selectedColor = annotation.color
        }

        guard let selectedColor,
              let rgbColor = selectedColor.usingColorSpace(.deviceRGB),
              let closestSwatch = AnnotationSwatch.allCases.min(by: { first, second in
                  colorDistance(from: first.nsColor, to: rgbColor)
                      < colorDistance(from: second.nsColor, to: rgbColor)
              }) else {
            return
        }

        annotationColor = closestSwatch
    }

    private func colorDistance(from first: NSColor, to second: NSColor) -> CGFloat {
        guard let firstRGB = first.usingColorSpace(.deviceRGB),
              let secondRGB = second.usingColorSpace(.deviceRGB) else {
            return .greatestFiniteMagnitude
        }

        let red = firstRGB.redComponent - secondRGB.redComponent
        let green = firstRGB.greenComponent - secondRGB.greenComponent
        let blue = firstRGB.blueComponent - secondRGB.blueComponent
        return red * red + green * green + blue * blue
    }

    private func normalizedLinkURL(from value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let candidate: String
        if trimmed.contains("://") || trimmed.lowercased().hasPrefix("mailto:") {
            candidate = trimmed
        } else {
            candidate = "https://\(trimmed)"
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else {
            return nil
        }

        if scheme == "mailto" {
            guard !components.path.isEmpty else {
                return nil
            }
        } else {
            guard let host = components.host, !host.isEmpty else {
                return nil
            }
        }

        return components.url
    }

    private func applyCurrentStyle(to annotation: PDFAnnotation) {
        if annotation.hasSubtype(.freeText) {
            annotation.font = .systemFont(ofSize: fontSize)
            annotation.fontColor = annotationColor.nsColor
        } else if annotation.hasSubtype(.highlight) {
            annotation.color = annotationColor.nsColor.withAlphaComponent(0.45)
        } else if annotation.hasSubtype(.underline) || annotation.hasSubtype(.strikeOut) {
            annotation.color = annotationColor.nsColor.withAlphaComponent(0.85)
        } else if annotation.hasSubtype(.link) {
            annotation.color = NSColor.systemBlue
            annotation.border = border(lineWidth: 1)
        } else {
            annotation.color = annotationColor.nsColor
        }
    }

    private func canRegenerateAppearance(for annotation: PDFAnnotation) -> Bool {
        annotation.hasSubtype(.freeText)
            || annotation.hasSubtype(.text)
            || annotation.hasSubtype(.highlight)
            || annotation.hasSubtype(.underline)
            || annotation.hasSubtype(.strikeOut)
            || annotation.hasSubtype(.link)
            || annotation.hasSubtype(.ink)
            || annotation.hasSubtype(.line)
            || annotation.hasSubtype(.square)
            || annotation.hasSubtype(.circle)
    }

    private func refreshSelectedAnnotationLocation() {
        guard let annotation = selectedAnnotation else {
            selectedAnnotationPageIndex = nil
            return
        }

        guard let page = annotation.page,
              let document else {
            selectedAnnotation = nil
            selectedAnnotationPageIndex = nil
            selectedAnnotationText = ""
            return
        }

        guard let pageIndex = pageIndex(of: page, in: document) else {
            selectedAnnotation = nil
            selectedAnnotationPageIndex = nil
            selectedAnnotationText = ""
            return
        }

        selectedAnnotationPageIndex = pageIndex
        if annotation.hasSubtype(.link) {
            loadLinkTarget(from: annotation)
        }
    }

    private func remapInternalLinks(
        in copiedPages: [(source: PDFPage, copy: PDFPage)],
        sourceDocument: PDFDocument,
        sourceRange: ClosedRange<Int>
    ) {
        for pair in copiedPages {
            let sourceAnnotations = pair.source.annotations
            let copiedAnnotations = pair.copy.annotations

            for annotationIndex in copiedAnnotations.indices.reversed() {
                guard annotationIndex < sourceAnnotations.count else {
                    continue
                }

                let sourceAnnotation = sourceAnnotations[annotationIndex]
                let copiedAnnotation = copiedAnnotations[annotationIndex]
                guard sourceAnnotation.hasSubtype(.link),
                      sourceAnnotation.url == nil,
                      let sourceDestination = sourceAnnotation.destination,
                      let sourceTargetPage = sourceDestination.page else {
                    continue
                }

                guard let sourceTargetIndex = pageIndex(of: sourceTargetPage, in: sourceDocument),
                      sourceRange.contains(sourceTargetIndex) else {
                    pair.copy.removeAnnotation(copiedAnnotation)
                    continue
                }

                let copiedTargetIndex = sourceTargetIndex - sourceRange.lowerBound
                guard copiedPages.indices.contains(copiedTargetIndex) else {
                    pair.copy.removeAnnotation(copiedAnnotation)
                    continue
                }

                copiedAnnotation.url = nil
                copiedAnnotation.destination = PDFDestination(
                    page: copiedPages[copiedTargetIndex].copy,
                    at: sourceDestination.point
                )
            }
        }
    }

    private func removeInternalLinks(
        targeting targetPage: PDFPage, in document: PDFDocument
    ) -> [PDFAnnotationListChange] {
        var changes: [PDFAnnotationListChange] = []
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else {
                continue
            }

            let linksToRemove = page.annotations.filter { annotation in
                annotation.hasSubtype(.link)
                    && annotation.url == nil
                    && annotation.destination?.page === targetPage
            }
            guard !linksToRemove.isEmpty else { continue }
            let before = page.annotations
            for annotation in linksToRemove {
                page.removeAnnotation(annotation)
            }
            changes.append(PDFAnnotationListChange(page: page, before: before, after: page.annotations))
        }
        return changes
    }

    private func clampedAnnotationOrigin(for bounds: CGRect, on page: PDFPage) -> CGPoint {
        let pageBounds = page.bounds(for: .cropBox)
        let x: CGFloat
        let y: CGFloat

        if bounds.width >= pageBounds.width {
            x = pageBounds.minX
        } else {
            x = min(max(bounds.minX, pageBounds.minX), pageBounds.maxX - bounds.width)
        }

        if bounds.height >= pageBounds.height {
            y = pageBounds.minY
        } else {
            y = min(max(bounds.minY, pageBounds.minY), pageBounds.maxY - bounds.height)
        }

        return CGPoint(x: x, y: y)
    }

    private func pageIndex(of page: PDFPage, in document: PDFDocument) -> Int? {
        let index = document.index(for: page)
        return (0..<document.pageCount).contains(index) ? index : nil
    }

    private func exportName(suffix: String) -> String {
        let baseName = fileURL?.deletingPathExtension().lastPathComponent ?? "Dokument"
        return "\(baseName)-\(suffix).pdf"
    }

    private func confirmOverwriteIfNeeded(_ urls: [URL]) -> Bool {
        let existingNames = urls
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map(\.lastPathComponent)
        guard !existingNames.isEmpty else {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Vorhandene Dateien ersetzen?"
        alert.informativeText = existingNames.joined(separator: "\n")
        alert.addButton(withTitle: "Ersetzen")
        alert.addButton(withTitle: "Abbrechen")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func writePages(
        in range: ClosedRange<Int>,
        to url: URL,
        preparedDocument: PDFDocument
    ) -> Bool {
        guard requirePermission(.exportPages) else { return false }
        guard (try? pdfWriter.write(preparedDocument, to: url)) != nil else {
            statusMessage = "Die ausgewählten Seiten konnten nicht gesichert werden."
            return false
        }

        let unit = range.count == 1 ? "Seite" : "Seiten"
        statusMessage = "\(range.count) \(unit) nach \(url.lastPathComponent) extrahiert"
        return true
    }

    private func writeSplitDocument(
        afterPageAt splitIndex: Int,
        firstPartURL: URL,
        secondPartURL: URL,
        preparedParts: (first: PDFDocument, second: PDFDocument)
    ) -> Bool {
        guard requirePermission(.exportPages) else { return false }
        guard firstPartURL.standardizedFileURL != secondPartURL.standardizedFileURL else {
            statusMessage = "Für beide Teile werden unterschiedliche Dateinamen benötigt."
            return false
        }

        let fileManager = FileManager.default
        guard !isDirectory(at: firstPartURL, using: fileManager),
              !isDirectory(at: secondPartURL, using: fileManager) else {
            statusMessage = "Das Dokument konnte nicht vollständig geteilt werden."
            return false
        }

        let firstStagingURL = stagingURL(for: firstPartURL)
        let secondStagingURL = stagingURL(for: secondPartURL)
        defer {
            removeFileIfPresent(at: firstStagingURL, using: fileManager)
            removeFileIfPresent(at: secondStagingURL, using: fileManager)
        }

        guard preparedParts.first.write(to: firstStagingURL),
              preparedParts.second.write(to: secondStagingURL) else {
            statusMessage = "Das Dokument konnte nicht vollständig geteilt werden."
            return false
        }

        var installedOutputs: [InstalledOutput] = []
        do {
            installedOutputs.append(
                try installStagedOutput(
                    at: firstStagingURL,
                    destinationURL: firstPartURL,
                    using: fileManager
                )
            )
            installedOutputs.append(
                try installStagedOutput(
                    at: secondStagingURL,
                    destinationURL: secondPartURL,
                    using: fileManager
                )
            )
        } catch {
            for output in installedOutputs.reversed() {
                rollbackInstalledOutput(output, using: fileManager)
            }
            statusMessage = "Das Dokument konnte nicht vollständig geteilt werden."
            return false
        }

        for output in installedOutputs {
            if let backupURL = output.backupURL {
                removeFileIfPresent(at: backupURL, using: fileManager)
            }
        }

        statusMessage = "Dokument nach Seite \(splitIndex + 1) in zwei PDFs geteilt"
        return true
    }

    private struct InstalledOutput {
        let destinationURL: URL
        let backupURL: URL?
    }

    private func stagingURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(destinationURL.lastPathComponent).klarfolio-\(UUID().uuidString).tmp.pdf"
        )
    }

    private func backupURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(destinationURL.lastPathComponent).klarfolio-\(UUID().uuidString).backup"
        )
    }

    private func installStagedOutput(
        at stagingURL: URL,
        destinationURL: URL,
        using fileManager: FileManager
    ) throws -> InstalledOutput {
        let destinationExists = fileManager.fileExists(atPath: destinationURL.path)
        let existingBackupURL = destinationExists ? backupURL(for: destinationURL) : nil

        if let existingBackupURL {
            try fileManager.moveItem(at: destinationURL, to: existingBackupURL)
        }

        do {
            try fileManager.moveItem(at: stagingURL, to: destinationURL)
        } catch {
            if let existingBackupURL {
                try? fileManager.moveItem(at: existingBackupURL, to: destinationURL)
            }
            throw error
        }

        return InstalledOutput(
            destinationURL: destinationURL,
            backupURL: existingBackupURL
        )
    }

    private func rollbackInstalledOutput(
        _ output: InstalledOutput,
        using fileManager: FileManager
    ) {
        removeFileIfPresent(at: output.destinationURL, using: fileManager)
        if let backupURL = output.backupURL,
           fileManager.fileExists(atPath: backupURL.path) {
            try? fileManager.moveItem(at: backupURL, to: output.destinationURL)
        }
    }

    private func removeFileIfPresent(at url: URL, using fileManager: FileManager) {
        guard fileManager.fileExists(atPath: url.path) else {
            return
        }
        try? fileManager.removeItem(at: url)
    }

    private func isDirectory(at url: URL, using fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private func defaultAnnotationBounds(on page: PDFPage, width: CGFloat, height: CGFloat) -> CGRect {
        let pageBounds = page.bounds(for: .cropBox)
        let x = pageBounds.midX - width / 2
        let y = pageBounds.midY - height / 2
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func border(lineWidth: CGFloat) -> PDFBorder {
        let border = PDFBorder()
        border.lineWidth = lineWidth
        border.style = .solid
        return border
    }
}
