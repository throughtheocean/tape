# Sequence sets: alternative running orders in one project (plan, revision 2, no code yet)

## What it is for

One project, several sequences of the same material: a vinyl order with sides and a digital order without, a long and a
short version, "with bonus track" and without, or a try-out of another order without losing the one that works.

## The rule

A sequence holds two kinds of things:

- **Decisions about a running order**, owned by each sequence: which tracks, their order, sides, gaps, trims, fades,
  titles, notes, artist, album, side target, default gap.
- **Facts about files**, stored once per project: where a file is, which stamp of it was accepted, which pre-master
  belongs to a master, the offset between them, the difference check, the close call, and every confirmation.

Facts are never copied into sequences and kept in step. Rows point at them.

## Model

Three stores of facts in `Project`, beside the sequences:

- **Files** (`SequenceFileRecord`, by a file id): everything `SequenceFile` holds today. That is path, bookmark,
  `relativePath`, `inPackage`, `origin`, the accepted stamp (size, date) and the format. Changed, missing and moved are
  worked out per file at run time, as today, and kept per file id instead of per row. Two tracks that use the same
  file use the same record. Adding a file the project already has (same path, or same bookmark target) reuses its
  record.
- **Tracks** (`SequenceTrack`, by a track id): the file id of the master, the file id of the pre-master (optional), and
  `lastPair`, the pair of content ids the track was last aligned for. The clean version will be one more optional file
  id here (see "Clean version and reference masters").
- **Alignments** (`PairAlignment`, by the pair of content ids, master first): offset, confidence, set by hand, the
  close call with its confirmation, and the difference check with its confirmation. The same pair used twice, in one
  sequence or in several, has one record: one confirmation serves every row.

A sequence row (`SequenceEntry` on disk, see below) keeps its id, its decisions and a track id. Rows of different
sequences, and two rows of one sequence, may share a track.

How today's behaviour maps onto this:

- The pair a row needs is (master content id, pre-master content id) of its track's files, from their accepted
  stamps.
- The pair's record gives offset, confirmations and the difference.
- When there is no record yet because a file was bounced again, the record of `lastPair` is what `alignedVersions`
  points at today. An automatic offset is then matched again. An offset set by hand is kept and marked for checking,
  exactly as now.
- Accepting a changed file, a file played to its end, Locate, a moved file, and following a relative path or an
  in-package place all change the file record once. Every sequence follows.

## Project.sequence stays, as a joined view

`Project.sequence` keeps its type (`TapeSequence` with entries that carry `file` and `premaster: PremasterSource`).

- **Reading** joins the active sequence's rows with the three stores. The about 110 readers, and the 158 places that
  read `.file` or `.premaster` of a row, see exactly what they see today.
- **Writing** (every `editSequence` and `apply` goes through it) splits the joined sequence back:
  - Row decisions go to the active sequence.
  - A row's `file` goes to its master file record, its `premaster.file` to the pre-master record.
  - The track's pre-master assignment goes to the track.
  - Offset, confidence, by hand, close call and difference go to the pair record that `alignedVersions` names.
  - Only what changed since the last read is written, by comparing with the joined view before the edit. When two rows
    share a track and one of them changed a fact, that change wins and the other row shows it too.

So nothing that edits the sequence today needs to know about the stores. What has to change is listed in "Cost".

**This Sequence Only** is not a write through the view. It is an explicit operation, done before the edit: the row
gets a new track with the same file ids (and so the same alignments, since the pairs are the same). The edit then only
reaches that track. From then on it is a different track. Undo puts the old track back.

## When an operation reaches other sequences

Add Pre-masters…, Set as Pre-master, Remove Pre-master and Replace File… change a track. When that track is also used
in a sequence that is not shown, Tape says so before it happens:

- "“Halo” is also used in Vinyl." (with several: "… in Vinyl and Short.")
- *All Sequences* (Return, the default) or *This Sequence Only*, which forks the track first, then *Cancel* (Escape).
- Add Pre-masters… asks once for all its rows: "4 of these tracks are also used in Vinyl."

Locate, accepting a changed file (also by playing it to its end), aligning, Confirm, Align Pre-master… and setting an
offset by hand change facts that belong to the files, not to a track. They apply everywhere without asking.

## Undo

- A sequence edit (it changed rows of a sequence) remembers which sequence. Undoing or redoing it switches to that
  sequence first.
- A change to facts only (Locate, accept, align, Confirm, an offset by hand, or the four operations above with All
  Sequences) does not switch.
- Undo stores the whole project per step, so rows and facts always come back together.
- Switching sequences is not an undo step. New, Duplicate, Rename and Delete are.

