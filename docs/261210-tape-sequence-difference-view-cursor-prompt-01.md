# Tape Sequence: show me the difference

The check "differs from the master" tells me that something differs and where. It does not show me what. I press Go To, I listen, and it sounds exactly the same. Then the warning is meaningless to me, and I confirm it blind.

I want to see the difference, and I want Tape's best guess at what it is.

The tree may hold uncommitted work. Do not revert, stage or commit anything. I commit myself.

Read the code first. The check already has what this needs: per 10 ms the loudness and the levels of the octave bands of both files, and the offset between them. Use that. Do not build a second analysis.

## 1. The spans on the row

Draw each differing span on the row's waveform as a thin orange bar along the top edge. Grey once confirmed. The bar belongs to the version the finding is about, so it shows on Pre-master and Clean, and on Master it shows the spans of both.

A click on the bar opens the difference view, see 3.

## 2. One finding when both versions agree

When the pre-master and the clean differ from the master over the same span, within half a second at both ends, say it once:

"P and C both differ 2:05–2:40. The master may be the odd one."

One Go To, and one Confirm that confirms both.

## 3. The difference view

Go To, or a click on a bar, moves the playhead as today and opens a panel under the row. Escape or a second click closes it. One panel at a time.

**Two waveforms, one above the other.** The master on top, the version below. Three when the finding is about both versions.

- Aligned through the offset, so the same moment is at the same x.
- Zoomed to the span with 3 seconds before and after.
- Level-matched for the picture: scale the version so both have the same loudness over the whole track. Otherwise the limiter alone makes them look different.
- The differing stretch is shaded.
- The playhead runs through all of them. Space plays, 1, 2 and 3 switch, as everywhere in Sequence.

**What differs, as numbers.** Under the waveforms, one small bar per octave band: how far the version departs from the master inside the span, compared with how the two relate over the rest of the track. In dB, with the sign. Plus the same for loudness.

So I read at a glance: "lows 6 dB down in the master here, everything else the same".

**Tape's guess, one sentence.** In plain words, always starting with "Looks like". Rules, in this order:

- One file is silent or nearly silent in the span: "Looks like one file has nothing here: the master is silent from 3:40."
- The span runs to the end of one file: "Looks like a different length: probably another edit."
- The events do not line up in time (the loudness curves disagree in shape, not only in level): "Looks like different music: another revision or another edit."
- The events line up, and only some bands differ: "Looks like processing: the master has less low end here than in the rest of the track. Same take."
- The events line up, and only the level differs: "Looks like a level move: the master is 4 dB quieter here. Same take."
- None of these fits: "Cannot tell. Listen."

It is a guess and must read as one. Never "is", always "looks like". Tell me in the report where the thresholds are and how you chose them.

**Buttons in the panel:** Confirm, Replace File… for the version, and Close.

## 4. The sentence about what was compared

The tooltip of every finding says once what the check does: "Compared with the master every 10 ms: loudness and the balance of the octave bands. Limiting, fades and a fixed EQ are ignored."

## 5. My real case

Copies only, never the originals. Open a copy of `MaikBluhm-GateOfYear-03` and tell me in the report what the view says for:

- A3, Spectral Pulses: master is revision 32, with a pre-master and a clean. A difference at about 2:05.
- B3, Sine Excavation: pre-master and clean both differ at the same place.

For both: the numbers per band, the guess, and whether you think the check is right or too sensitive here. To my ears they sound the same. If the check fires on processing alone, say what you would change, but change nothing in the check itself in this prompt.

## Not now

Changing the thresholds of the check, a difference signal to listen to, comparing pre-master against clean.

## Tests

- Generated media for each guess: a silent stretch, a longer edit, a moved section, a low shelf inside a span, a level dip inside a span. Each gives its sentence.
- Two versions with the same span give one finding and one Confirm.
- A confirmed span is grey and stays confirmed after reopening.
- The panel shows the same moment at the same x for two files with different sample rates.

Add a self-test with a screenshot of the panel.

Version per AGENTS.md. Then stop and report.
