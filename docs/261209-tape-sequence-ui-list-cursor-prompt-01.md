# Tape Sequence: the UI list from my first real album

Eight small things in Sequence. Seven of them are from 26 November and never reached you. The eighth corrects one decision from handover step 3.

The tree may hold uncommitted work. Do not revert, stage or commit anything. I commit myself.

Read the code first. Some of this may touch what the handover steps changed in the toolbar and the export sheet. Fit it to what is there now.

## 1. No record strip in Sequence

In Sequence, hide the record strip: input, channels, bit depth, file format, pre-roll, monitor, record. None of it applies here, and the format buttons look as if they set the export. They do not.

It comes back when I switch to Single, Multi or Compare.

## 2. The toolbar says what Sequence does

In Sequence, hide Split, Cut Out, the track popup and Only.

In their place: **Match Loudness**, with a visible on state, and **Export Pre-master…**. The Master | Pre-master | Clean switch stays where it is.

## 3. The export name is cut in the middle

The export name under the title is cut at the end today, so the version and the suffix are lost. Truncate in the middle, so the number at the start and the end of the name stay visible.

## 4. The plus sign on true peak

Values above 0 show a plus sign in the True Peak column too, as the warning line under the title already does: `+0.4 dBTP`.

## 5. Paste Titles

With rows selected, pasting text with several lines sets one title per row, in order.

- Before it applies, say how many rows will change: "Set 12 titles?"
- More lines than rows: the extra lines are dropped, and the question says so. Fewer lines than rows: the remaining rows keep their titles.
- Empty lines are skipped.
- One undo step restores all of them.
- A pasted title counts as entered by me. It does not follow the file on Replace File.

## 6. A check for limited files

A new check in the export sheet, warn only. When more than half of the tracks in a group have the same true peak within 0.1 dB, say:

"9 of 12 tracks peak at exactly -1.0 dBTP. They look limited. A pre-master is normally the version without the limiter."

- It runs on the files that will be written as pre-masters, and on the clean files as a group of their own.
- It never runs on reference masters. They are limited on purpose.
- Fewer than four tracks in a group: no check.

## 7. Artist and Album in the list header

Show Artist and Album at the top of the list, not only in the Inspector. A click edits them in place. Return confirms, Escape cancels, Tab moves from Artist to Album.

## 8. The sheet never changes a note I wrote

In step 3 the reference sentence is added to the end of any note that does not hold it, also one I wrote myself. So when I delete the sentence on purpose, it is back at the next export.

New rule, the same for the clean text and the reference sentence:

- The sheet offers text only into a note that is empty, or that is still exactly a text the sheet offered.
- A note I wrote or edited is never changed by the sheet.
- The stale-note warning stays as it is.

## Tests to add

- Switching to Sequence hides the record strip and the four controls, and switching back shows them.
- A long title: the export name shows its start and its end.
- A track at +0.4 dBTP shows the plus sign in the column.
- Paste twelve lines onto twelve rows, onto ten rows, and paste ten lines onto twelve rows. One undo each.
- A pasted title stays through Replace File.
- Nine of twelve pre-masters at -1.0 dBTP give the warning. Six of twelve do not. Reference masters never do.
- A note of mine with the reference box turned on: the note is unchanged. An empty note gets the offer.

Add a self-test for 1, 2, 5 and 8.

Then stop and report, with a screenshot of Sequence at the default window size.
