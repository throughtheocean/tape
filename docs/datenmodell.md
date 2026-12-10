# Tape data model and renderer

## Package

A `.tape` package holds `project.json` and an `Audio` folder with the recorded and rendered files. Imported files stay where they are (external sources) until Consolidate copies them in.

`project.json`'s `version` is the oldest format that holds everything in it (`ProjectFile.version(for:)`), so a document only needs a newer Tape when it uses something newer: 2 without a sequence, 3 with one, 4 once a row has a pre-master or a clean, or the switch is on Pre-master or Clean (the clean is an optional field; no new number) (`ProjectFile.latestVersion` is 4).

A build never saves over a document it does not fully know (`TapePackage.open`, `ProjectFile.NewerDocument`): a `version` above `latestVersion`, or any field the build would drop. Fields are compared by decoding the file, encoding it again and comparing the key paths of both (`ProjectFile.unknownFields`; arrays as `[]`, the migrated `document.regions` ignored). Such a document opens and plays, the window says why it will not be saved ("not saved: newer document" in the title, an alert once), and `TapePackage.save` refuses, also when the file on disk became newer since it was opened.

`project.json` has two parts: `document` (what is saved and undone) and `view` (where the window was, not undone).

While a Tape has a package open, it holds an exclusive `flock` on `.tape-lock` in the package root (`PackageLock`; never in `sources/`, never counted as audio). Another Tape that cannot take it leaves the package alone. The system drops the lock when the process ends; a clean close removes the file. Save… and Save As… keep or retake it at the new place. Where no lock can be taken for another reason (no lock support, read-only volume or package), the package opens without one.

## Document

- `sessionRate`, `channelCount`: set by the first audio that enters an empty document (import, drop or recording).
- `sources`: one `SourceRef` per file: id, name, location (inside the package or external with a bookmark), sample rate, channel count, frame count, pre-roll frames for recordings, and `origin` for files in the package: `recorded`, `processed` (with the id of the source it was made from) or `consolidated` (with the path, bookmark, and optionally `size` and `modified` of the original when it was copied). `origin` is optional and changes no format number. Also optional: `relativePath`, the place of an external file from the folder the `.tape` package is in, set at every save for files in that folder or below and absent otherwise (see "Files that are not where they were"). A package file without an `origin` counts as audio that exists nowhere else. A consolidated copy counts too once its original is gone or its size or modification date differ from the stored ones (`OwnAudio`); without `size` and `modified` only its existence is checked.
- `tracks`: ordered top to bottom. Each has id, name, color, `gainDB`, `pan` (-1 to 1), `mute`, `solo`, `magnetic` and `magneticStart` (written only when on).
- `regions`: id, name, `trackId`, `sourceId`, `sourceIn`/`sourceOut` (frames in the source), `position` (frame on the timeline), `gainDB`, `fadeIn`/`fadeOut` (length, shape, blend), `anchor` (only on connected regions, see below).
- `master`: `gainDB`.

All positions and lengths are frames at the session rate.

## Sequence

`document.sequence` (optional; only written when there is one):

- `artist`, `album`, `defaultGap` (seconds a new entry starts with, 2.0), `sideTarget` (`kind`: `lp33`, `lp45` or `free`; `seconds`: 1200, 780, 1200, editable).
- `items`: the rows in order. A track is stored inline as its entry's fields, a side break as `{"sideBreak": id}`. Breaks are rows of their own, so tracks move across sides by moving past them.
- An entry: `id`, `file`, `title` (the file name without extension at first, `SequenceEntry.title(for:)`), `trimStart`, `trimEnd` (absent while untrimmed: the end follows the file), `fadeIn`/`fadeOut` (the same `Fade` as regions), `gap` (seconds after the track, signed; below 0 is not settable yet), `note`.
- `file`: `path`, `bookmark`, `size`, `modified` (the stamp a changed file is recognized by), `sampleRate`, `channelCount`, `frameCount`, `bitDepth` (0 for lossy), `isFloat`, and the optional `relativePath` as for sources. In a self-contained copy also `inPackage` (the file's place from the package root, `files/…`) and `origin` (`consolidated` with the original's path, bookmark, size and date); both optional, no format number.

Trims and fade lengths are frames of the file at its own rate, so they stay right when the playback rate changes. The same file may be in the sequence twice. Nothing in the sequence ever writes to a source file.

### Facts and decisions

In memory a sequence owns only its decisions; what is true of the files is stored once per project (`Project.facts`, `SequenceFacts`), and `Project.sequence` is the join of the two, so readers see the entries described above. The file on disk is unchanged: it is written from the join and read back into the stores.

