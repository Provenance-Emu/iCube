# Cached Interpreter experiments

In Settings → Performance Tuning, select Cached Interpreter. Open Interpreter Experiments. Each option is on by default and takes effect on the next game launch. Exit to the library before changing a setting. Loading a save without restarting keeps the previous interpreter configuration.

| Switch | Settings key | What changes |
| --- | --- | --- |
| PSQ Integer Stores | `cirQuantizedStores` | Direct integer stores on eligible RAM, with finite checks and clamping before truncation |
| PSQ Integer Loads | `cirQuantizedLoads` | Direct integer loads using the live quantization register, including scale and sign |
| Word Load and Branch Fusion | `cirLoadCompareFusion` | One callback for lwz, cmpwi and an equality branch |
| Byte and Halfword Branch Fusion | `cirNarrowLoadFusion` | The same sequence with lbz, lhz or lha |
| Compare and Return Fusion | `cirCompareReturnFusion` | cmplw or cmpwi followed by a conditional return |
| Unsigned Word Branch Fusion | `cirUnsignedLoadFusion` | One callback for lwz, cmplwi or cmplw and an equality branch |
| Indexed Load and Return Fusion | `cirIndexedReturnFusion` | One callback for lwzx, cmplw and a conditional return when Compare and Return Fusion is enabled |
| Unsigned Ordering Branch Fusion | `cirOrderedLoadFusion` | lwz and cmplw followed by a branch on LT or GT, independent of the unsigned equality switch |
| Signed Register Branch Fusion | `cirSignedRegisterFusion` | lwz and cmpw followed by a branch on LT, GT or EQ |
| Vector Register Transfers | `cirRegisterBursts` | Four words per NEON iteration in lmw and stmw on ARM64 |

In Performance A/B & Snapshots, **Interpreter Experiments OFF** and **Interpreter Experiments ON** change just these ten settings. The broader All Optimizations presets also affect the parent options. After restarting, use Copy State in the performance HUD to record the configuration with the result.

These switches refine existing optimizations. Leave the parent options for direct RAM access and micro-op fusion enabled. The load and branch combinations also require memory micro-ops and micro-op pairing. The separate PSQ float switch does not control integer formats. Turning all ten switches off leaves other interpreter, graphics and audio optimizations intact.

## Compare two configurations

1. Use Performance A/B & Snapshots to save the current settings. Disable adaptive clocking and keep CPU and VI clocks at 100%. Hold the engine, renderer, resolution and speed limit fixed.
2. Make a new snapshot with the switches on. Duplicate the conditions with one switch off and save a second snapshot. Restoring a six- or eight-switch snapshot disables experiments introduced after it was saved. Snapshots that predate the experiment controls leave the whole group unchanged. Other missing keys are left alone.
3. Alternate the two configurations in both orders. Restart the title for each change. Load the same slot, wait for the scene to settle, then sample the same interval without input. Give the device time to cool. Record emulation speed, frame times, audio glitches and visual differences. A game capped at full speed can hide throughput changes.
4. Restore the original snapshot. Reset Optimizations returns all interpreter optimizations to their compiled defaults.

On macOS, run `python3 Tools/jitless-cpu/run.py` from the checkout with the fmt submodule initialized. It runs address and undefined behavior sanitizers, then times isolated callbacks and RAM fixtures. The fixtures exclude full memory translation, rendering and device thermal behavior.
