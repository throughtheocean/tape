# Tape Sequence: Replace File takes the new file's title

When I replace a file in a sequence, the row keeps the title of the old file. So the row says "Halo 07 Master" while it plays a different track. That is confusing, and the export name under the title is wrong too.

The first brief asked for this ("Replace file… keeps title, trims, fades, gap and note"). That was wrong for the title. This prompt corrects it.

There may be uncommitted work in the tree. Do not revert, stage or commit anything. I commit myself.

## The rule

A title is one of two kinds:

- **From the file.** It is what Tape made from the file name when the row was created. It follows the master file.
- **Entered by me.** I typed it, or pasted it with Paste Titles. It never changes unless I change it.

On Replace File, a title from the file becomes the title of the new file. A title entered by me stays.

Trims, fades, gap and note stay in both cases, as now.

## How to tell the two apart

No new stored field, if you can avoid it. Compare at the moment of the replace:

- Build the title the old master file would give, with the same code that titles a new row today.
- If the row's title equals it, the title is from the file: set it to what the new file gives.
- If it differs, it is mine: leave it.

This needs no format change and works for every existing project. If you see a case where it fails and a stored flag is needed, tell me before you build it.

## Where it applies

- Replace File… on the master, from the menu and the context menu.
- Dropping a file onto a row and choosing Replace Master.
- Locate, when the file I pick has a different name than the missing one.
- With "All Sequences": every row that uses the track is checked on its own. A row with a title from the file follows, a row with a title I entered stays. Same for the same track twice in one sequence.

Where it does not apply:

- Replacing, setting or removing the pre-master or the clean version. The title follows the master only.
- "File changed" on the same path. The name did not change, so nothing happens to the title.

## Details

- The export name under the title updates at once.
- Undo of the replace brings back the old file and the old title in one step.
- Clearing a title and pressing Return sets it back to the title from the file. That is the way back from "mine" to "from the file".
- If the replace changes a title, and another row now has the same title, the existing duplicate name check in the export sheet covers it. No new warning.

## Tests to add

- Replace on a row with an untouched title: the title is the new file's, the export name follows, trims, fades, gap and note are unchanged.
- Replace on a row with an edited title: the title stays.
- Replace with "All Sequences" where one sequence has the untouched title and the other an edited one: the first follows, the second stays.
- Replace the pre-master: no title changes.
- Undo after a replace restores file and title together.
- Clear a title: it becomes the file's title, and the next replace follows again.
- An existing project from before this change opens and writes back byte for byte.

Update the Replace File line in `docs/datenmodell.md` or wherever the rule is written down.

Then stop and report: what you changed, and whether any place sets a row's file without going through this rule.