## What the user sees

- **Sequence menu**, a new group at its top:
  - *New Sequence*, *Duplicate Sequence*, *Rename Sequence…*, *Delete Sequence…*.
  - Below them, one item per sequence, with a check mark at the current one.
- **Sequence view header**: a pop-up with the sequence names and the same commands.
- **Duplicate** goes right after the current sequence and is named after it: "Vinyl copy", "Vinyl copy 2". Its rows
  get new row ids and keep their track ids, so they share every fact.
- **Delete** asks "Delete the sequence “Vinyl”? Its files stay in the project." with Delete and Cancel. It is off when
  only one sequence is left. Undo brings the sequence back.
- **Switching** shows the other sequence at once. Each sequence keeps its own playhead, selection and scroll. Playback
  stops.
- **Per project, not per sequence:** the Master | Pre-master switch and Match Loudness.
- **Window title:** "Album.tape — Vinyl" in the Sequence view when there is more than one sequence.

### The name of the first sequence

A project with one sequence shows no name anywhere and stores none. When it gets its second (New or Duplicate), a sheet
names both in the same step:

- "This project now has two sequences. Name them."
- The existing one: its album name, or "Sequence 1" when the album is empty. Example: "Halo".
- The new one: "Halo copy" for Duplicate, "Sequence 2" for New.
- Both fields are editable. Return creates the sequence and sets both names as one undo step. Cancel creates nothing.

## Export

- Export Pre-master exports the shown sequence, as today.
- With more than one sequence in the project, the sequence's name is in:
  - the folder name ("2026-12-03-Halo-Vinyl-premaster-01");
  - the first line of `tracklist.txt` ("Sequence: Vinyl");
  - `reference.txt`.

  The engineer may get two folders. With one sequence, nothing changes.
- **A hint, not a block:** when another sequence has a row with the same title that plays other files, the sheet says
  so, for example "“Halo” plays another master in Short (Halo master v4.wav)." This only happens after This Sequence
  Only, since rows that share a track always play the same files.

## On disk

- **One sequence:** written exactly as today. The joined view is today's `TapeSequence` and is encoded under `sequence`
  as now. Same keys, same format number (2, 3 or 4). Older builds read and save it as before.
- **Two or more: format 5.** `sequence` and the rows stay as they are, so an older build can still show the active
  sequence read-only. New keys:
  - `sequenceFiles` (records by file id), `sequenceTracks`, `pairAlignments`.
  - `sequences`: per sequence its id, name and rows. A row has its decisions plus `track`; it has no `file` and no
    `premaster`.
  - `activeSequence`.
  - The active sequence is also written joined under `sequence`, which is what an older build shows. Format 5 reads
    only the new keys.
  - Older builds refuse to save format 5 (version above what they know), so they cannot drop anything.
- **Reading formats 2 to 4** builds the stores from the one sequence:
  - one file record per distinct file;
  - one track per row (rows with the same master and pre-master files share one);
  - one pair record per row that has `alignedVersions`, from its `PremasterSource`.

  Two rows with the same pair but different records (possible today, for example one confirmed and one not): the
  confirmed one wins, then the one set by hand, then the clearer match.
- Records no row uses (left after Delete or This Sequence Only) are not written. Undo still has them in memory.

## Everything that looks at "the sequence" now looks at the stores

These read the file records, so they cover every sequence by themselves, each file once:

- the open question's count, Locate Missing Files…, Locate by hand (`TapeDocument+Locate`, `FileLocator`);
- relative paths and in-package places (`withRelativePaths`, `followingRelativePaths`, including the exFAT date rule);
- Save Self-contained Copy… (`SelfContainedCopy`; the copy keeps all sequences and the stores);
- own audio for the close question;
- the file check on open and on activation (per file now, not per row);
- the background alignment and difference runs: per pair, for the pairs of the shown sequence first, then the others.
  A pair with a record is not run again. A confirmation made in one sequence is there in the other, and nothing starts
  it again.

## Clean version and reference masters (the handover prompt)

`docs/261127-tape-sequence-handover-cursor-prompt-01.md` is not built: no clean slot, no reference masters, no
`{version}` token. Under this rule, they are more files of the same track:

- **Clean:** one more optional file id on the track. Its alignment is a pair record keyed (master, clean), with the
  same offset, close call, difference and confirmations. A clean confirmed in one sequence is confirmed in every
  sequence that uses the track. "Set as Clean" and "Remove Clean" join the four operations that ask "Also used in …".
