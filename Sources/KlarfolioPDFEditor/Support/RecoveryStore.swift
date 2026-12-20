import Foundation
import PDFKit

/// Tells whether a file was changed, without reading its contents.
struct FileState: Codable, Equatable {
    var size: Int
    var modifiedAt: Date

    init?(path: String) {
        // The file behind a symbolic link counts, just as when saving.
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
              let size = attributes[.size] as? Int,
              let modifiedAt = attributes[.modificationDate] as? Date else {
            return nil
        }
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

/// Describes a backup of unsaved changes without containing the document.
struct RecoveryInfo: Codable, Equatable {
    var displayName: String
    /// Only used to suggest name and folder when saving a restored document.
    var originalPath: String?
    /// The original as it was when it was opened or last saved.
    var originalState: FileState?
    var savedAt: Date
    var pageCount: Int
    var currentPageIndex: Int
    /// The personal bookmarks of the unsaved document and those of the
    /// original at that time. Missing in backups of older versions.
    var bookmarks: [PDFPageBookmark]? = nil
    var originalBookmarks: [PDFPageBookmark]? = nil

    enum Original: Equatable {
        case none, unchanged, changed, missing, unknown
    }

    /// Compares with the file as it is now.
    var original: Original {
        guard let originalPath else { return .none }
        guard let originalState else { return .unknown }
        if let current = FileState(path: originalPath) {
            return current == originalState ? .unchanged : .changed
        }
        return access(originalPath, F_OK) != 0 && errno == ENOENT ? .missing : .unknown
    }

    /// Older changes must never be one confirmation away from replacing
    /// newer work, so the original's name is not suggested in that case.
    var suggestedFileName: String {
        switch original {
        case .none, .unchanged, .missing:
            return displayName
        case .changed, .unknown:
            let name = displayName as NSString
            return "\(name.deletingPathExtension) (wiederhergestellt).pdf"
        }
    }
}

/// Keeps one backup of the unsaved document per running app, only on this Mac.
///
/// Every session owns a directory and holds an exclusive lock on a file in it.
/// The system drops that lock when the process ends in any way, so an unlocked
/// directory with a backup always belongs to a session that ended unexpectedly:
/// regular endings delete their backup.
@MainActor
final class RecoveryStore {
    private nonisolated static let recordName = "info.json"
    private nonisolated static let lockName = "lock"

    /// A locked session directory. Releasing the object releases the lock.
    fileprivate final class Session {
        let directory: URL
        private let lockDescriptor: Int32

        init?(directory: URL) {
            let flags = O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_CREAT
            let descriptor = open(directory.appendingPathComponent(RecoveryStore.lockName).path, flags, 0o600)
            guard descriptor >= 0 else { return nil }
            self.directory = directory
            lockDescriptor = descriptor
        }

        deinit { close(lockDescriptor) }
    }

    /// Names the PDF it belongs to. It is written last and atomically, so it
    /// never points to an incomplete or a different backup.
    private struct Record: Codable {
        var info: RecoveryInfo
        var documentName: String
    }

    /// A backup left behind by a session that ended unexpectedly.
    struct Pending {
        let info: RecoveryInfo
        fileprivate let documentURL: URL
        fileprivate let session: Session
    }

    private let rootDirectory: URL
    private let writer: SafePDFWriter
    private let fileManager = FileManager.default
    private var session: Session?

    init(rootDirectory: URL, writer: SafePDFWriter = SafePDFWriter()) {
        self.rootDirectory = rootDirectory
        self.writer = writer
    }

    /// In the App Sandbox this lies inside the app's own container.
    static func standard(bundle: Bundle = .main) -> RecoveryStore? {
        guard let identifier = bundle.bundleIdentifier,
              let support = try? FileManager.default.url(
                  for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
              ) else {
            return nil
        }
        return RecoveryStore(
            rootDirectory: support
                .appendingPathComponent(identifier, isDirectory: true)
                .appendingPathComponent("Recovery", isDirectory: true)
        )
    }

    func save(_ document: PDFDocument, info: RecoveryInfo) throws {
        let directory = try currentSession().directory
        // The previous backup stays valid until the new one is complete.
        let documentURL = directory.appendingPathComponent("\(UUID().uuidString).pdf")
        do {
            try writer.writeNew(document, to: documentURL)
            try JSONEncoder().encode(Record(info: info, documentName: documentURL.lastPathComponent))
                .write(to: directory.appendingPathComponent(Self.recordName), options: .atomic)
        } catch {
            try? fileManager.removeItem(at: documentURL)
            throw error
        }
        let contents = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for outdated in contents where outdated.pathExtension == "pdf"
            && outdated.lastPathComponent != documentURL.lastPathComponent {
            try? fileManager.removeItem(at: outdated)
        }
    }

    /// Call after saving, deliberately discarding, or a regular quit.
    func discardCurrent() {
        guard let session else { return }
        delete(session.directory)
        self.session = nil
    }

    /// Backups of ended sessions, newest first. Only leftovers that provably
    /// contain no backup are removed; what cannot be read now stays untouched.
    func pending() -> [Pending] {
        let directories = (try? fileManager.contentsOfDirectory(
            at: rootDirectory, includingPropertiesForKeys: nil
        )) ?? []

        return directories.compactMap { directory -> Pending? in
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  directory.lastPathComponent != session?.directory.lastPathComponent,
                  let ended = Session(directory: directory) else {
                return nil // a running session, or not one of ours
            }
            let recordURL = directory.appendingPathComponent(Self.recordName)
            guard let data = try? Data(contentsOf: recordURL),
                  let record = try? JSONDecoder().decode(Record.self, from: data) else {
                // The record is written last: without it nothing was secured.
                if Self.isMissing(recordURL) { delete(directory) }
                return nil
            }
            let documentURL = directory.appendingPathComponent(
                URL(fileURLWithPath: record.documentName).lastPathComponent
            )
            guard SafePDFWriter.isCompletePDF(at: documentURL, pageCount: record.info.pageCount) else {
                if Self.isMissing(documentURL) || Self.isReadable(documentURL) { delete(directory) }
                return nil
            }
            return Pending(info: record.info, documentURL: documentURL, session: ended)
        }
        .sorted { $0.info.savedAt > $1.info.savedAt }
    }

    /// Reads into memory, so the document never depends on the backup file.
    func document(of pending: Pending) -> PDFDocument? {
        (try? Data(contentsOf: pending.documentURL)).flatMap(PDFDocument.init(data:))
    }

    /// The backup becomes the running session's own, without a moment in which
    /// the restored changes are not backed up.
    func adopt(_ pending: Pending) {
        discardCurrent()
        session = pending.session
    }

    func remove(_ pending: Pending) {
        delete(pending.session.directory)
    }

    /// The record goes first, so an interrupted deletion is never offered.
    private func delete(_ directory: URL) {
        try? fileManager.removeItem(at: directory.appendingPathComponent(Self.recordName))
        try? fileManager.removeItem(at: directory)
    }

    private nonisolated static func isMissing(_ url: URL) -> Bool {
        access(url.path, F_OK) != 0 && errno == ENOENT
    }

    private nonisolated static func isReadable(_ url: URL) -> Bool {
        (try? Data(contentsOf: url)) != nil
    }

    private func currentSession() throws -> Session {
        // The folder may have been removed from outside meanwhile.
        if let session, fileManager.fileExists(atPath: session.directory.path) { return session }
        session = nil
        try fileManager.createDirectory(
            at: rootDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        // Unsaved document contents must not travel into Time Machine backups.
        var root = rootDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)

        let directory = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        guard let created = Session(directory: directory) else {
            try? fileManager.removeItem(at: directory)
            throw CocoaError(.fileWriteUnknown)
        }
        session = created
        return created
    }
}

/// Decides when the next backup may run. Writing a PDF blocks the interface
/// (about 0.2 s for 600 pages), so wait for a pause and spread out slow ones.
struct RecoverySchedule {
    var quietPeriod: TimeInterval = 2
    var maximumDelay: TimeInterval = 20
    private(set) var oldestUnsecuredChange: Date?
    private(set) var lastDuration: TimeInterval = 0

    /// Returns the delay from `now` until the backup should run.
    mutating func change(at now: Date) -> TimeInterval {
        let oldest = oldestUnsecuredChange ?? now
        oldestUnsecuredChange = oldest
        let quiet = max(quietPeriod, lastDuration * 5)
        let latest = oldest.addingTimeInterval(max(maximumDelay, lastDuration * 50))
        return max(0, min(quiet, latest.timeIntervalSince(now)))
    }

    mutating func finished(duration: TimeInterval) {
        oldestUnsecuredChange = nil
        lastDuration = duration
    }

    mutating func reset() {
        oldestUnsecuredChange = nil
    }
}
