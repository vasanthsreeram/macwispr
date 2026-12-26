"""latency.py <events> <watch> ...: ms from each event to the next change on the screen, for pairs of files.
Events that come while something else still moves are left out."""
import sys, statistics
blood = {"1": "key down", "8": "draft", "9": "done"}
swift = {"0": "key down", "1": "draft", "2": "draft", "3": "draft", "4": "draft", "6": "done"}
found, args = {}, sys.argv[1:]
names = blood if args[0] == "blood" else swift
for e, w in zip(args[1::2], args[2::2]):
    changes = [float(l.split()[1]) for l in open(w) if l.split() and not l.startswith("poll")]
    for a in (l.split() for l in open(e)):
        if len(a) != 3 or a[0] != "event" or a[1] not in names: continue
        t = float(a[2])
        before, after = [c for c in changes if c <= t], [c for c in changes if c > t]
        if after and (not before or t - before[-1] > 0.05): found.setdefault(names[a[1]], []).append((after[0] - t) * 1000)
for k, v in found.items(): print(f"{k:9} median {statistics.median(v):6.1f} ms  range {min(v):.1f} to {max(v):.1f}  n={len(v)}")
