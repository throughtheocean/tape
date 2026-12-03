# Tape Sequence: clean version, reference masters, the complete handover folder

Replaces `261125-tape-sequence-clean-cursor-prompt-01.md`, which was never built. It is the same clean version, brought up to date with everything built since, plus one new part: my own masters go into the export as a reference.

## What I want at the end

One export writes the complete folder for the mastering engineer:

```
artist-album-premaster/
    tracklist.txt
    tracks/
        A1-artist-title-premaster.wav
        A1-artist-title-clean.wav
    sides/
        artist-album-side-A-premaster.wav
        artist-album-side-A-clean.wav
    reference-masters/
        A1-artist-title-reference-master.wav
```

- **Pre-master:** the mix through my master bus chain, outboard compressor and EQ, without the limiter.
- **Clean:** the same take without the master bus chain. I do not have one for every track, so it is optional.
- **Reference master:** my own master of the track. The engineer does not master from it. He hears in it where I took the record and can compare.

All files of one track start at the same moment and have the same length, so he can put them on three tracks at zero and switch.

Three steps. Stop after each and tell me what works and how I check it. Do not stage or commit anything. I commit myself.

## Step 1: the clean version (model, alignment, switch, adding)

**The model.** A row gets a third source: **Clean**. Optional, like the pre-master.

Everything the pre-master has, the clean has too:

- an offset against the master, found automatically, with score, hand setting, "File changed, check alignment" and the close call ("two positions fit almost equally"),
- the differs check with Go To and Confirm,
- the coverage warnings,
- its own measurements.

The range still comes from the master. Title, trims, fades, gap and note belong to the row and apply to all three.

**Aligning the clean.** It is one step further from the master than the pre-master is. Match it against whichever of the row's other files gives the stronger match, and store the offset relative to the master. Do not assume it has the same length or start as the pre-master. Tell me in the report how clean against master scores compared with clean against pre-master.

**Everything built since applies to the clean as to the pre-master:**

- It is an optional field. No new format number.
- Locate, the question at open and its count, the date rule, the relative path, and Save Self-contained Copy all cover it.
- The words are "project" and "…".

**The switch.** Three positions: **Master | Pre-master | Clean**. Fit the keys to what is free and tell me. I want to jump between any two of them while playing.

- A row without a clean plays its pre-master in the Clean position, and its master if it has neither. It says which in orange.
- The row badge shows what exists: `M P C`, `M P`, `M`.
- Match Loudness uses the quietest of all versions, as now, so all three positions play at the same level.

**Adding files.**

- "Add Pre-masters…" becomes **"Add Versions…"**. A file with "clean" in its name is offered for the clean slot, everything else for the pre-master slot. The revision number has to match, as for pre-masters. The sheet has one column per slot.
- Dropping a file onto a row asks: Set as Pre-master, Set as Clean, or Replace Master. Preselect by the file name.
- Add "Remove Clean".

**Fades.** Trims and fades belong to the row, so pre-master and clean get exactly the same ones. The matched-fades add-on is not built. Nothing of it is part of this prompt.

Done when twelve tracks, eight of them with a clean, pair themselves from one folder in Add Versions…, all offsets land within 1 ms, and I can jump between the three positions while playing without a stop.

## Step 2: export with clean versions

A checkbox in the sheet: **Include clean versions**, on by default when any row has one.

- The pre-master rules stay as they are: every track needs one, problems block.
- A missing clean never blocks. The sheet lists the tracks without one.
- A clean that exists but has a problem (not aligned, close call not confirmed, unconfirmed difference, changed, still aligning) blocks, with the row named, as long as the checkbox is on.
- Pre-master and clean of a track are written with the same range, trims and fades. They come out the same length. If they cannot, because one file does not cover the range, the sheet says so with the amount.
- Checks run on the clean files too.
- A clean side file is written only when every track of that side has a clean. Otherwise it is skipped and the sheet says which sides.

**Names.** Add a token `{version}`, which is `premaster` or `clean`. The default patterns become `{nr}-{artist}-{title}-{version}` and `{artist}-{album}-side-{side}-{version}`. If a pattern of mine has no `{version}`, clean files get `-clean` at the end so two files never share a name.

**tracklist.txt**

- A new field on the sequence, "Note to the engineer", several lines, printed at the top. When the export includes clean files and the field is empty, offer this text for me to edit: "Two versions per track where available. Pre-master: with my master bus chain (compressor and EQ), no limiter. Clean: the same take without the master bus chain. Same start, length and fades. Please use whichever you prefer per track."
- Per track, both files with their own peak, true peak and LUFS. A track without a clean says "no clean version".

**reference.txt** lists the clean path, its offset with score or "set by hand", and any confirmed difference, next to the pre-master's.

Done when the eight clean files come out with the same length as their pre-masters to the millisecond, the four tracks without one are listed and do not block, a clean with an unconfirmed difference blocks, a side with one clean missing gets no clean side file, and tracklist and reference name both files.

## Step 3: my masters as reference

A second checkbox in the sheet: **Include my masters as reference**. Off until I turn it on, and the sheet remembers it.

**What is written.**

- One file per track into `reference-masters/`, and nowhere else. Never into `tracks/` or `sides/`.
- The master as the row plays it in the Master position: the row's trims and fades. So it has the same start and the same length in time as the pre-master and the clean of that track.
- In the master file's own format, with no conversion, normalising, dither or gain. Samples that no trim or fade touches are copied exactly, as for pre-masters.
- No side files for reference masters.

**Names.** `{version}` is `reference-master` for these. A pattern of mine without `{version}` gets `-reference-master` at the end.

**The rule that stays.** A master never stands in for a pre-master. A track without a pre-master still blocks the export, whether this checkbox is on or not.

**What blocks.** With the checkbox on, a master that is missing or changed and not yet checked blocks, with the row named.

**Checks.** The warnings meant for pre-masters (looks limited, true peak over 0, clipping) do not run on reference masters. They are limited on purpose. Their values are only listed.

**tracklist.txt**

- When reference masters are included, the note to the engineer gets this sentence offered at its end, for me to edit: "The folder reference-masters holds my own masters. They are for reference only: this is where I took the record. Please master from the pre-master or clean files."
- Per track, the reference file is listed after the others, with peak, true peak and LUFS, and marked "reference only".
- One line near the top: "All files of a track start at the same moment and have the same length."

Done when:

- With all three checked, twelve tracks give twelve pre-masters, eight cleans and twelve reference masters, in the folders above.
- For every track, the three files have the same length in time to the millisecond, also when the master has another sample rate than the pre-master.
- Reference master files: every sample outside a trim or fade equals the source file.
- With the checkbox off there is no `reference-masters/` folder and no line about it in the tracklist.
- A track without a pre-master blocks with the checkbox on.
- A cancelled export leaves no folder.

## Not now

More than these versions, side files for reference masters, a difference signal between pre-master and clean, matched fades.

## Tests

Add a self-test per step. The media script builds the chain the way I do: the clean is the music, the pre-master is the clean through a tilt EQ and a slow compressor, the master is the pre-master through soft clipping and a hard ceiling, cut tighter. Clean and pre-master get different amounts of extra head and tail.

If something here contradicts what the code needs, say so before building around it.
