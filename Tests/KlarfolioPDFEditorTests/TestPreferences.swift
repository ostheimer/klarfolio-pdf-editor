import Foundation
import Testing

/// Einstellungen für Tests, die nur im Arbeitsspeicher liegen (#47).
///
/// `UserDefaults(suiteName:)` legt je Name eine Datei in `~/Library/Preferences` an, und
/// `removePersistentDomain(forName:)` leert sie nur. Hier entsteht keine Datei, auch nicht,
/// wenn ein Testlauf abbricht. Jede Instanz ist eigenständig; ein „Neustart“ der App im Test
/// bekommt dieselbe Instanz.
final class TestPreferences: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        // Ohne Suite-Namen entsteht keine eigene Datei; alle Zugriffe landen in `values`.
        super.init(suiteName: nil)!
    }

    /// Alles, was gespeichert wurde.
    var storedValues: [String: Any] { lock.withLock { values } }

    override func object(forKey defaultName: String) -> Any? { lock.withLock { values[defaultName] } }

    override func set(_ value: Any?, forKey defaultName: String) {
        if let value {
            precondition(
                PropertyListSerialization.propertyList(value, isValidFor: .binary),
                "Echte Einstellungen können diesen Wert nicht speichern: \(defaultName)"
            )
        }
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }

    // Eigene Einstiege von UserDefaults; ohne sie gingen Werte an die echten Einstellungen.
    override func set(_ value: Int, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) { fatalError("In Tests nicht unterstützt") }
    override func url(forKey defaultName: String) -> URL? { fatalError("In Tests nicht unterstützt") }

    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func array(forKey defaultName: String) -> [Any]? { object(forKey: defaultName) as? [Any] }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? NSNumber)?.intValue ?? 0 }
    override func bool(forKey defaultName: String) -> Bool { (object(forKey: defaultName) as? NSNumber)?.boolValue ?? false }
    override func double(forKey defaultName: String) -> Double { (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey defaultName: String) -> Float { (object(forKey: defaultName) as? NSNumber)?.floatValue ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { storedValues }
}

@Suite("Einstellungen für Tests")
struct TestPreferencesTests {
    @Test("Werte bleiben im Arbeitsspeicher der Instanz und erreichen die echten Einstellungen nicht")
    func valuesStayInMemory() {
        let preferences = TestPreferences()
        let prefix = "KlarfolioTestPreferences.\(UUID().uuidString)."
        preferences.set(3, forKey: prefix + "int")
        preferences.set(true, forKey: prefix + "bool")
        preferences.set(1.5, forKey: prefix + "double")
        preferences.set(Float(2.5), forKey: prefix + "float")
        preferences.set("Text", forKey: prefix + "string")
        preferences.set(Data([1, 2]), forKey: prefix + "data")
        preferences.set(["a"], forKey: prefix + "array")
        preferences.set(["k": 1], forKey: prefix + "dictionary")

        #expect(preferences.integer(forKey: prefix + "int") == 3)
        #expect(preferences.object(forKey: prefix + "int") as? Int == 3)
        #expect(preferences.bool(forKey: prefix + "bool"))
        #expect(preferences.double(forKey: prefix + "double") == 1.5)
        #expect(preferences.float(forKey: prefix + "float") == 2.5)
        #expect(preferences.string(forKey: prefix + "string") == "Text")
        #expect(preferences.data(forKey: prefix + "data") == Data([1, 2]))
        #expect(preferences.stringArray(forKey: prefix + "array") == ["a"])
        #expect(preferences.dictionary(forKey: prefix + "dictionary")?["k"] as? Int == 1)
        #expect(preferences.storedValues.count == 8)

        #expect(TestPreferences().storedValues.isEmpty)
        for key in preferences.storedValues.keys {
            #expect(UserDefaults.standard.object(forKey: key) == nil)
        }

        preferences.removeObject(forKey: prefix + "int")
        #expect(preferences.object(forKey: prefix + "int") == nil)
        #expect(preferences.integer(forKey: prefix + "int") == 0)
    }
}
