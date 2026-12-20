import AppKit

enum RecoveryDecision {
    case restore
    case discard
    case later
}

/// The question at the first start after an unexpected end.
@MainActor
enum RecoveryPrompt {
    static func ask(about info: RecoveryInfo) -> RecoveryDecision {
        let alert = NSAlert()
        alert.messageText = "Ungespeicherte Änderungen wiederherstellen?"
        alert.informativeText = message(for: info)
        alert.accessoryView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 1))
        alert.addButton(withTitle: "Wiederherstellen")
        alert.addButton(withTitle: "Verwerfen")
        alert.addButton(withTitle: "Später")
        alert.buttons[0].setAccessibilityIdentifier("recovery.restore")
        alert.buttons[1].setAccessibilityIdentifier("recovery.discard")
        alert.buttons[2].setAccessibilityIdentifier("recovery.later")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[2].keyEquivalent = "\u{1b}"

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .restore
        case .alertSecondButtonReturn:
            return .discard
        default:
            return .later
        }
    }

    static func message(for info: RecoveryInfo, now: Date = Date(), calendar: Calendar = .current) -> String {
        let text = "Klarfolio wurde unerwartet beendet. Deine Änderungen an „\(shortened(info.displayName))“ "
            + "sind gesichert, Stand \(time(of: info.savedAt, now: now, calendar: calendar))."
        switch info.original {
        case .unchanged:
            return text + " Das Original ist unverändert."
        case .changed:
            return text + " Achtung: Das Original wurde danach noch geändert."
        case .missing:
            return text + " Das Original ist nicht mehr am bisherigen Ort."
        case .none, .unknown:
            return text
        }
    }

    private static func time(of date: Date, now: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_AT")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        let clock = "um \(formatter.string(from: date)) Uhr"

        if calendar.isDate(date, inSameDayAs: now) { return "heute \(clock)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "gestern \(clock)"
        }
        formatter.dateFormat = "dd.MM.yyyy"
        return "\(formatter.string(from: date)) \(clock)"
    }

    /// Keeps beginning and end, which usually carry the meaning.
    private static func shortened(_ name: String, limit: Int = 60) -> String {
        guard name.count > limit else { return name }
        return "\(name.prefix(limit / 2)) … \(name.suffix(limit / 2 - 3))"
    }
}
