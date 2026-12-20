import Foundation
import PDFKit

/// All annotations of one page before and after a change, in their order.
struct PDFAnnotationListChange {
    let page: PDFPage
    let before: [PDFAnnotation]
    let after: [PDFAnnotation]
}

/// One form field before and after a change.
struct PDFFormValueChange {
    struct Value: Equatable {
        var text: String?
        var state: PDFWidgetCellState
        var modificationDate: Date?
    }

    let annotation: PDFAnnotation
    let before: Value
    var after: Value
}

/// What a change did, in both directions. It refers to the living pages and
/// annotations of the open document and never copies the document, so a step
/// stays small even for large PDFs.
enum PDFEdit {
    case insertPages([PDFPage], at: Int)
    /// `links` lists the pages that lost links to the removed page.
    case removePage(PDFPage, at: Int, links: [PDFAnnotationListChange])
    case movePage(PDFPage, from: Int, to: Int)
    case rotatePage(PDFPage, from: Int, to: Int)
    case cropPage(PDFPage, from: CGRect, to: CGRect)
    case annotations([PDFAnnotationListChange])
    case moveAnnotation(PDFAnnotation, on: PDFPage, from: CGRect, to: CGRect, previousDate: Date?, date: Date?)
    case formValues([PDFFormValueChange])

    /// Undoing needs the same permission as the change itself.
    var operation: PDFOperation {
        switch self {
        case .insertPages, .removePage, .movePage, .rotatePage: .assemblePages
        case .cropPage: .cropPage
        case .annotations, .moveAnnotation: .annotate
        case .formValues: .fillForms
        }
    }

    var changesPageOrder: Bool {
        switch self {
        case .insertPages, .removePage, .movePage: true
        case .rotatePage, .cropPage, .annotations, .moveAnnotation, .formValues: false
        }
    }

    /// Joins typing in one field or dragging one annotation into one step.
    /// Returns nil when `next` is something else.
    func merged(with next: PDFEdit) -> PDFEdit? {
        switch (self, next) {
        case let (.moveAnnotation(first, page, from, _, previousDate, _),
                  .moveAnnotation(second, _, _, to, _, date)) where first === second:
            return .moveAnnotation(first, on: page, from: from, to: to, previousDate: previousDate, date: date)
        case let (.formValues(first), .formValues(second))
            where first.count == second.count
                && zip(first, second).allSatisfy({ $0.annotation === $1.annotation }):
            return .formValues(zip(first, second).map {
                PDFFormValueChange(annotation: $0.annotation, before: $0.before, after: $1.after)
            })
        default:
            return nil
        }
    }

    /// True when a merged step ends where it began.
    var hasNoEffect: Bool {
        switch self {
        case let .moveAnnotation(_, _, from, to, _, _):
            return from == to
        case let .formValues(changes):
            return changes.allSatisfy {
                $0.before.text ?? "" == $0.after.text ?? "" && $0.before.state == $0.after.state
            }
        default:
            return false
        }
    }
}

/// The steps of the open document that can be undone and redone.
struct PDFChangeHistory {
    struct Change {
        let id = UUID()
        let name: String
        var edit: PDFEdit
        /// The page that was shown before the change.
        let pageIndexBefore: Int
        /// Bookmarks that lost their page through this step or its undo.
        var droppedBookmarks: [PDFPageBookmark] = []
    }

    private(set) var undoStack: [Change] = []
    private(set) var redoStack: [Change] = []
    /// The state before the first step.
    private var initialState = UUID()
    /// Nil while no saved file matches any state, for example for a new PDF.
    private var savedState: UUID?
    private var mergeableChange: UUID?

    private var currentState: UUID { undoStack.last?.id ?? initialState }
    var isAtSavedState: Bool { savedState == currentState }

    /// Another document, or one whose steps no longer fit. Counts as unsaved
    /// until `markSaved()`.
    mutating func reset() {
        self = PDFChangeHistory()
    }

    /// The next change starts a new step, so the saved state stays reachable.
    mutating func markSaved() {
        savedState = currentState
        mergeableChange = nil
    }

    /// With `merging`, a change that continues the last step extends it. If
    /// that leads back to where the step began, the step is dropped and
    /// returned, so that the caller can restore its beginning exactly.
    mutating func record(_ edit: PDFEdit, name: String, pageIndexBefore: Int, merging: Bool = false) -> PDFEdit? {
        redoStack = []
        if merging, let last = undoStack.last, last.id == mergeableChange,
           let merged = last.edit.merged(with: edit) {
            guard !merged.hasNoEffect else {
                undoStack.removeLast()
                mergeableChange = nil
                return merged
            }
            undoStack[undoStack.count - 1].edit = merged
            return nil
        }
        let change = Change(name: name, edit: edit, pageIndexBefore: pageIndexBefore)
        undoStack.append(change)
        mergeableChange = change.id
        return nil
    }

    mutating func noteDroppedBookmarks(_ bookmarks: [PDFPageBookmark]) {
        guard !undoStack.isEmpty else { return }
        undoStack[undoStack.count - 1].droppedBookmarks += bookmarks
    }

    mutating func finishUndo(droppedBookmarks: [PDFPageBookmark]) {
        guard var change = undoStack.popLast() else { return }
        change.droppedBookmarks = droppedBookmarks
        redoStack.append(change)
        mergeableChange = nil
    }

    mutating func finishRedo(droppedBookmarks: [PDFPageBookmark]) {
        guard var change = redoStack.popLast() else { return }
        change.droppedBookmarks = droppedBookmarks
        undoStack.append(change)
        mergeableChange = nil
    }
}
