#!/usr/bin/env python3
"""Helpers for the Locate Missing Files self-tests, run through the self-test's `shell` command.

  move <from> <to>       copies the folder with its dates (ditto), then removes the original: as on another Mac,
                         where no bookmark finds the files.
  touch <file>           a new modification date, the same bytes: a copy that did not keep its date.
  resize <file>          the same name, another size: one sample frame more of silence (a file that is not the one).
  rebounce <file>        another bounce of the same length: the same size, other samples in the middle, a new date.
  filler <dir> <n>       n small files in dir, so a search has something to walk through.
  cmpwav <dirA> <dirB>   every .wav under A against the one of the same name under B, byte for byte.
  diff <a> <b>           two text files line by line.
  grep <text> <file>     how often the text is in the file.
  bigwav <file> <MB>     a WAV (48 kHz, 24-bit, stereo) of silence that size, so a copy takes long enough to cancel.
  collectcheck <copy.tape> <original.tape>
                         every file in a self-contained copy against its original: checksum, size, modified and
                         created date; the copy's paths point into it.
  sum <file> <store>     the file's SHA-256 kept in store the first time, compared with it the next.
  ls <dir>               files below dir, relative.
"""
import filecmp
import hashlib
import json
import os
import struct
import shutil
import subprocess
import sys
import time

cmd, args = sys.argv[1], sys.argv[2:]
# "@file" stands for the path written in that file (a self-test `marker`); a package stands for its project.json in sum.
args = [open(a[1:]).read().strip() if a.startswith("@") else a for a in args]
if cmd == "sum" and os.path.isdir(args[0]):
    args[0] = os.path.join(args[0], "project.json")
if cmd == "move":
    src, dst = args
    shutil.rmtree(dst, ignore_errors=True)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    subprocess.run(["ditto", src, dst], check=True)
    shutil.rmtree(src)
    print(f"moved {src} to {dst}")
elif cmd == "touch":
    later = time.time() + 120
    os.utime(args[0], (later, later))
    print(f"touched {os.path.basename(args[0])}")
elif cmd == "resize":
    with open(args[0], "ab") as f:
        f.write(b"\0" * 6)
    print(f"resized {os.path.basename(args[0])} to {os.path.getsize(args[0])} bytes")
elif cmd == "rebounce":
    size = os.path.getsize(args[0])
    with open(args[0], "r+b") as f:
        f.seek(size // 2)
        block = f.read(6000)
        f.seek(size // 2)
        f.write(bytes(255 - b for b in block))
    later = time.time() + 300
    os.utime(args[0], (later, later))
    print(f"rebounced {os.path.basename(args[0])}: {os.path.getsize(args[0])} bytes as before, new date")
elif cmd == "filler":
    os.makedirs(args[0], exist_ok=True)
    for i in range(int(args[1])):
        open(os.path.join(args[0], f"f{i:06d}.txt"), "w").close()
    print(f"filler: {args[1]} files in {args[0]}")
elif cmd == "cmpwav":
    def wavs(root):
        out = {}
        for d, _, files in os.walk(root):
            for name in files:
                if name.lower().endswith(".wav"):
                    out[name] = os.path.join(d, name)
        return out
    a, b = wavs(args[0]), wavs(args[1])
    same = [n for n in a if n in b and filecmp.cmp(a[n], b[n], shallow=False)]
    for n in sorted(set(a) | set(b)):
        if n not in same:
            print(f"DIFFERS or missing: {n}")
    print(f"cmp: {len(same)} of {len(a)} wav files identical ({len(b)} on the other side)")
elif cmd == "diff":
    la, lb = open(args[0]).read().splitlines(), open(args[1]).read().splitlines()
    differ = [i for i in range(max(len(la), len(lb))) if (la[i:i + 1] or [None]) != (lb[i:i + 1] or [None])]
    for i in differ[:5]:
        print(f"line {i + 1}:\n  before {la[i] if i < len(la) else '-'}\n  after  {lb[i] if i < len(lb) else '-'}")
    print(f"diff: {len(la)} and {len(lb)} lines, {len(differ)} differ")
elif cmd == "grep":
    text, path = args
    print(f"grep '{text}': {open(path).read().count(text)} in {os.path.basename(path)}")
elif cmd == "bigwav":
    path, mb = args[0], int(args[1])
    data = mb * 1024 * 1024 // 6 * 6
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 36 + data) + b"WAVE")
        f.write(b"fmt " + struct.pack("<IHHIIHH", 16, 1, 2, 48000, 48000 * 6, 6, 24))
        f.write(b"data" + struct.pack("<I", data))
        block = b"\0" * (6 << 20)
        left = data
        while left > 0:
            f.write(block[:min(left, len(block))])
            left -= min(left, len(block))
    print(f"bigwav {os.path.basename(path)}: {os.path.getsize(path)} bytes")
elif cmd == "collectcheck":
    copy, original = (os.path.realpath(a) for a in args)
    def sha(path):
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(1 << 22), b""):
                h.update(block)
        return h.hexdigest()
    doc = json.load(open(os.path.join(copy, "project.json")))["document"]
    pairs = []
    for s in doc.get("sources", []):
        loc = s["location"]
        if "external" in loc:
            print(f"OUTSIDE the copy: {loc['external']['path']}")
            continue
        name = loc["package"]["fileName"]
        made = os.path.normpath(os.path.join(copy, "sources", name))
        origin = (s.get("origin") or {}).get("consolidated")
        pairs.append((made, origin["path"] if origin and name.startswith("../") else os.path.join(original, "sources", name)))
    def walk(node):
        if isinstance(node, dict):
            if "inPackage" in node:
                made = os.path.join(copy, node["inPackage"])
                if os.path.realpath(node["path"]) != os.path.realpath(made):
                    print(f"PATH not in the copy: {node['path']}")
                pairs.append((made, node["origin"]["consolidated"]["path"]))
            elif "path" in node and "frameCount" in node:
                print(f"OUTSIDE the copy: {node['path']}")
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)
    walk(doc.get("sequence"))
    seen, same = set(), 0
    for made, orig in pairs:
        if made in seen:
            continue
        seen.add(made)
        a, b = os.stat(made), os.stat(orig)
        checks = {"checksum": sha(made) == sha(orig), "size": a.st_size == b.st_size,
                  "modified": a.st_mtime_ns == b.st_mtime_ns, "created": a.st_birthtime == b.st_birthtime}
        bad = [k for k, ok in checks.items() if not ok]
        if bad:
            print(f"DIFFERS ({', '.join(bad)}): {os.path.relpath(made, copy)}")
        else:
            same += 1
    print(f"collectcheck: {same} of {len(seen)} files in the copy identical to their originals in checksum, size, "
          f"modified and created date")
elif cmd == "sum":
    path, store = args
    now = hashlib.sha256(open(path, "rb").read()).hexdigest()
    if os.path.exists(store):
        print(f"sum {os.path.basename(path)}: {'the same as before' if open(store).read() == now else 'CHANGED'}")
    else:
        open(store, "w").write(now)
        print(f"sum {os.path.basename(path)}: kept")
elif cmd == "ls":
    for d, _, files in sorted(os.walk(args[0])):
        for name in sorted(files):
            print(os.path.relpath(os.path.join(d, name), args[0]))
