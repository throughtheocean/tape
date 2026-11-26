#!/usr/bin/env python3
"""Watches one WAV file for a few seconds and records every state it is seen in: which file (inode), its size, and
whether its header matches its size (RIFF size + 8 == file size, data chunk inside the file). A file being written
in place would show sizes in between or a header that does not match. Writes a summary to <out>.

usage: watch-file.py <path> <out> <seconds>
"""
import os
import struct
import sys
import time

path, out, seconds = sys.argv[1], sys.argv[2], float(sys.argv[3])


def header_ok(p, size):
    try:
        with open(p, "rb") as f:
            head = f.read(12)
            if len(head) < 12 or head[:4] != b"RIFF" or head[8:12] != b"WAVE":
                return False
            if struct.unpack("<I", head[4:8])[0] + 8 != size:
                return False
            pos = 12
            while pos + 8 <= size:
                f.seek(pos)
                cid, csize = struct.unpack("<4sI", f.read(8))
                if cid == b"data":
                    return pos + 8 + csize <= size
                pos += 8 + csize + (csize & 1)
            return False
    except OSError:
        return False


states = []
missing = 0
samples = 0
end = time.time() + seconds
while time.time() < end:
    samples += 1
    try:
        st = os.stat(path)
    except FileNotFoundError:
        missing += 1
        time.sleep(0.0005)
        continue
    key = (st.st_ino, st.st_size)
    if not states or states[-1][:2] != key:
        states.append((st.st_ino, st.st_size, header_ok(path, st.st_size)))
    time.sleep(0.0005)

with open(out, "w") as f:
    f.write(f"samples {samples}, missing {missing}, states {len(states)}\n")
    for ino, size, ok in states:
        f.write(f"inode {ino} size {size} header {'ok' if ok else 'BAD'}\n")
