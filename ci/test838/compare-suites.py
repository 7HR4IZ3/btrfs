"""Compares the project's own test suite between the two drivers.

Usage: compare-suites.py <dir with suite-original/ and suite-patched/>
Prints the tests that fail a different number of times. A test whose results overlap between
the drivers is a fluke of timing as far as we can tell; one that doesn't is a real change.
"""
import collections
import glob
import re
import sys


def failures(variant):
    runs = []
    for fn in sorted(glob.glob(f"{sys.argv[1]}/suite-{variant}/**/run*.txt", recursive=True)):
        count, why = collections.Counter(), {}
        for line in open(fn, encoding="utf-8-sig", errors="replace"):
            m = re.match(r"(.*), FAIL(?: \((.*)\))?\s*$", line)
            if m:
                count[m[1]] += 1
                why.setdefault(m[1], []).append(m[2] or "")
        runs.append((count, why))
    return runs


old, new = failures("original"), failures("patched")
print(f"runs: original {len(old)}, patched {len(new)}")
if not old or not new:
    sys.exit("missing results")

names = {n for r in old + new for n in r[0]}
real, flukes = [], []
for n in sorted(names):
    a, b = [r[0][n] for r in old], [r[0][n] for r in new]
    if a == b:
        continue
    line = f"{n}: fails original {a}, patched {b}"
    if min(b) > max(a):
        extra = next((r[1][n][-1] for r in new if r[0][n]), "")
        real.append("WORSE  " + line + f"  ({extra})")
    elif max(b) < min(a):
        real.append("BETTER " + line)
    else:
        flukes.append("varies " + line)
print("\n".join(real or ["no test is consistently better or worse"]))
print("\n".join(flukes))