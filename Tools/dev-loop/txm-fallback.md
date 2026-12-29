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

**Four-launch device regression passed** on 2026-12-28 in iCube 397 QA on an iPhone 16 Pro Max running iOS 27.2.1. The app and locally compiled Dolphin core used `e5c48f59d1`. The embedded arm64 UUID matched the source build (`BB30BBBB-C840-3BC4-99AF-066C8894854F`).

| Launch | Observed result |
| --- | --- |
| Fallback | Luigi’s Mansion (`GLME01`) started with the cookie clear. |
| Seed | The fixture persisted the cookie and exited at the library without starting a game. |
| Recovery | The next process read the cookie, cleared it during fallback and started the game. |
| Repeat | A fresh process started the game with the cookie still clear. |

All three game boots reported `txm-interpreter-fallback`, cached interpreter (`cpu=5`), software vertex loading and `authorized=0`. The unmodified checker passed the four captures and rejected the recovery and repeat logs in reverse order.

The QA build preselected the no-JIT prompt response and disabled crash reporting.
The test simulated an interrupted handshake with the cookie writer. The pinned
binary lacked two interpreter settings at link time, so the test used the core
built from the same commit as the app.

### Pending device checks

- [ ] Successful StikDebug JIT authorization and sustained JIT gameplay.
- [ ] Verify the 64 MiB crash regression by exercising JIT execution past the previous fault boundary.
- [ ] Independently verify authorization across the full 160 MiB region.

Elapsed play time and the requested allocation size alone cannot establish coverage.
