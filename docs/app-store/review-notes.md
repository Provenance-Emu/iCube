# App Store Connect: App Review Information notes (iCube 1.0)

Paste the text between the rules into App Review Information > Notes. The field limit is 4000 characters; the text is 3806 including the placeholder (a real title line is about the same length; keep the total under 4000). Count it again after any edit.

OWNER items before pasting:
- **Decide first: do the homebrew and mod browsers ship in the store build?** Both are on in every build (`HomebrewBrowser.isEnabled`, `ModBrowser.isEnabled`), and the notes below disclose them. If either is turned off, remove its bullet and the matching words in "What it is" and "JIT and downloaded content".
- Fill the test title line (name, licence, public download URL). Check on a real device that it boots from a clean install and needs no Wii system files.
- Boot a game on the Mac build and confirm JIT works there. The Mac sentences below come from the code (`JitManager.m`, `iCube AppStore-macCatalyst.entitlements`); no run is recorded. If the Mac is not part of this submission, remove the Mac wording.
- Re-read the menu names in "How to test" against the final UI. They come from the current build and have not been screenshot-checked.
- The re-signed-install sentence is candid on purpose, because the source is public. You may shorten it. Do not replace it with "the app contains no JIT code": that is not true.
- The Web UI and WebDAV server starts on its own while the app is in the foreground and has no on/off switch or password (`ROMUploadServer.swift`: "Open LAN upload server: anonymous access"). The notes say so plainly; consider adding a toggle or a password before submission, since a reviewer may ask.
- Confirm there is no request logging or analytics on provenance-emu.com (GitHub Pages behind Cloudflare) before keeping the sentence about the skin catalog.

The privacy page and the Wii system files guide both returned HTTP 200 on 2026-12-21.

---

Thank you for reviewing iCube.

WHAT IT IS
iCube is a GameCube and Wii emulator for iPhone, iPad, Apple TV and Mac (guideline 4.7), built on the open source Dolphin emulator. It contains no games, BIOS or console firmware. Users import their own game files, and can get homebrew and mods (see Network use). iCube offers no commercial games or console system software. Wii system files come from the user's own console (https://icube-emu.com/guide/wii-system-files/); GameCube games and homebrew do not need them.
No iCube accounts or purchases, so no demo account is needed.

HOW TO TEST WITH A FREELY DISTRIBUTABLE TITLE
Test title: [OWNER: pick a freely distributable homebrew title + public URL. Name, licence and download URL go here.]
iPhone, iPad, Mac:
1. Save the file locally (unzip a .zip).
2. In iCube choose Import Game, pick it, then open it from the library.
Apple TV:
1. Open Settings > Sync & Network > Web UI & WebDAV, which shows a local web address.
2. Open it in a browser on the same Wi-Fi and drop the file onto the page.

JIT AND DOWNLOADED CONTENT
- iPhone, iPad, Apple TV: an App Store install uses the interpreter CPU core and a non-JIT vertex loader. It requests no JIT or dynamic-code-signing entitlement and generates no executable code. Dolphin's JIT stays inactive and hidden unless the device's owner re-signs the app with debugging entitlements.
- Mac: the app uses Dolphin's JIT to translate the emulated console's code. It requests com.apple.security.cs.allow-jit and allow-unsigned-executable-memory for this.
- The app downloads no native app code. Homebrew and mods are GameCube/Wii content that runs only inside the emulator. The developer debug server is disabled.

NETWORK USE
- Homebrew: the user can download titles from the Dolphin Depot catalogue (dolphindepot.org). Each has a report option.
- Mods: the user can download mods (patches, replacement game files, textures, cheat codes) from GameBanana (gamebanana.com). Each has a report option. iCube hosts neither catalogue.
- Web UI and WebDAV server, for importing files from the same network. It runs while the app is in the foreground and stops while a game runs, except during an upload. It has no password, so anyone on that network can reach it. It is not reachable from the internet. Nearby Devices uses Bonjour on the same network to hand off and copy games between paired devices.
- Servers the user adds (remote sources, RomM).
- Cheats: memory patches (lists of addresses and values) from codes.rc24.xyz, or typed in.
- Skins (iPhone, iPad): images and JSON layouts, no code, from provenance-emu.com and GitHub.
- Help pages: Markdown from github.com/Provenance-Emu/icube-wiki, with a bundled copy.
- Covers: optional GameTDB box art, off by default.
- App availability: a small file of on/off switches from data.provenance-emu.com. It only changes Provenance Plus wording. Nothing is uploaded.
- RetroAchievements (optional, off by default, Settings > Achievements): sends the username and password once to retroachievements.org; the returned token is stored in the app's settings file (not the Keychain), not the password. Game identifier and progress are sent while on.
- Crash reports: anonymous crash and performance reports to Sentry, on by default, off in Settings > Privacy > Share Crash Reports. Designed to exclude game names and file paths. Policy: https://icube-emu.com/privacy/

LICENCE AND SOURCE
GNU GPL version 2 or later, like Dolphin. Source: https://github.com/Provenance-Emu/iCube

TRADEMARKS
"GameCube" and "Wii" are trademarks of Nintendo. iCube is not affiliated with Nintendo. This software should not be used to play games you do not legally own. It ships no Nintendo logos or artwork; optional box art is only for games in the user's library.

Contact: git@joemattiello.com

---
