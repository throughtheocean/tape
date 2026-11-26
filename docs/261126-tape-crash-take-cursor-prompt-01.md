# Tape: a take must survive a crash

The recording question is accepted and committed (`520a4e9`). This is the last gap in the same area. It comes after my test with the real album, not before.

Do not stage or commit anything. I commit myself.

## What we know

You killed a Tape with `kill -9` while it recorded. At the next start the project opened from the folder. The take file was in the package, but not on the timeline and without an origin. Tape counted it as "1 audio file, no longer on the timeline". Nobody checked whether the file opens and plays.

So today a crash turns a take into a loose file that I would have to find by hand. For a recorder that is not enough.

## 1. Measure first

Kill Tape with `kill -9` during a take, after 10 s and after 60 s, once for every format the record strip can write. For each case tell me:

- Does the file open and play?
- How much of the end is missing, in milliseconds?
- How often does the writer put data on disk today, and what would a power cut cost at worst?

My limit: a crash or a power cut costs at most 2 seconds of a take.

If a format does not survive because its header is written at the end, tell me what you would change before you change it. The recording path must not get slower or less safe against dropouts.

## 2. Recover the take at launch

- When a recording starts, the project notes it: the file, the track, the position, the start time. When the take is finished properly, the note goes.
- At launch, a project with such a note had a take running when Tape died. Tape repairs the file if needed, puts the take on the timeline where it was recorded, and gives it the origin `recorded`.
- Tape says so once, on that window: "Tape was closed unexpectedly during a recording. The take was recovered up to 0:42." With the real length.
- If the file cannot be repaired, it stays in the package, and the message says so and names the file.
- A note without a file is removed without a message.
- Loose files that are not such a take stay as they are today.

The note is an optional field, no new format number.

## Tests

- `kill -9` after 10 s, for every record format: at the next start the take is on the timeline, its length is within 2 s of the time recorded, it plays, and the close question says "1 recording".
- The same during an overdub: the take lands at its position, the other tracks are unchanged.
- A note without a file: removed, no message.
- A normal stop leaves no note.
- The dropout counter stays at 0 in a 5 minute take with the new code.

Stop after this and tell me what works and how I check it.
