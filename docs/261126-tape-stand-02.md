# Tape: Stand 02

Stand vom 26. November 2026, abends. Für den Start eines neuen Threads.

Ergänzt `261126-tape-sequence-stand-01.md` vom Mittag (Projekt-Dokument). Dessen Abschnitte 3 (Sequence, gebaut), 4 (Zahlen), 7 (Entschieden, Not now) und die Prompts 8.3 und 8.4 gelten weiter. Die Stand-Datei `docs/261106-tape-stand-01.md` im Repo beschreibt den 6. November und ist überholt.

## 1. Worum es geht

Tape ist Maiks nativer macOS-Audio-Editor ("Studio Tools Tape") mit den Modes Single, Multi, Compare und Sequence. Heute ging es nicht um Features, sondern um Datensicherheit: Was passiert mit Aufnahmen und unbenannten Projekten beim Schließen, Beenden und Starten.

- Repo: `~/code/apps/Tape`, GitHub `throughtheocean/Tape`, Branch `main`
- Berichte von Cursor: `docs/report.md`, Datenmodell: `docs/datenmodell.md`
- Bundle-ID: `com.runningoncliffs.tape`, Version im Projekt noch 0.10.0

## 2. Arbeitsweise

- Claude schreibt die Prompts, Cursor baut und berichtet, Claude nimmt ab. Prompts sind Englisch, in Maiks Ich-Form, und liegen immer als Projekt-Dokument unter `claude/`.
- Projekt-Dokumente liegen nicht auf dem Mac. Braucht Cursor eines als Datei, schreibt Claude eine Kopie nach `docs/` im Repo.
- Cursor staged und committet nie von sich aus. Maik committet, oder er beauftragt es ausdrücklich.
- Der Repo-Ordner lässt sich mit dem Thread verbinden. Claude liest dann Bericht, Diff und Code direkt und kann committen. Bauen und Tests laufen dort nicht, die Shell ist eine Linux-VM ohne Xcode. Push geht nur von Maiks Mac (SSH-Key).
- Fragen, die Cursor als Karte stellt, beantwortet Claude mit einem Text für das Detailfeld.

## 3. Git

`main` und `origin/main` sind gleich, Stand 26. November abends.

- `a0f27be`: Sequence mit Master und Pre-Master.
- `b0ebc58`: Schließen-Frage, Herkunft, Papierkorb, Paket-Sperre, Pre-Master-Match für Loops.
- `520a4e9`: Aufnahme-Frage vor Schließen und Beenden.
- Uncommittet: nur dieses Dokument und der Crash-Prompt in `docs/`.

## 4. Heute gebaut und abgenommen

**Schließen eines unbenannten Projekts**

| Projekt | Frage | Return | Letzter Knopf |
|---|---|---|---|
| Leer | keine | | |
| Eine Datei von der Platte, unverändert | keine | | |
| Komplett als Mix exportiert, seitdem unverändert | keine | | |
| Ein Track, Dateien von der Platte mit Änderungen | "Export the audio before closing?" | Export Audio… | Don't Save (Command D) |
| Ein Track, eigenes Audio | "Export the audio before closing?" | Export Audio… | Move to Trash (Command Delete) |
| Mehrere Tracks oder Sequenz, kein eigenes Audio | "Save this project before closing?" | Save Project… | Don't Save |
| Mehrere Tracks oder Sequenz, eigenes Audio | "Save this project before closing?" | Save Project… | Move to Trash |

- **Eigenes Audio** ist Audio, das nur im Paket liegt. Gezählt wird nach Herkunft: `recorded`, `processed(from:)`, `consolidated(path, bookmark, size, modified)` als optionales Feld `origin` pro Quelle, ohne neue Formatnummer.
  - Aufnahmen zählen, auch Takes außerhalb der Timeline ("1 of them no longer on the timeline").
  - Verarbeitetes Audio folgt seiner Wurzel. Aus einer Aufnahme zählt es nicht extra, aus einer Datei von der Platte ist es kein eigenes Audio. Ist die Wurzel weg, zählt es.
  - Eine konsolidierte Kopie zählt, wenn das Original fehlt oder sich geändert hat (Größe, Datum).
  - Ohne Herkunft heißt es "audio files" statt "recordings". Das gilt für alte Dokumente und für alles, was 0.10.0 gesichert hat.
- **Papierkorb:** Ein Paket mit eigenem Audio wird nie gelöscht, es wandert in den Papierkorb.
- **Export Audio… aus der Frage:** Datei von der Platte im eigenen Format und Ordner als "<name> edit", Aufnahme im Format der Aufnahmeleiste. Nach fertigem Export schließt das Fenster ohne zweite Frage.
- **Reduzierter Export:** AAC, 16 Bit, niedrigere Rate oder weniger Kanäle zählen bei eigenem Audio nicht als exportiert.
- **Überschreiben beim Export:** Jeder Export schreibt in eine versteckte Datei und tauscht sie mit einem `rename` ein.

**Beenden**

- Beenden stellt die Sichern-Frage nie und löscht kein Projekt, das etwas enthält. Leere unbenannte Projekte werden entfernt.
- Die alte Frage "Save this project or export its audio before quitting?" bleibt, überspringt aber Projekte, bei denen nichts zu verlieren ist.

**Start**

- Der Ordner `~/Library/Application Support/Tape/Untitled/` ist die Wahrheit. Jedes Paket darin, das etwas enthält, öffnet beim Start. Die Liste in den Einstellungen gilt nur noch für gesicherte Projekte.
- Ein Paket, das nicht öffnet, bleibt liegen und wird in einem Hinweis genannt.
- **Sperre:** Jedes offene Paket hält ein `flock` auf `.tape-lock`. Ein zweites Tape überspringt gesperrte Pakete beim Start und meldet "is open in another Tape", wenn man sie von Hand öffnet. Auf Volumes ohne Sperren öffnet Tape wie bisher.