Several sequences (0.16, `SequenceSets.swift`): `Project.sequences` lists them in menu order (`SequenceName`: id, name; the only one has no name and the fixed id `Project.firstSequenceID`). The shown one's rows are `sequenceRows`, the others' are parked by id, and `showSequence` swaps them without an undo step. `newSequence` (no rows, the shown one's artist, album, gap and side target), `duplicateSequence` (every row with a new id and the same track, side breaks with new ids, the note), `renameSequence` and `deleteSequence` (the next is shown, the one before at the end; with one left its name is cleared) are edits. Facts are shared: `sequenceFileIDs` and `allSequenceFiles` cover every sequence (the self-contained copy, own audio, the file check and relative paths see each file once), Replace File and a move retitle and rescale rows of the track in every sequence, and a new row joins a track any sequence has. `Project ==` compares the parked sequences joined (by id and name) besides the shown one. `changesSequence(from:)` tells a sequence edit from a change to facts only; `TapeDocument.UndoShows` makes undo and redo of a row edit show its sequence, of a facts change stay on the shown one, and of New, Duplicate, Rename and Delete restore the shown one as stored.

On disk one sequence is written exactly as before. Two or more are format 5 (`ProjectFile.sequencesVersion`, `latestVersion`; older builds refuse it as newer): beside the joined `sequence` (the shown one) the document has `sequenceFiles` (`{id, file}`), `sequenceTracks` (`{id, master, premaster?, alignedPair?, ownAlignment?, clean?, cleanPair?, cleanOwnAlignment?}`), `pairAlignments` (`{pair, alignment}`, the pair is (master, pre-master) or (master, clean) `contentID`s), `sequences` (`{id, name, artist, album, defaultGap, sideTarget, engineerNote?, items: [{row: {id, track, title, trimStart, trimEnd?, fadeIn, fadeOut, gap, note}} | {sideBreak}]}`) and `activeSequence`, each list sorted by id. Only records some row of some sequence reaches are written. Reading format 5 takes the records and ignores the joined `sequence`. `ViewState.sequenceViews` (by sequence id: playhead, selection, scroll; only with two or more) keeps each sequence's place; the switch (`sequenceVersion`) and Match Loudness stay per project.

- Decisions (`SequenceRows`): artist, album, default gap, side target, the order with side breaks, and per row (`SequenceRow`) title, trims, fades, gap, note and the id of the track it plays.
- Files (`facts.files`, by id): one `SequenceFile` record per path, with the stamp it was taken with. Changed, missing and moved are kept per file (`TapeDocument.fileStates`, by file id), so every row that plays a file shows the same state, and taking a new bounce takes it for all of them.
- Tracks (`facts.tracks`, `SequenceTrack`): the master's file id, the pre-master's and the clean's file id (both optional), `cleanPair` and `cleanOwnAlignment` for the clean as below for the pre-master, and `alignedPair`, the pair of `contentID`s the alignment was found, set or confirmed for (`ownAlignment` holds an offset an older document saved without versions).
- Alignments (`facts.alignments`, by pair of `contentID`s, `PremasterAlignmentRecord`): offset, confidence, set by hand, close call, difference and its confirmation. A pair aligned or confirmed once is so for every track that plays it: the background match runs once per pair (`TapeDocument.aligningPair`), and a row whose files are a pair with a record takes it (`adoptAlignment`) instead of matching again.

Two rows with the same master share a track: a row added for a file the sequence already plays joins the first track with that master, pre-master included, so Replace File… or a new pre-master on one changes both. Reading a document, rows share a track only when both their files are the same; two rows that knew one file differently keep the later stamp, and two that knew one pair differently keep the confirmed alignment, then the one set by hand, then the surer match (the only case where reading and writing back changes the file).

Facts change only through the calls on `Project`: `updateFile` (the same file known anew: moved, a bounce taken, located), `relocate`, `replaceMaster`, `setPremaster`, `removePremaster`, `setClean`, `removeClean`, `updateAlignment` and `adoptAlignment` (both with a version: `.premaster` or `.clean`). `SequenceEntry.file`, `.premaster` and `.clean` have no public setter, so the app cannot write them; a file or alignment that reaches `Project.sequence` anyway is not taken: the old one stays, it is logged, and a Debug build stops (`Project.stopsAtFactWrite`).

`view.sequence` (whether the Sequence view is shown), `view.sequencePlayhead` (its own playhead, frames at the playback rate) and `view.sequenceVersion` (`master` or `premaster`: the switch; absent means `master`; on Clean it is written `premaster` plus `view.sequenceClean: true`, so an older build reads a switch it knows and, not knowing the key, opens the document read-only) are view state. Match Loudness is not saved; it is off when a document opens. `view.sequenceTitleWidth` (points, absent for the default) is the TRACK column as dragged in the Sequence list; it is clamped to 150 points up to half the list's width when shown.

### Master and pre-master

An entry's `file` is its master. `premaster` (absent without one, so older documents read unchanged) holds the optional second version of the same track:

- `file`: a `SequenceFile` like the master's, with its own stamp, so changed, moved, missing and Locate work for it on their own.
- `offset`: seconds; where the master's first sample lies in the pre-master, in time (so different rates need no conversion). Negative when the pre-master starts later than the master. Absent until found.
- `confidence`: 0 to 1, how clear the automatic match was. Below `PremasterAlignment.clearConfidence` (0.5) the row is *not aligned*: the offset is kept but not used.
- `setByHand`: written only when true (Align Pre-master…). An automatic run never overwrites such an offset, and neither replacing a file nor a change on disk clears it; only Find Again, taken, does.
- `difference`: the difference check (`PremasterDifference`): `versions` (the two `contentID`s) and `offset` it ran for, `spans` (start and end, master seconds, absent when none), `toEnd` (the last span runs to the master's end: probably another edit) and `confirmed` (each written only when true). It holds only for those files at that offset (`holds`). Otherwise the check runs again in the background, and a confirmation carries over only to the same finding for the same files (`stored(previous:)`). A changed or replaced file therefore always loses it.
  Nothing new is written for the difference view (0.17.0). The pre-master's and the clean's findings over the same spans (each end within 0.5 s, `TapeDocument.sharedDifference`) show as one, and their Confirm sets `confirmed` on both in one undo step (`confirmDifferences`). What a span looks like (`DifferenceExplanation`) is computed on demand from the check's envelopes and kept in memory only (`TapeDocument.explanations`). `PremasterAlignment.Envelope` keeps each hop's mean band level (`bandMeans`) beside the band levels, so a band's absolute level is `bands + bandMeans`. The open view (`EditorController.differencePanel`) is not saved.
- `closeCall` (`PremasterCloseCall`): the last automatic match was a close call. `other` (seconds, the second place), `gap` (fit at the offset less fit there), `confirmed` (written only when true). For the files of `alignedVersions`, like the match; every automatic match taken (`PremasterSource.take`) replaces it, an offset set by hand clears it. It makes `isAligned` true: the offset plays. Unconfirmed (`isCloseCall`) the row says "Check alignment: two positions fit almost equally" with both offsets (status `.closeCall`), Confirm (`confirmAlignment`, one undo step) sets `confirmed`, and the export blocks it until then; the reference names the other place.
- `alignedVersions`: the master's and the pre-master's `contentID` (a hash of size, modification date, frames and rate, without the path, so a moved or located file is the same) the offset was found, set or confirmed for. When either differs, a found offset is matched again in the background and not used until then; an offset set by hand keeps playing but the row says "File changed, check alignment" (`TapeDocument.needsCheck`, status `.check`) until Confirm (`confirmAlignment`), a new offset set by hand, or Find Again.

Add Pre-masters… scores every master against every file (`PremasterAlignment.score`, the coarse match) and then proposes with `PremasterPairing.propose`:
- Names (`PremasterPairing.names`): lowercased, cut before a whole word "master", "premaster", "pre-master", "pre master", "pre_master" or "mst" (each cut is a candidate, so a title holding such a word still matches). The last all-digit word before the cut, not the first word (a track number), is the revision; words between it and the version word are ignored. The title is reduced to letters and digits. `NameMatch` ranks `.same` (title and revision equal, or neither has one) over `.unknownRevision` over `.differentRevision`; titles pair on their longest shared candidate.
- A file another master claims by `.same` name is not offered by sound. Two or more clear files for one master give `.candidates(n)`: nothing is chosen unless exactly one of them is a `.same` name match. One clear file is chosen as `.name`, `.differentRevision` or `.sound`. With none clear, the single best name match is chosen (it shows "not aligned"). Each file goes to one master, the higher score first.
- After the choice each pair is matched finely and checked (`PremasterAlignment.difference`); Add keeps the check's result on the row.

`PremasterAlignment.difference` says where master and pre-master stop following each other at an offset:
- Hops (10 ms) that say nothing are left out (`usable`):
  - those quiet in both files (40 dB under each file's 95th percentile);
  - the master's own fades at its edges. The master's level is read as a line through the pre-master's (fitted on the middle 80 %, so the limiter's lift of quiet passages is no fall). Where what is left over, smoothed over ±250 ms, falls towards the edge from 1.5 dB under its median, never rising more than 2 dB on the way and reaching 10 dB under it, that part is a fade (`headFall`, `tailFall`, at most half the master).
- 5 s sections of the master are correlated with the pre-master on what is left; a section with under half of it left is undetermined. Sections below 0.6 × the pair's median differ, and neighbours are merged.
- When no section after the last differing part comes back to 0.8 × the median, that part runs to the end (`toEnd`).

The difference check stays on the loudness: on the band shape (below) the lowest right section came to 0.72 of its pair's median (loudness 0.79), the changed sections of the wrong revisions to 0.52–0.63 (loudness 0.31–0.44), a narrower gap from both sides.

The document checks every pre-master that plays and has no check for its files and offset, one at a time in the background after aligning (`needsDifferenceCheck`, `premasterDifference`: checking, failed, clean, differs). Confirm (`confirmDifference`) is one undo step for one row. Export blocks a row that differs unconfirmed, is being checked, or could not be checked; the reference notes a confirmed difference.
Nothing changes until Add (`TapeDocument.addPremasters`, one undo step, offsets and `alignedVersions` written so nothing aligns again).

Title, trims, fades, gap and note belong to the row and apply to both versions. They stay stored as frames of the master; the pre-master gets them through the offset (`SequenceTake.premaster`): its range starts at `offset × rate + trimStart` (scaled to its rate) and is exactly as long as the master's played part. The master's first and last sample therefore define what of the pre-master can play at all: the pre-master's lead-in before the master's start and its tail after the master's end are left out of playback and export. Where the pre-master does not reach a trim edge, `SequenceTake.coverageWarnings` says so with the amount ("Pre-master starts 0.20 s after the trim start", "…, fade in not applied" or "…only partly applied"). Playback is silent there, and the export does not pad.

Export Pre-master writes takes (`PremasterPlan.make(…, premaster:)`, `PremasterExportRow`). Without any pre-master in the sequence every row writes `SequenceTake.master`, as before. With one, every row must give `.take(SequenceTake.premaster)`, or the export is blocked with the row's reason (`PremasterSession.exportRow`: no pre-master, missing, not aligned, aligning, check, close call, master missing). `PremasterPlan.version` says which; there is never a mix. `PremasterTrack.take` is what is written (`SequenceTrackReader(take:)`: its `range`, its fades, integers passed through), `master` the master as it is now. Checks, measurements and coverage warnings are about the written take, and lengths, the tracklist and `PremasterPlan.files` come from its range. The reference lists per track "Exported: the pre-master", the pre-master's and the master's path, size, date and format, the offset with "found (match score)" or "set by hand", the master's trimmed range and the range in the pre-master, plus any coverage warning.

`PremasterAlignment.find` reads each file once (`Envelope`, mono, 10 ms hops): its loudness in dB, and its spectral shape, the levels of eight octave bands from 50 Hz to 12.8 kHz (a window of about 43 ms centred on each hop, at least 1024 samples) less the mean of the hop's bands. A limiter and a fade are a gain on every band at once and leave the shape alone; each band is then set to zero mean and unit spread over the file's hops with music (not 50 dB under its loud level), so a fixed EQ drops out too, and hops without music read zero and agree with nothing.

1. The shapes are correlated over every shift of ±60 s at once (FFT, normalised by the master's whole shape energy and the pre-master's over the overlap, so master music beyond the pre-master file counts against a shift; at least half the master must overlap). The eight highest peaks more than a second apart are the places the music could sit.
2. At each place, the fit is the mean of the shape correlation there and the loudness (`loudness`). The loudness is the correlation on hops where both files have music, less `edgeCost` (0.2) for every second where one file has music (not 40 dB under its loud level) and the other is silent (more than 50 dB under, or outside the pre-master file), all outside the master's own fades as the fade rule (`usable`) finds them at that place. Music meeting silence puts the edge of the music in the wrong place: in looped music with identical bars it is the only thing that tells one bar from the next. It is a cost, not part of the correlation: there, a fade lined up with silence would read as agreement. No fixed part of the master is left out.
3. The fine match refines on a 0.1 ms grid in up to four busy two-second stretches of the master, outside its fades.

The confidence is the best place's fit scaled down when another place comes within 0.15 of it. A match that is not clear is a close call (`Match.alternative`, the second place, refined like the first) when the best fit is at least `closeFit` (0.60; no other track came above 0.47) and the difference check at the best place is clean. An edit (a long version against the edit) fits in two places, before and after the cut, but differs from the cut on, so it stays not aligned. Nothing is ever shifted, stretched or resampled. It runs in the background, one row at a time (`TapeDocument.alignPremasters`).

Each version is measured on its own: `SequenceMeasurementKey(take:)` carries the pre-master's file version and range, and `spanStart`/`spanEnd` when the range reaches outside the file.

For listening both versions play at once as two lanes of one `EditList` (`SequenceTimeline.laneRegions`, lanes `masterLane` and `premasterLane`, `comparing` both): the same regions at the same positions, the pre-master's read `offset × rate` later in its own source. The switch only changes which lane is heard (`PlaybackEngine.compareLane`, a 10 ms crossfade, as the version compare), so a switch while playing stays on the same sample. A row without an aligned pre-master puts its master into the pre-master lane too. Match Loudness turns every heard version down to the quietest of all versions, so every position of the switch is at the same level.

### Clean version

`clean` (absent without one) is a third version of the track, a `PremasterSource` like `premaster`, on the track as an optional file id with its own alignment keyed (master `contentID`, clean `contentID`). It has everything the pre-master has: offset against the master, score, set by hand, close call, check and Confirm, the difference check against the master, coverage warnings, its own measurements (`SequenceTake.aligned(.clean, …)`), Locate, the open-question count, the date rule, the relative path and Save Self-contained Copy. The range comes from the master; title, trims, fades, gap and note stay the row's; nothing about the clean changes a title.

Aligning (`PremasterAlignment.matchClean`): the clean is matched against the master and, when the row's pre-master has a take and an offset P, against the pre-master; the stronger confidence wins (a tie goes to the master). A match against the pre-master at q is stored as P + q, so the offset is always where the master's first sample lies in the clean. The runner aligns every pre-master before any clean. Both scores are kept for the session (`TapeDocument.cleanMatches`, the tooltip, the log), not saved. The difference check runs against the master.

Playback has a third lane (`cleanLane`); a row without a clean puts its pre-master's part there, or its master's. The switch is Master | Pre-master | Clean (keys 1, 2, 3; V back to the position before).

Add Versions… sorts the offered files by name (`PremasterPairing.slot`: "clean" as a word of its own is the clean slot, every other file the pre-master's; "clean" is also a version word the name is cut at) and pairs each slot on its own. Export Pre-master writes the cleans next to the pre-masters (below).

### Sides and files

A side is the run of tracks up to the next break (`SequenceTimeline.sides`): its length is the tracks' played parts and the gaps between them, not the gap after its last track. The side target applies to every kind (`free` means minutes you set, not no target).

The stored `file` is the stamp the sequence last accepted. When the Sequence view is shown (also on open) and whenever Tape becomes active, `SequenceFileState.check` compares it with the disk: another size or date is *changed* (the entry keeps the old stamp, so the row can say so, until the track has been played to its end), no file at the path or the bookmark is *missing*, and a file found through the bookmark at another path is *moved* (the path is updated quietly). Paths are compared after resolving symlinks, so `/tmp` and `/private/tmp` are one place. Replace File gives the row's track another master (`Project.replaceMaster`); every row of the track keeps its trims, fades, gap and note.

A title is either *from the file* or *entered*. Nothing stores which: when the master of a row changes to a file with another name (Replace File…, Replace Master on a drop, Locate with another name, also for every other row of the track), the row's title is compared with the one the old file gives (`SequenceEntry.title(for:)`, the name without extension, as a new row gets it). Equal, it is from the file and becomes the new file's; otherwise it was entered and stays. Nothing else changes a title: not the pre-master, not a changed file on the same path. Clearing a title (empty, Return) sets it to the master's, which then follows again. A title typed to be exactly the file's name counts as from the file.

A master renamed or moved in the Finder (found by its bookmark under another path, `Project.checkSequenceFiles`, on open, on show and when the app becomes active) goes through the same rule: `Project.moveFile` takes the new path and calls the same `followMaster` as Replace File and Locate, for every row whose track has that file as master. A renamed pre-master or clean takes its path and changes no title. Like the new path, the title takes no undo step; the document counts as changed and is saved by autosave. Use File Name as Title (`TapeSequence.useFileNameAsTitle`) sets the selected rows' titles to their master's file name, one undo step; rows already equal do not change. Which rows a Replace File leaves on an entered title (`Project.titlesKept`) is shown once in their status line and not stored. Paste Titles (`TapeSequence.pastedTitles`, `setPastedTitles`) sets the titles of the selected rows in list order, one per non-empty line; nothing marks them, so a pasted title counts as entered like a typed one (unless it is exactly the file's name).

### Files that are not where they were

The same file at another place is not a change (`FileLocator`, `TapeDocument+Locate`). The check above now also runs when a document opens, so the open can count what is missing: external timeline sources whose file is neither at the path nor at the bookmark, plus masters and pre-masters found *missing*, counted by old path.

- Identity: a sequence file by name and `size`, a timeline source by name, `frameCount`, `sampleRate` and `channelCount` (`SourceRef` keeps no size or date). For a sequence file the date decides how it is linked (`FileLocator.Relocation`): the same date within 2 s (`dateTolerance`; some disks round dates) is *same*, another date is *changed*. Of several that fit, the only one with the same date wins, then the one whose folder has the old folder's name; otherwise none (*ambiguous*). A name with another size is *otherSize* and is left alone.
- A folder search reports how many files it has looked at (every 200) and stops, linking nothing, when told to (`FileLocator.index(_:progress:)` returns nil).
- Bookmarks are resolved with `.withoutUI` and `.withoutMounting`: a volume or server that is not mounted is not mounted and nothing is asked; the file counts as missing.
- A folder search indexes the folder and its subfolders by file name (hidden files and package contents skipped). A file located by hand leads to the others: the same folder first, then each old path with the old base swapped for the new one, the base found from the trailing folders both paths share, and one and two levels up (sibling folders).
- Linking is one undo step. A source gets a new `.external(path, bookmark)`. A master or pre-master goes through `Project.relocate`: the file's record is put at the new place, for every row that plays it (trims and fades of a master's rows scale only on another rate), and offsets are kept. When it is *same*, every alignment of a pair with the old content id is kept for the pair with the new one (`difference.versions` rewritten too), so the file keeps its offsets and confirmations. When it is *changed*, only path and bookmark change and the old stamp stays (`inPackage` and `origin` are dropped), so the disk check finds a changed file and everything a changed file does follows: realignment, or a check for an offset set by hand, and no confirmation kept. `replaceProject` reloads every source whose location changed, also on undo, and checks the sequence files again when their paths changed.
- `relativePath` is written into the saved copy only (`Project.withRelativePaths`), for external files in the package's folder or below. On open, a file at that place with the same identity is taken before path and bookmark, quietly and saved at once (`TapeDocument.followingRelativePaths`).
- The timeline compares itself to the last export without places (`Project.timelineWithoutPlaces`), so locating asks for no export on close.

### Self-contained copy

`SelfContainedCopy` plans and makes a package that holds every file a project uses; the project it is made from is not touched (only its pending save is flushed first).

- Layout: `sources/` holds the package's own audio as it was. `files/` holds every external file a region plays and every master, pre-master and clean, at its path below the deepest folder all of them share (`commonFolder`), so files of the same name from different folders both fit. The same file used twice is copied once. Peaks and resampled caches are not copied; the copy makes them again.
- `project.json` of the copy: external sources no region plays are left out. A played external source becomes `.package(fileName: "../files/…")` (resolved from `sources/`, so older builds find it too) with origin `consolidated` (original path, bookmark, size, date). A sequence file gets the absolute path into the copy, no bookmark, `inPackage` and `origin`. Content ids are unchanged (same size, date, length and rate), so offsets and confirmations hold.
- On open, a sequence file with `inPackage` is taken at that place in the package first, wherever the copy is now (`followingRelativePaths`). When the disk there shows the same size and a date within `FileLocator.dateTolerance` (a disk that rounds dates: exFAT, FAT, HFS+), it is relocated as *same*: the stamp takes the disk's date and `carryOver` keeps offsets and confirmations; `inPackage` and `origin` stay. `withRelativePaths` writes no `relativePath` for it.
- Copy: each file is streamed in 4 MB blocks with SHA-256, synchronized, read back past the cache and compared, then gets the original's modification and creation dates to the nanosecond (`utimensat`, `setattrlist`). All of it goes into a temporary folder on the destination's disk (`itemReplacementDirectory`); only when every file is in and checked and `project.json` is written does it move to the destination (a package already there goes to the Trash). Cancel or a failure removes the temporary folder.
- Own audio (the close question): `files/` counts as the package's own audio. Its files go by their source name (`../files/…`), sequence files by `inPackage` with their origin, so they are copies while the original is there as it was and audio that exists nowhere else when it is not. Clean Up Sources looks in `sources/` only.
- The reference file of a pre-master export adds `In project:` and `Original:` lines for a file with `inPackage` and a `consolidated` origin.

### Measurements

`SequenceMeasurement.measure` reads exactly what an export writes (trimmed, faded, at the file's own rate, through `SequenceTrackReader`) and returns sample peak, true peak and integrated loudness (the same `Loudness` code as the meter), frames, rate, depth, channels, the number of places with 3 or more frames at full scale, the first and last sample, and the peak of the last 10 ms. They are kept in the package as a cache, `peaks/sequence-measurements.json`, keyed by `SequenceMeasurementKey` (file version, played range, both fades) and `SequenceMeasurement.version`: an edit that changes what plays gets a new key, older measurements are measured again. `SequenceChecks.run` turns them into warnings; only a missing file blocks (and, in the export, a side with mixed formats is left out).

### Pre-master export

`PremasterOptions` (tracks, sides, numbering by side, gaps only in the tracklist or as silence at the end of each track, track and side name patterns with `{nr}{artist}{album}{title}{side}{version}`) are remembered in the app's settings, not in the document. `PremasterPlan.make` builds the file list, names (unsafe characters replaced, duplicates found case-insensitively), sides and blockers; `PremasterExporter` writes it:

```
YYMMDD-album-premaster-NN/            next free NN, never overwritten
  YYMMDD-album-reference-NN.txt       for the user: every source path, size, date, trims, fades
  artist-album-premaster/             the delivery
    tracklist.txt
    tracks/A1-...-premaster.wav
    tracks/A1-...-clean.wav           with clean versions
    sides/side-A-premaster.wav
    sides/side-A-clean.wav            only when every track of side A has a clean
    reference-masters/A1-...-reference-master.wav   with "Include my masters as reference"
```

Reference masters (`PremasterOptions.includeReference`, remembered, off by default; only in an export of pre-masters): `PremasterPlan.references` are `PremasterTrack`s with `isReference`, the master's own take (`SequenceTake.master`, the row's trims and fades at the master's rate), written by the same reader and writer into `reference-masters/` only, never into tracks or sides, no side files. Their source (`PremasterVersionSource`, was `PremasterCleanSource`) blocks a row whose master is changed and not yet played through; a missing master blocks the row already. No checks run on them; their measurements are only listed. `{version}` is `reference-master` for them (`PremasterNaming.name(_:version:reference:)`); a pattern without it gets `-reference-master`. Tracklist: "All files of a track start at the same moment and have the same length." and "reference-masters/ holds my own masters, for reference only." near the top, a "Reference master" line per track marked "reference only"; reference.txt names the file in the track's block. `PremasterPlan.offeredNote` offers only into a note that is empty or exactly `cleanNote`, `referenceNote` or both: then it holds `cleanNote` when cleans go out (or already did), and `referenceNote` after it, after a blank line, when reference masters go out (or it already did). A note written or edited by the user comes back unchanged. The sheet offers again whenever a box changes, until the note is edited in the sheet. `PremasterPlan.limitedWarnings`: in `tracks`, and on its own in `cleans`, with four tracks or more, more than half with the same true peak within 0.1 dB give "9 of 12 tracks peak at exactly -1.0 dBTP. They look limited. …"; never on `references`, warn only. `limitedChecks` gives each group's `.warning` or, while any of its tracks has no measurement yet, `.waiting(n)` ("Limited check: waiting for 5 tracks"); the sheet plans again as measurements come in while it waits. `PremasterPlan.staleNoteWarnings`: a note that is exactly `cleanNote`, `referenceNote` or both (blank line between) while the export lacks what it describes gets a warning above Export; it never blocks.

Clean versions (`PremasterCleanSource`, `PremasterOptions.includeClean`, not remembered, on whenever the sheet opens): `PremasterPlan.make` takes for each row its clean's take (`.take`), why it cannot go (`.blocked`, which blocks the export while the box is on) or nil for a row without one (`withoutClean`, never blocks). `cleans` are `PremasterTrack`s of `version == .clean`: the same master range, trims and fades placed through the clean's offset, at the clean's rate, so in time as long as the pre-master unless one of them does not cover the range (a coverage warning with the amount). `SequenceChecks.run` runs a second time on the clean files; its findings read "A1 Title, clean: …". `cleanSides` are written only when every row of the side has a clean that can go; otherwise `blockedReason` names the tracks without one. Starts within a side are counted in seconds over every track of the side. `{version}` is `premaster` or `clean` (`premaster` also when masters are written, so those names stay as they were); a pattern without it gets `-clean` appended for clean files. A remembered pattern equal to the old default (`…-premaster`) is read as the new one. `TapeSequence.engineerNote` ("Note to the engineer", left out of the file when empty) is printed at the top of tracklist.txt; the sheet offers `PremasterPlan.cleanNote` when cleans go out and the note is empty, and stores what it holds in the sequence when the export starts (one undo step). With cleans the tracklist has a Version column and a second line per track (its clean with its own levels, or "no clean version"); the reference lists the clean's path, offset with score or "set by hand", range, coverage and a confirmed difference in the track's block.

Everything is written into a hidden `.tape-premaster-<uuid>.partial` folder next to it, each file as `.name.partial` renamed when complete, and the folder takes its final name last; cancel or an error removes it. Integer sources are read as 32-bit integers (exact up to 32-bit), float and lossy sources as 32-bit float (a 64-bit float source is written as 64-bit but carries 32-bit precision), and written by `PremasterWAVWriter` at the source's depth: PCM for up to two channels, `WAVE_FORMAT_EXTENSIBLE` above, IEEE float (format 3 with a `fact` chunk) for float sources and for lossy ones. An untouched sample is the source's sample bit for bit; fades are computed in double precision and rounded once.

### Playback

`SequenceTimeline` lays the sequence out end to end at the playback rate, the rate most entries have (the earlier one on a tie): each track's trimmed part, then its gap, no gap after the last track. A file at another rate is converted for listening by the same resampling cache the timeline uses (`SourceLoader`, keyed by `SequenceFile.versionID`, a hash of path, size and modification date, so a file bounced again gets a new cache entry). Each slot becomes a `Region` with the entry's id, and the sequence plays as an `EditList` without tracks through `EditListRenderer` and `PlaybackEngine`, in stereo (mono feeds both sides): the same code that plays the magnetic timeline. Transitions start `transitionPreRoll` seconds (app setting, 10) before every track end but the last.

## Magnetic tracks and connected regions

A magnetic track is one sequence without gaps, starting at `magneticStart`. What the edits change on it is order, lengths and that start; `position` follows from them. The file still stores every position, so the renderer, export and an older Tape read a magnetic track like any other. The renderer does not know the flag: a magnetic track renders exactly like the same regions on a free track.

Every edit goes through `EditOperations.edit`, which runs the change and then `settle`, against the state before the change:

1. Each magnetic track is laid out from its start in position order. Switching magnetic on sets the start to the first region's position, so a take recorded at bar 9 stays at bar 9. When the region that was first before an edit is still first and the edit moved it, the start moves with it: the first region drags (and nudges) in time and the rest follows. Reordering, deleting the first region or dropping in front of it keeps the start. An empty magnetic track starts where its first region lands. On equal positions a region the edit added goes first, so a drop or a take at a region's start lands before it. Regions on magnetic tracks carry no anchor.
2. A connected region the edit did not touch moves by as much as its anchor moved: `position = anchor.position + offset`. A connected region the edit moved itself keeps the place it was moved to, and its offset is measured again. Gain, fades, track and length are never taken from the anchor.
3. A connection whose anchor is gone (deleted) is dropped; the region keeps its absolute position. Connections do not chain: a region others are connected to cannot be connected itself.

How the edits read on a magnetic track:

- Move: the dragged regions go in after every other region whose middle lies before their new start; the others close up behind them and open a slot for them. Moved onto another track, they leave the sequence and it closes.
- Trim: the end changes the length, everything after it shifts. The start changes `sourceIn` and the region stays where the sequence puts it, so trimming the start also shifts what follows. Followers' connected regions shift with them by exactly the trimmed amount.
- Blade: two regions, no gap. Connected regions at or after the cut move their anchor to the right part.
- Delete: removes and ripples. Forward Delete replaces the region with a gap region of the same length and the same id, so regions connected to it stay connected.
- Drop and recording onto a magnetic track are inserted by their position like a move. Duplicate puts the copies right after the selection and the rest moves along.

Gap regions are silence. Their `sourceId` is reserved (`00000000-0000-0000-0000-00000000000A`), no source has it, and the edit list skips them. Their `sourceIn` starts at 2^40 so the start can be trimmed earlier as freely as the end later. They can be trimmed, moved and deleted like other regions. An older Tape would list them as regions with a missing source.

`anchor` is `{regionId, offset}`: the connected region starts `offset` frames after the anchor's start (negative is allowed). Connecting needs the connected region on a free track and the anchor on a magnetic track. Making a track magnetic removes the anchors of its own regions (the app asks first). Making a track free keeps everything: positions stay, and connections to its regions stay, so a free track can be edited and made magnetic again without losing them.

## Renderer

`EditListRenderer` renders playback and export through the same code. Per output frame:

1. Every region on a track is read from its source, scaled by its gain and fades, and added into that track's buffer. Regions that overlap on one track sum (an Option drag or Option drop keeps both; a plain drag or drop trims what lies under it first, so they only sum when asked to). Regions on different tracks always sum.
2. The track buffer is scaled by the track gain and panned (see below), then added to the mix.
3. Mute silences a track. When any track is soloed, every track that is not soloed is silent.
4. The mix is scaled by the master gain.

"Only" (single view, Option S) is playback state on the window, not part of the document: the shown track plays alone with its gain and pan, whatever mute and solo say, and the master applies. Export and stems ignore it.

Version compare (the Compare view) is playback state too, not saved in the document apart from the view: the edit list carries the first four tracks as `compareTracks`. The playback producer renders each of them isolated, like "Only", side by side into one ring slot (one lane per version), and the render callback plays the lane `PlaybackEngine.compareLane` names. A switch takes effect at the next callback with a 10 ms linear crossfade between the two lanes at the same timeline frames, so it is heard at once rather than after the ring's ~64 ms of rendered audio. The meters read the lane that is heard. Export ignores it.

A jump while playing (`play(from:speed:declick: true)`) fades the old audio still queued in the ring out over 5 ms and the new position in over 5 ms, so a locate or scrub doesn't click; a play from stopped starts on its first sample.

Stems render one track alone with its gain and pan, without the master gain, solo ignored.

## Pan law and track output

Every session plays and renders in stereo, whatever the first source had (`Project.mixChannelCount`). `channelCount` keeps the first source's count; a session recorded with more than two channels keeps them, and pan applies only to two output channels. Mono files are a choice in the export format ("Mono" averages the two channels), not a property of the session.

Every track mixes to stereo.

- Mono regions go through pan with a constant power law, scaled to unity at centre: left gain √2 · cos(θ), right gain √2 · sin(θ), θ = (pan + 1) · π/4. At pan 0 both sides are exactly the source level, so a centred mono file sounds as loud as it did before tracks and stereo sessions existed. At -1 left is +3.01 dB and right is silent. Left² + right² stays 2 at every pan position.
- Stereo regions go through balance: the side away from the pan is attenuated along a quarter cosine, cos(|pan| · π/2); the near side stays at unity. At pan 0 both sides are unity.

The pan law is fixed. It is not a setting, per document or otherwise.

## Process previews

Previews play the document's mix with the target regions swapped for processed copies, so region gain and fades, the track's gain and pan, mute, solo and the master all apply after the process, as after Apply. Processes rendered in Tape (Normalize, Gain and the others) render the copies into memory. The Compressor and Limiter run live: each target region plays through its own Audio Unit as it is read (`LiveAUSource`), in the same 4096 frame slices, with the same latency compensation and the same 2 ms edge crossfade for a partial range as Apply. There is no insert on the master.

## Overdub placement

An overdub is a recording made while playback runs. Its region starts at the timeline frame the player heard when the first live input frame reached the input. The input frames before it (pre-roll) are in the file, hidden before the region start.

```
position = renderFrame(at: captured - inputLatency - outputLatency)

inputLatency  = kAudioDevicePropertyLatency + kAudioDevicePropertySafetyOffset + kAudioStreamPropertyLatency  (input device)
outputLatency = the same three properties                                                                   (default output device)
```

- `captured` is the host time stamp the input tap gives the buffer holding the first live frame, plus that frame's offset in the buffer at the input rate.
- `renderFrame(at:)` maps a host time to a timeline frame through the last buffer playback handed to the output: its first frame and host time (`PlaybackEngine.renderAnchor`), at 1x, in session frames.
- The code is `Overdub.position` in TapeCore, tested in `OverdubTests`.

Why it is exactly this, so that nobody "fixes" it:

1. **The IO buffer size is not added.** The input stamp is the host time at which the buffer's first frame was at the device's IO cycle. Waiting for the buffer to fill is already behind that stamp. Adding the buffer (10.7 ms at 512 frames) puts every take one buffer early. The device's own latency, safety offset and stream latency are not in the stamp, so they are subtracted.
2. **The output latency is subtracted.** The render anchor is the frame handed to the output unit, not the frame coming out of the speaker. The player hears it one output latency later. While singing at host time t, the player hears the frame rendered at t - outputLatency. Leaving it out places every take late by the output latency.
3. **Playback's ring buffer ahead of the output does not matter.** The anchor is taken at the output callback, not at the producer that renders ahead.
4. **Placement waits for a buffer at 1x.** Right after play starts, or after R snaps a shuttle back to 1x, there is no anchor yet; the placement is taken from the first buffer at 1x, a few ms later. Input frames from before that buffer land just before the point where 1x playback resumed.

The check is the loopback test (`scripts/selftest/m10b-loopback.txt`): output fed back into the input, a click recorded against a played click lands within 1 ms. If a change to this formula makes that test worse, the change is wrong.
