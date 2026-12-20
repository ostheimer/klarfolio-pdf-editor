import AppKit
import SwiftUI

/// Snapshot of the main document window, independent of AppKit so the
/// presentation rules can be tested without a running window server.
struct DocumentWindowState: Equatable {
    var isMiniaturized = false
    var isFullScreen = false
    var isZoomed = false
}

/// One step needed to bring the document window large into the foreground.
enum DocumentWindowPresentationStep: Equatable {
    case openNewWindow
    case deminiaturize
    case zoom
    case bringToFront
    case activateApp
}

enum DocumentWindowPresentationPlan {
    /// Steps for a PDF opened from Finder or `open`. `nil` means no document
    /// window exists (closed by the user or not created yet).
    static func steps(
        for window: DocumentWindowState?,
        openingNewWindowIfNeeded: Bool = true
    ) -> [DocumentWindowPresentationStep] {
        guard let window else {
            // The new window reports back through `AppDelegate.register`,
            // which presents it once it exists.
            return openingNewWindowIfNeeded ? [.openNewWindow, .activateApp] : [.activateApp]
        }

        var steps: [DocumentWindowPresentationStep] = []
        if window.isMiniaturized {
            steps.append(.deminiaturize)
        }
        // A window in macOS full screen already fills its own space; zooming it
        // would leave full screen. A large window is wanted, never full screen.
        if !window.isFullScreen && !window.isZoomed {
            steps.append(.zoom)
        }
        steps.append(.bringToFront)
        steps.append(.activateApp)
        return steps
    }
}

@MainActor
protocol DocumentWindowPresenting: AnyObject {
    /// Brings the document window large into the foreground. Returns `false`
    /// if no window existed; a new one is then requested when allowed.
    @discardableResult
    func presentDocumentWindow(openingNewWindowIfNeeded: Bool) -> Bool

    /// Also true for a window in the Dock or of a hidden app.
    func hasDocumentWindow() -> Bool
}

/// AppKit implementation for the SwiftUI `WindowGroup` with id `main`.
@MainActor
final class AppKitDocumentWindowPresenter: DocumentWindowPresenting {
    static let mainWindowIdentifierPrefix = "main"

    private let openMainWindow: () -> Void
    private var deminiaturizeObserver: NSObjectProtocol?

    init(openMainWindow: @escaping () -> Void) {
        self.openMainWindow = openMainWindow
    }

    @discardableResult
    func presentDocumentWindow(openingNewWindowIfNeeded: Bool) -> Bool {
        unhideApplication()
        let window = mainDocumentWindow()
        let state = window.map {
            DocumentWindowState(
                isMiniaturized: $0.isMiniaturized,
                isFullScreen: $0.styleMask.contains(.fullScreen),
                isZoomed: $0.isZoomed
            )
        }

        let steps = DocumentWindowPresentationPlan.steps(
            for: state,
            openingNewWindowIfNeeded: openingNewWindowIfNeeded
        )
        for step in steps {
            switch step {
            case .openNewWindow:
                openMainWindow()
            case .deminiaturize:
                window?.deminiaturize(nil)
            case .zoom:
                if let window { zoomWhenRestored(window) }
            case .bringToFront:
                window?.makeKeyAndOrderFront(nil)
                // Raises the window even while the system still treats another
                // app as active (cooperative activation since macOS 14).
                window?.orderFrontRegardless()
            case .activateApp:
                NSApplication.shared.activate()
            }
        }
        return window != nil
    }

    func hasDocumentWindow() -> Bool {
        unhideApplication()
        return mainDocumentWindow() != nil
    }

    /// Hidden apps (Cmd-H) report their windows as invisible; unhide first so
    /// the existing window is found instead of opening a second one.
    private func unhideApplication() {
        if NSApplication.shared.isHidden {
            NSApplication.shared.unhide(nil)
        }
    }

    /// Zooming a window that is still coming back from the Dock has no effect,
    /// so wait for the end of the restore animation in that case.
    private func zoomWhenRestored(_ window: NSWindow) {
        guard window.isMiniaturized else {
            if !window.isZoomed { window.zoom(nil) }
            return
        }
        // Only one pending zoom at a time; a newer open replaces it.
        if let deminiaturizeObserver {
            NotificationCenter.default.removeObserver(deminiaturizeObserver)
        }
        deminiaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                if let observer = self?.deminiaturizeObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self?.deminiaturizeObserver = nil
                }
                guard let window, !window.isZoomed,
                      !window.styleMask.contains(.fullScreen) else { return }
                window.zoom(nil)
            }
        }
    }

    private func mainDocumentWindow() -> NSWindow? {
        let candidates = NSApplication.shared.windows.filter { window in
            window.identifier?.rawValue.hasPrefix(Self.mainWindowIdentifierPrefix) == true
                && (window.isVisible || window.isMiniaturized)
        }
        return candidates.first { $0.isKeyWindow }
            ?? candidates.first { $0.isMainWindow }
            ?? candidates.first { !$0.isMiniaturized }
            ?? candidates.first
    }
}

/// Hands SwiftUI's `openWindow` action to the app delegate, so a PDF opened
/// after the last window was closed gets a fresh document window.
struct MainWindowOpenerRegistration: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    let register: (@escaping () -> Void) -> Void

    func body(content: Content) -> some View {
        content.onAppear {
            let openWindow = openWindow
            register { openWindow(id: "main") }
        }
    }
}
