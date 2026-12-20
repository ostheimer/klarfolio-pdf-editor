# Sicheres Speichern und Sicherung ungespeicherter Änderungen (#31)

## Befund vor der Änderung

Gemessen am 20.12.2026 auf macOS 26.7.3 mit `PDFDocument.write(to:)` direkt auf eine vorhandene Datei, wie `saveDocument()` es tat:

| Fall | Ergebnis |
| --- | --- |
| Prozess während des Schreibens hart beendet, interne Platte (je 24 Zeitpunkte, eigene Quelle und fremdes Ziel) | Original bytegleich oder vollständig ersetzt. |
| Dasselbe auf einem externen Laufwerk | Im Regelfall unversehrt, aber das Ziel fehlt kurz beziehungsweise hat 0 Bytes: Ein Abbruch in diesem Moment kostet das Original. |
| **Volles Laufwerk** | **PDFKit löscht das Original und meldet `false`.** |
| Öffnen über eine symbolische Verknüpfung | Speichern schlägt fehl. |

## Speichern

`SafePDFWriter` schreibt in den Ersatzordner des Systems (`itemReplacementDirectory`). Er liegt auf demselben Laufwerk wie das Ziel und ist anders als eine versteckte Nachbardatei auch in der App-Sandbox erlaubt. Erst wenn die neue Datei auf der Platte liegt, sich öffnen lässt und alle Seiten enthält, tauscht `replaceItemAt` sie aus; Rechte, Markierungen und Erstelldatum bleiben. Bei jedem Fehler bleiben Original und offene Änderungen unverändert. Schreibgeschützte Dateien werden nicht umgangen. Auch der Seitenexport nutzt diesen Weg. Fehlt das Original nach einem gescheiterten Austausch, bleibt der Ersatzordner stehen, damit keine Fassung verloren geht.

## Sicherung

- `RecoveryStore` hält je laufender App genau eine Sicherung unter `Application Support/<Bundle-ID>/Recovery/<Sitzung>/`, in der Sandbox also im Container der App. Geschrieben wird direkt in diesen Ordner, nicht über einen Zwischenordner des Systems. Nur der Benutzer darf sie lesen, Time Machine ist ausgenommen.
- Gesichert wird nach zwei Sekunden Pause, bei durchgehender Arbeit spätestens nach 20 Sekunden, nie beim Scrollen, Ziehen oder in einem Dialog. PDFKit muss dafür auf dem Hauptthread schreiben; dauert das lange, werden die Abstände entsprechend größer.
- Eine Sperrdatei zeigt, ob die Sitzung noch läuft. Das System löst die Sperre bei jedem Prozessende; eine Sicherung ohne Sperre stammt deshalb immer von einem unerwarteten Ende.
- Speichern, Verwerfen und reguläres Beenden löschen die Sicherung, ebenso Rückgängig oder Wiederholen, wenn es zum gespeicherten Stand zurückführt. Scheitert eine neue Sicherung, bleibt die vorherige gültig und die App versucht es nach 30 Sekunden erneut.
- Aufgeräumt wird nur, was nachweislich keine Sicherung enthält. Was gerade nicht lesbar ist oder ein unbekanntes Format hat, bleibt liegen und wird nicht angeboten.
- Verschlüsselte, signierte und unklare PDFs werden nie gesichert.
- Ein wiederhergestelltes Dokument hat bewusst keine Datei: `Speichern` öffnet `Sichern unter` mit Name und Ordner des Originals. So wird das Original nur ersetzt, wenn der Benutzer das bestätigt, und die Sandbox braucht keine zusätzliche Berechtigung.

## Hinweis nach einem Absturz

Einmal je Start, nach dem Erscheinen des Fensters und nach einer aus dem Finder geöffneten PDF, fragt die App „Ungespeicherte Änderungen wiederherstellen?“ (Entwurf vom Inhaber am 20.12.2026 freigegeben).

- **Wiederherstellen** öffnet die Sicherung als ungespeichertes Dokument. Weitere, ältere Sicherungen bleiben für den nächsten Start, weil nur ein Dokument offen sein kann.
- **Verwerfen** löscht diese Sicherung und fragt nach der nächsten.
- **Später** (auch `Esc`) ändert nichts; die Frage kommt beim nächsten Start wieder.

Größe und Änderungszeit des Originals stehen in der Sicherung. Wurde das Original danach geändert, sagt der Hinweis das, und `Sichern unter` schlägt einen Namen mit dem Zusatz „(wiederhergestellt)“ vor, damit ältere Änderungen neuere Arbeit nicht mit einer Bestätigung ersetzen.
