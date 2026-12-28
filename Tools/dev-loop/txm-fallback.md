# ICUBE-1BF device regression check

This check covers a TXM device booting a game when a debugger is no longer attached.
It does not grant JIT access or change the boot decision. Use a dedicated iOS Debug
installation with crash reporting disabled before seeding a cookie. A fixture in an
ordinary installation could be mistaken for a real interrupted launch. Keep the
game library and test saves separate from the user's installation.

## Capture four launches

Use the same physical TXM device, app installation and game throughout. Record the
OS, app revision and **embedded core revision** separately. Select the software
vertex loader, leave the CPU set to JIT and unset any forced handshake overrides.
Capture each process's complete console in a separate local file. In the Xcode
scheme, set the launch environment variable `ICUBE_QA_TXM` as follows.

1. **fallback.log** — Set `observe`. Use a session where the system still reports
   JIT acquired after debugger disconnection. Start the game with no debugger
   attached. Choose “Use No JIT Mode” if prompted. Wait for the settings dump
   at game start, then quit the app.
2. **seed.log** — Set `seed`. Launch only to the library. Wait for
   `persisted interrupted-handshake fixture=1`, then terminate the process.
   This calls the normal cookie writer. It simulates the persisted state after
   an interruption without inducing a crash.
3. **recovery.log** — Restore `observe` and repeat step 1. The decision must
   see the persisted cookie and clear it while keeping authorization false.
4. **repeat.log** — Cold launch again as in step 1. The cookie must start clear.

Remove the variable after testing. If interrupted after seeding, clear the test
cookie using the app's Debug settings before reusing the QA installation.
Keep console captures local. They can contain identifying information.

Run from the repository root with the expected game ID.

```sh
python3 Tools/dev-loop/check_txm_fallback.py --game GLME01 fallback.log seed.log recovery.log repeat.log
python3 -m unittest discover -s Tools/dev-loop -p 'test_txm_fallback.py'
```

The checker requires separate launch PIDs, acquired JIT with no debugger attached,
`txm-interpreter-fallback`, cached interpreter (5), software vertex loading,
no authorization and the expected game start on all three boots. An ordinary
`mode=none` boot fails even if the same game starts. The native
`TXMHandshakeTests` exercise the cookie policy without a device or broker.

## Recorded evidence and limits

On 2026-12-28 iCube 397 QA ran Luigi’s Mansion (`GLME01`) on an iPhone 16 Pro Max
with iOS 27.2.1. The embedded arm64 UUID matched the locally built #397 core
(`314511e90a`, UUID `3934EF84-1878-34DB-8D8C-BAF97EA2BAE7`). These captures
came from the earlier instrumented QA build. It preselected the no-JIT prompt
response. They cover fallback, seeded cookie recovery and a subsequent clean boot.
They do not test the new diagnostic switches in this change.

**Pending** — successful JIT gameplay, execution past the old 64 MiB fault
boundary and independent confirmation of all 160 MiB. The StikDebug attempt
reached the game in ordinary interpreter mode. Elapsed play time, the requested
allocation size and a successful boot alone cannot establish memory coverage.
