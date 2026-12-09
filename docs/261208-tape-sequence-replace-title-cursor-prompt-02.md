# Tape Sequence: titles follow a Finder rename, and a command to reset titles

Follow-up to `docs/261208-tape-sequence-replace-title-cursor-prompt-01.md`. Your report left one decision to me and named one weak spot. Both are answered here.

The tree may hold uncommitted work. Do not revert, stage or commit anything. I commit myself.

## 1. A master renamed in Finder follows the rule

Decision: yes. When a master is found by its bookmark under another name, its rows go through the same check as Replace File and Locate.

- Use `followMaster`. No second copy of the comparison.
- A title from the file takes the new name. A title I entered stays.
- Trims, fades, gap and note stay.
- A renamed pre-master changes no title.
- It works when I rename while the project is open, and when I rename while it is closed.
- This is not an edit of mine. Treat the title exactly as you treat the new path today, and keep the two together: if the path change marks the document as changed, so does the title, and if it makes no undo step, neither does the title. Tell me in the report which it is.

Without this, a renamed file leaves its old title behind, and that title counts as typed from then on. That is the confusion prompt 01 removed.

## 2. Use File Name as Title

Existing projects have titles left over from an earlier Replace or Locate. They count as typed and never follow. Clearing each one by hand works, but it is slow on an album.

A command in the Sequence menu and in the context menu of a row: **Use File Name as Title**.

- It works on the selected rows, any number.
- Each row gets `SequenceEntry.title(for:)` of its master.
- A row that already has that title does not change. When no selected row would change, the command is disabled.
- One undo step for all rows.
- The export names update at once.
- Give it a key only if one is free and fits. Tell me which, or that it has none.
- Add one sentence to the Help, next to Replace File.

## Tests to add

- Rename a master in Finder with the project closed, then open it: the untouched title is the new name, an edited title on a second row of the same track is unchanged, and trims, fades, gap and note are unchanged.
- The same with the project open.
- Rename a pre-master: no title changes.
- Use File Name as Title on three rows, one of which already matches: two change, and one undo restores both.
- The command is disabled when nothing would change.
- Copies of my real projects still read and write back byte for byte.

Extend `scripts/selftest/sequence-replace-title.txt` with the rename and the command, if the self-test can rename a file.

Update `docs/datenmodell.md` and add a section to `docs/report.md`.

Then stop and report: what you changed, and the answer from section 1 on changed state and undo.