- **Reference master:** the track's master file, already a fact. It needs no new store, only the export step.
- **Order:** build sequence sets first. The handover's step 1 then adds a third file id to a track and a second kind
  of pair, instead of a third embedded source per row that would have to be migrated again. The handover prompt's
  wording "a row gets a third source" becomes "a track gets a third file"; the rest stands.
- Its rule that a new optional field needs no new format number still holds for one-sequence projects. In format 5 the
  clean file id is an optional key of a track.

## Not in this step

- Comparing two sequences side by side, or A/B playback between them.
- Moving rows between sequences by drag (Duplicate, then edit, covers it).
- "Replace in all tracks that use this file" across different tracks. A file shared by two tracks after This Sequence
  Only is replaced only in the track that was asked about.
- Per-sequence timeline mixes. The timeline stays one per project.

## Tests

Unit (TapeCore):

- One sequence encodes byte for byte as today: format 4 or lower, no new keys.
  - A format-4 file read and written again is unchanged.
- Formats 2 to 4 read into stores: one record per file and per pair.
  - Two rows with one pair keep the confirmed record.
- Two sequences: format 5, round trip.
  - The joined `sequence` equals the active sequence.
  - An older reader's `unknownFields` flags the file.
- The joined view: reading equals today's `TapeSequence`. Writing a decision changes only the active sequence.
  Writing a file or an alignment changes the store, and the other sequence reads it.
- Two rows sharing a track, one edited: the edit wins, and both rows show it.
- Duplicate gives new row ids, the same track ids, and no copied facts.
- This Sequence Only: a new track. A later Replace reaches only it. Undo puts the old track back.
- Missing files, relative paths, the self-contained plan and own audio see files used only by an inactive sequence,
  each file once.

Self-test, the 12-track album:

- Duplicate, then name both in the sheet ("Digital", "Vinyl"). Reorder Vinyl and add side breaks.
- Switch back and forth: both orders and playheads are kept.
- **Bounce one master again:** one "File changed". Accept it once; both sequences follow, and neither says File changed.
- **Confirm a difference in Digital, then show Vinyl:** confirmed there, and no background run starts it again (the
  run log shows no new run for that pair).
- **Replace File… with All Sequences:** both sequences play the new file. **With This Sequence Only:** only the shown
  one does. The other keeps the old file and its confirmation, and the export sheet of either shows the hint.
- **The same pair twice in one sequence** (the track added again as row 13): one confirmation serves both rows, and
  one alignment run.
- Undo an edit made in Vinyl while Digital is shown: Tape switches to Vinyl and undoes it. Undo a Confirm made in
  Vinyl while Digital is shown: no switch.
- Export both:
  - the pre-master files are identical per track;
  - the folder names and the first line of `tracklist.txt` differ by sequence name.
- Reopen: both sequences, the active one as left.
- Move the album folder away: the question counts each file once, and one Locate finds them for both sequences.
- Save Self-contained Copy…, moved to another volume: both sequences, 0 differ against the original for each.
- Delete Vinyl, then Undo: it is back as it was.

## Cost compared with revision 1

Revision 1 copied facts into each sequence: about the size of the locate step. This revision is about one and a half
times that. `Project.sequence` can stay as a joined view, so the readers keep working unchanged. The extra work is in
five places:

1. **The model and the join and split** (new): the three stores, joining the active sequence, splitting a write by
   comparing with the view before it, and the conflict rule for two rows on one track. This is the part with the most
   risk. It gets the most unit tests.
2. **Reading formats 2 to 4 into stores, and format 5** (new, moderate). Writing one sequence stays the old encoder of
   the joined view.
3. **Row states move to file states** (`sequenceFileStates` and `premasterFileStates`, 21 places). They stay
   available per row as a derived dictionary for the shown sequence, so the views keep reading them by row id.
4. **The alignment runner keys by pair** instead of by row (`needsAlignment`, `alignmentVersions`, `alignPremasters`,
   the difference run). The logic stays; the lookups change.
5. **The question "Also used in …"** for four commands, and This Sequence Only as a fork. Small.

Several of the places revision 1 had to widen to every sequence (Locate, relative paths, the copy, own audio) get
simpler, because they read the file store once instead of walking sequences.

**Fallback if the split-on-write gets messy:** fact changes go through explicit document calls (relocate, accept,
set alignment, set pre-master, replace) that write the stores directly, and the view's setter refuses fact changes
(asserted in Debug). There are about 60 writing lines in about 25 functions today, most in `TapeDocument` and `FileLocator`, so it is
bounded. It is the same storage, only less
automatic, and every fact is still stored once.
