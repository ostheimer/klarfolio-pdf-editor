# Datenschutzhinweis für Klarfolio PDF Editor

**Stand: 16. August 2026 – Entwurf vor Veröffentlichung**

Dieser Text beschreibt die in diesem Repository dokumentierte, lokale Version von Klarfolio PDF Editor. Vor einer öffentlichen Veröffentlichung muss die verantwortliche Stelle im folgenden Abschnitt ergänzt und der Text gegen den tatsächlich ausgelieferten Build geprüft werden. Bis dahin ist dies **keine veröffentlichungsfertige Datenschutzerklärung**.

## Verantwortliche Stelle und Kontakt

- Name/Firma: **[vor Veröffentlichung ergänzen]**
- Anschrift: **[vor Veröffentlichung ergänzen]**
- E-Mail für Datenschutzanfragen: **[vor Veröffentlichung ergänzen]**

## Verarbeitung in der App

Klarfolio PDF Editor öffnet PDF-Dateien und – wenn du dies auswählst – Bilddateien über die macOS-Dateiauswahl, den Finder oder „Öffnen mit“. Du entscheidest, welche Dateien die App öffnen oder speichern darf. Die App verarbeitet den Inhalt dieser Dateien auf deinem Mac, damit sie angezeigt, durchsucht, organisiert und mit einfachen PDF-Anmerkungen versehen werden können.

Wenn du speicherst oder „Sichern unter“ verwendest, schreibt die App die PDF an den von dir gewählten Speicherort. Die App übermittelt den Inhalt deiner Dokumente nach dem aktuellen Produktumfang nicht an Server des Anbieters oder an Dritte.

Für den Lesekomfort speichert die App zusätzlich die zuletzt angezeigte Seite und von dir angelegte persönliche Seiten-Lesezeichen in den lokalen macOS-App-Einstellungen. Diese Angaben werden pro Dokument unter einer gehashten Dokumentkennung geführt; lesbare Dateipfade und PDF-Inhalte werden nicht als Persistenzschlüssel gespeichert. Persönliche Lesezeichen verändern die PDF-Datei nicht. Leseposition und Lesezeichen verlassen nach dem aktuellen Funktionsumfang nicht deinen Mac und werden nicht mit einem Konto oder einer Cloud synchronisiert.

Solange ein Dokument ungespeicherte Änderungen enthält, legt die App zum Schutz vor einem Absturz eine Sicherung davon in ihrem eigenen Bereich auf deinem Mac ab, zusammen mit Dateiname und Speicherort. Sie wird beim Speichern, beim Verwerfen und beim regulären Beenden gelöscht. Nach einem Absturz bleibt sie, bis du beim Start `Wiederherstellen` oder `Verwerfen` wählst. Sie verlässt deinen Mac nicht und ist von Time Machine ausgenommen. Passwortgeschützte und signierte PDFs werden nicht gesichert.

Die aktuelle App-Version bietet keine Benutzerkonten, keine Cloud-Synchronisierung, keine Werbung, keine Analyse-/Telemetriedienste und kein eingebundenes Drittanbieter-SDK für Analyse oder Werbung. Sie fordert keine Kontakte, Standort-, Kamera-, Mikrofon- oder Fotomediathek-Berechtigung an. Diese Aussage gilt nur, solange der veröffentlichte Build dem hier dokumentierten Umfang entspricht.

## Lokale Dateien und Löschung

PDFs, Bilder und von dir gespeicherte Ausgaben verbleiben in den von dir gewählten Ordnern. Du kontrollierst diese Dateien selbst und kannst sie im Finder löschen. Persönliche Seiten-Lesezeichen lassen sich unmittelbar in der Reader-Navigation entfernen; Leseposition und Lesezeichen werden getrennt von der PDF als lokale App-Einstellungen geführt. Die App betreibt nach dem aktuellen Umfang keinen Dienst, auf dem sie Kopien deiner Dokumente, Konten oder Nutzungsprofile vorhält. Daher kann über die App keine serverseitige Löschung angefordert werden.

## Empfänger und Übermittlungen

Nach dem aktuellen Produktumfang gibt es keine Empfänger von Dokumentinhalten, keine Datenweitergabe zu Werbe- oder Analysezwecken und keine beabsichtigte Übermittlung in Drittländer. Betriebssystem- und App-Store-Dienste von Apple unterliegen ihren eigenen Datenschutzinformationen; dieser Hinweis beschreibt nicht deren Verarbeitung.

## Produktwebsite

Die statische Produktwebsite verwendet keine Analytik, Werbepixel, Kontaktformulare oder nicht erforderlichen Cookies. Sie speichert ausschließlich die gewählte Sprache Deutsch/Englisch im lokalen Browserspeicher (`klarfolio-language`), damit diese Auswahl auf weiteren Seiten und bei späteren Besuchen erhalten bleibt. Beim Abruf der Website kann der Browser technisch erforderliche Anfragedaten wie IP-Adresse und User-Agent an den noch festzulegenden Hosting-Anbieter übermitteln. Betreiber-, Hosting- und Kontaktangaben sind vor Veröffentlichung zu ergänzen.

## Deine Rechte und Fragen

Soweit Datenschutzrecht auf eine Verarbeitung durch die oben genannte verantwortliche Stelle anwendbar ist, kannst du dich über die angegebene Kontaktadresse insbesondere zu Auskunft, Berichtigung, Löschung, Einschränkung, Widerspruch oder Datenübertragbarkeit erkundigen. Da die App in diesem Umfang keine Nutzerkonten und keine serverseitigen Dokumentkopien führt, können lokale Dateien unmittelbar von dir verwaltet und gelöscht werden.

## Änderungen dieses Hinweises

Wenn eine spätere Version zum Beispiel Cloud-Funktionen, Supportformulare, Absturzberichte, Analyse, Werbung oder Drittanbieter-SDKs ergänzt, wird dieser Hinweis vor Veröffentlichung aktualisiert. Die App-Store-Datenschutzangaben müssen dann ebenfalls überprüft und angepasst werden.

## Veröffentlichung und Store-Angaben

Apple verlangt für macOS-Apps eine öffentlich erreichbare Datenschutz-URL und zutreffende Angaben zu den Datenpraktiken in App Store Connect. Für den aktuell dokumentierten Build ist im App-Store-Connect-Fragebogen die Option **„No, we do not collect data from this app“** nur dann passend, wenn die finale Build-Prüfung weiterhin keine Übertragung oder Speicherung von Daten außerhalb des Geräts und keine entsprechenden Drittanbieterpartner ergibt. Apples Definition von „collect“ und die Schritte für diese Angabe sind in den offiziellen [App-Privacy-Details](https://developer.apple.com/app-store/app-privacy-details/) und der [App-Store-Connect-Hilfe](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/) dokumentiert.

Vor Einreichung sind mindestens die Platzhalter für verantwortliche Stelle und Kontakt zu ersetzen und dieser Text unter einer öffentlichen HTTPS-URL zu veröffentlichen. Eine lokale Zusammenfassung ist in der App unter `Hilfe > Datenschutz …` erreichbar und muss beim finalen QA-Lauf mit diesem Text abgeglichen werden. Die offenen Punkte sind als Release-Gates in der [internen Release-Checkliste](../internal/app-store-release.md) erfasst.