**Aufnahme**

- Command W und Command Q stoppen einen laufenden Take nicht mehr. Erst kommt "A recording is running." mit Keep Recording (Return, Escape) und Stop Recording (ohne Taste). Die Aufnahme läuft weiter, solange die Frage offen ist. Gilt auch für gesicherte Projekte und für Abmelden oder Neustart des Macs.

**Pre-Master-Match** (Prompt 8.1 aus dem Sequence-Stand, erledigt)

- Kanten zählen, Loop-Test besteht, bei knapper Entscheidung "Check alignment: two positions fit almost equally" mit Confirm.

**Tests**

- Selbsttests laufen in `/tmp/tape-selftest/Untitled`, nie in Maiks echtem Ordner. Die Test-Kommandos sind nur im Debug-Build.
- TapeCore: 211 Tests laut Cursor. Zwei Tests arbeiten mit zwei echten Prozessen (`scripts/selftest-two-tapes.sh`, `scripts/selftest-record-quit.sh`).
- Alle Zahlen stammen aus Cursors Läufen. Von Claude geprüft sind Bericht, Diff und Code, nicht Build und Tests.

**Nebenbei behobene Fehler**

- Ein Projekt, dessen einziger Take rückgängig gemacht war, galt als leer und wurde beim Schließen ohne Frage gelöscht.
- Zwei neue Projekte in derselben Sekunde bekamen dasselbe Paket.

## 5. Kompatibilität

- 0.10.0 und alle Builds vor heute kennen weder `origin` noch die Sperre.
- 0.10.0 verwirft `origin` beim Sichern. Tape zählt danach vorsichtig, es geht nichts verloren. Pre-Master verliert 0.10.0 weiterhin.
- Builds vom 25. und 26. November vor `b0ebc58` öffnen Dokumente mit `origin` nur lesend.
- Deshalb: die anderen zwei Macs aktualisieren, bevor dort mit echten Dokumenten gearbeitet wird.

## 6. Offen bei Cursor, in dieser Reihenfolge

1. **Take übersteht einen Absturz.** `docs/261126-tape-crash-take-cursor-prompt-01.md`. Bekannt ist: Nach `kill -9` mitten im Take liegt die Datei im Paket, aber nicht auf der Timeline. Ob sie spielt, ist ungeprüft. Erst nach Maiks Test mit dem echten Album.
2. **Clean-Version.** Projekt-Dokument `261125-tape-sequence-clean-cursor-prompt-01.md`.
3. **Matched Fades.** Projekt-Dokument `261125-tape-sequence-versions-cursor-prompt-03.md`.
4. **Nachbesserungen Sequence.** Prompt 8.3 im Sequence-Stand. Im Bericht nicht zu finden, also nie gelaufen.
5. **UI-Liste.** Prompt 8.4 im Sequence-Stand. Ebenfalls nie gelaufen.

## 7. Offen bei Maik

- **Build nach Applications kopieren.** Beim nächsten Start öffnen fünf alte Pakete vom 12. bis 22. November, vermutlich Reste früherer Testläufe. Mit Don't Save schließen.
- **Von Hand prüfen:** WAV öffnen, trimmen, schließen. WAV öffnen, nichts ändern, schließen. Aufnehmen, Command W, Escape, weiter aufnehmen. Beenden und neu starten mit einem unbenannten Projekt.
- **Echter Test in Sequence:** Kopie von GateOfYears-A, echte Pre-Master hinzufügen, die drei niedrigsten Scores und jede "Not aligned"-Zeile notieren. Dreimal erbeten.
- **Loopback-Test** für das Overdub-Timing, seit Wochen offen.
- **Release 0.11** und die anderen Macs aktualisieren.
- **Frage ohne Antwort:** Wo werden Artist, Album und Ziellänge pro Seite gesetzt?

## 8. Entschieden heute

- Beenden ist nie gefährlicher als ein Absturz: kein Löschen, keine Sichern-Frage.
- Was nur im Paket existiert, geht in den Papierkorb, nie direkt weg.
- Bei einem Track ist die Audiodatei das erste Angebot, das Projekt das zweite.
- Die Marke "komplett exportiert" lebt nur im Speicher. Nach einem Neustart fragt Tape wieder.
- Eine laufende Aufnahme wird nie ohne Rückfrage gestoppt.
- Das Wort ist "project", nicht "session" oder "document".
- Tape ist nicht zu groß an Features. Zu groß ist der Anteil, der nur gegen synthetische Tests gebaut und nie mit echtem Material benutzt wurde. Deshalb: erst testen und 0.11 veröffentlichen, dann weiterbauen.

## 9. Dokumente

Projekt-Dokumente unter `claude/`:

- `261126-tape-close-question-cursor-prompt-01.md`: Beenden, Zählung, Papierkorb. Gebaut.
- `261126-tape-close-question-cursor-prompt-02.md`: Ordner als Wahrheit, Sperre, Audiodatei zuerst. Gebaut.
- `261126-tape-recording-guard-cursor-prompt-01.md`: Aufnahme-Frage. Gebaut.
- `261126-tape-crash-take-cursor-prompt-01.md`: Take nach Absturz. Offen.
- `261126-tape-sequence-stand-01.md`: Stand vom Mittag, für Sequence weiter gültig.
- `261126-tape-stand-02.md`: dieses Dokument.

Kopien im Repo unter `docs/`: dieses Dokument und der Crash-Prompt.
