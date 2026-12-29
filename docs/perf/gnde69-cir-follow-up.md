# Need for Speed Underground on the cached interpreter

## Race state and limits

The saved GNDE69 slot 1 race resumes at 0x8025df28. At 0x8025df48 there
are eight consecutive address calculations followed by paired-single loads.
Two other locations, branches at 0x8003e3b4 and 0x800465b0, use register
countdowns. This is a static observation from a hash-checked state. A
runtime profile is needed to tell how often these paths run. No save data
is needed to run the synthetic tests.

The graphics upload loop at 0x8025e288 has a changing load address, three
writes into the gather pipe, and a signed comparison. It is doing real
work. Keep its memory accesses and branch. The earlier [device
investigation](../handoff-2026-09-23.md) found less than one percent from
the separate gather-copy experiment.

## What to compare

Use a release build without profiling, jitless cached interpreter, a fixed
clock and resolution, and the same state. Exit to the library before each
change, relaunch and warm up equally. Test A B B A and reverse the order
after cooling. Record new game frames per wall second, emulation speed,
p95 frame time, audio underruns and thermal state. Compare visuals, sound
and progress at the same race checkpoint. Leave all other settings fixed.

* **Relaxed Idle Loop Detection** affects only the exact decrement and
  conditional back edge. The final iteration in a slice executes normally.
* **PSQ Address Fusion** uses the original paired load including its live
  quantization register and fallback. Keep Fast Integer Load/Store and
  Micro-op Fusion enabled. The first FPU check remains separate.
* **Skip Guest Cache Hints** omits empty PowerPC cache-touch handlers.
  The hook check and cycle charge remain.
* **CachedInterpreter Prefetch** is separate. It prefetches two host
  register arrays on dispatcher entry. Leave it off as the baseline.
  The [existing phone sweep](data/2026-09-26-GZLE01-outset-run1.json)
  recorded mean speeds 1.319, 1.326, 1.312, 1.345 in off/on/on/off order.
  The paired comparisons disagree. That sweep used GZLE01, not GNDE69.

## Local checks

Run `python3 Tools/jitless-basics/run.py` and `python3 Tools/jitless-cpu/run.py`
from the repository root. Five M2 Max runs gave these median time
reductions relative to the separate actions.

| Fixture | Time saved |
| --- | ---: |
| 256 decrements in one timing slice | 98.8% |
| Four callback model including one data cache touch | 41.4% |
| Single address calculation and load probe | 15.0% |
| Six chained address calculations and load probes | 13.6% |
| Hot register array model with host prefetch enabled | 21.2% |

The probes isolate dispatch and use a stand-in for the unchanged memory
operation. The register model has a very small working set and no actual
game traffic. Neither fixture establishes a frame-rate improvement. The
sanitizer runs cover wrapped addresses, branch prediction encodings,
countdown boundaries, condition and carry bits, and tagged successors.
