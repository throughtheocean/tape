# Tape: find missing files, and save a project with its files inside

I work on two Macs. A saved project only remembers where its files were. On the other Mac a sequence of 12 tracks shows "Locate…" on every row, master and pre-master separately, and a region on the timeline just says "Offline" with no way to fix it.

Two steps. Stop and report after each. Do not stage or commit anything. I commit myself.

## Rule for both steps

The same file at another place is not a change. Locating or copying a file never loses an offset, a confirmation, a trim, a fade, a gap or a title, and never makes a row say "File changed" or ask for Confirm again. Nothing is ever written to my audio files.

## Step 1: missing files

**1. Ask once when a project opens with missing files.**

- Sheet on the window: "12 files of this project are not where they were." With the real number, counting timeline sources, masters and pre-masters.
- Text: "Choose the folder they are in now. Tape looks in it and in its subfolders."
- Buttons: Choose Folder… (Return), Later (Escape).
- The same is in the menu at any time: File › Locate Missing Files…. It is disabled when nothing is missing.

**2. How Tape decides that a file is the one.**

- Same name and same size: it is the file. Link it.
- Same name, other size: leave it alone and list it. I can still take it by hand with Locate… on the row, and then the rules for a changed file apply as today.
- More than one file fits: prefer the one in a folder with the same name as before. If that does not settle it, leave it alone and list it.

**3. One Locate… finds the rest.** When I locate a single file by hand, Tape tries the other missing files with the same move: first the same folder, then the old folder structure under the new place (my masters and pre-masters are often in sibling folders).

**4. Say what happened.** "Found 23 of 24." Then the names that were not found, and separately the ones left alone because of another size or more than one fit. All of it is one undo step.

**5. Locate on the timeline.** An offline region gets Locate… in the inspector and in its context menu. Rules 2 to 4 apply, and the folder search covers timeline sources and sequence files alike.

**6. A project next to its files travels with them.** When a file lies in the folder of the `.tape` package or below it, Tape also remembers its place relative to the package and tries that first. If I move or copy the whole album folder, project included, to another disk or another Mac, nothing is missing and nothing is asked. Optional field, no new format number.

## Step 2: Save Self-contained Copy…

File › Save Self-contained Copy… writes a new `.tape` project that holds every file it uses. The project I have open stays exactly as it is and keeps pointing at my files.

- **What goes in:** every file the timeline uses and every master and pre-master of the sequence. Later the clean versions too.
- **Exact copies.** Each file is copied byte for byte, with its name and its dates. No conversion to CAF, no resampling. The pre-master export promises untouched samples, and that must hold from the copy as well. Verify each copy with a checksum.
- **Where inside the package:** your choice, but not mixed into `sources/`, and tell me the layout. Two files with the same name from different folders must both fit.
- **Origin:** a copied file gets the `consolidated` origin with the original's path, size and date, so the counting rules of the close question apply as built.
- **Before it starts,** the sheet says what it will do: "24 files, 3.1 GB". If the disk has not enough room, it says so and does not start.
- **While it runs:** progress and Cancel. A cancelled or failed copy leaves no package behind.
- **Afterwards:** Show in Finder and Open Copy.
- **The export from the copy** writes the same files as the export from the original project. `reference.txt` names the place inside the project and the original path.

Not now: updating a self-contained project when I bounce a master again. Replace File… works there as everywhere.

## Tests

Step 1:

- A sequence with 12 masters and 12 pre-masters in two sibling folders. Move both folders, open the project: the sheet says 24. Choose the new parent folder: "Found 24 of 24". Every offset and confirmation is as before, no row says "File changed", and Export Pre-master writes files identical to the export before the move (compare with `cmp`).
- The same, but one file replaced by another of the same name and another size: 23 found, that one listed and left alone.
- One Locate… by hand on a row finds the other 23.
- A timeline project with two offline regions: Locate… on one finds both.
- Undo after a search puts all files back to missing in one step.
- Project and audio in one folder, the folder moved to another path: opens with nothing missing and no sheet.
- Later (Escape) leaves everything as it is, and the menu item still works.

Step 2:

- The copy of the 12 track album: every file inside has the same checksum, size and dates as its original.
- Rename the original folders away and open the copy: it plays, nothing is missing, offsets and confirmations are as in the original project.
- Export Pre-master from the copy and from the original project: the audio files are identical.
- Two files with the same name from different folders both arrive.
- Cancel in the middle: no package at the destination.
- A destination with too little room: said before the start.
- The open project has the same `project.json` checksum before and after.

Stop after each step and tell me what works and how I check it.
