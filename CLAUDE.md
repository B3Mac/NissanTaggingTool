# Nissan Tagging Prep: handoff

This is a macOS app Brendan (MixedbyBrendan, freelance post audio) uses every week to prep Pro Tools sessions for Nissan retail TV tagging. It has to stay **offline**: nothing may leave the Mac. Version 1.7 (Dec 2026).

Repo: https://github.com/B3Mac/NissanTaggingTool (private).

Brendan likes short, skimmable answers. When he asks how to do something, give him the terminal command too.

## What it does (5 steps, one window)
1. **Scripts.** Drop a folder of script `.docx` files. Each script's base video is the `REF JOB #` field in its header table (`BASE: X / INCENTIVE: Y` or `College base - X` means X). The title is a cross-check. ISCI, title, spot and length come from the same table.
2. **Find Assets.** Looks in `/Volumes/omcprod/projects/Tools/Redslash/Nissan Retail/02_TM ASSETS_ New` read-only (default; changeable). New in 1.7: the file list comes from the **Vault catalog** when it can (see below); otherwise it walks the folder. Bases live in `01_TV/<Model>/<year>/<CODE>_…_BroadcastMix_23-07sec.mov`; `23-07sec` is a :30, `12-03sec` a :15, and `17-13sec` a college-tag base. With no exact code match it shows candidates for the user to confirm. Bases are grouped by car model.
3. **Copy to Session.** Copies the chosen bases and college tags into `<session>/Assets`, reusing an existing `ASSETS` folder.
4. **Create Tracks.** Makes one blank Pro Tools track per script, named with its ISCI.
5. **Import Videos.**
   - Each base's first frame of picture lands on a half-hour grid mark (01:00, 01:30…), with the 2-pop 2 s before it.
   - All base audio goes on one stereo track, **BASE VIDEO AUDIO**.
   - Video and audio are trimmed up to the 2-pop.
   - A marker goes at picture start: `Car - Title :len`, plus ` - School` on college bases.
   - College tag **audio** goes on **Base College Tag Audio** under its 17-13 base, covering the spot's last 7 or 5 s. Extra schools on the same base go on playlists `.01`, `.02`.
   - New in 1.6, **Use open space**: step 5 first reads what's already in the session and puts new bases in free grid slots instead of on top of old ones.

## Hard rules (don't break these)
- **Copy only.** Source videos are opened read-only. They are never moved, linked, renamed or modified. Copies are byte copies, SHA-256 verified, and never overwrite. Pro Tools only ever imports the copy in the session's Assets folder.
- **Offline.** No network calls, analytics or updaters.
- **No `@State`.** With the macOS 27 SDK it's a macro that plain `swiftc` can't load. Put view state in `Model` (`@Published`) or `@AppStorage`. `@Binding`, `@StateObject` and `@AppStorage` are fine.
- **Keep the build plain:** one Swift file compiled with `swiftc` (no Xcode project, no packages). The Python helper uses only the standard library and must run on **Python 3.9**, the Command Line Tools python3.
- **Never act on the wrong session.** The helper checks that the open Pro Tools session is one of the `.ptx` files in the chosen session folder before changing anything.
- **Old SwiftUI result builders allow at most 10 children per container**, so wrap extra views in `Group {}`.

## Files
| File | What it is |
|---|---|
| `NissanTaggingPrep.swift` | The whole app. Sections: `// MARK: - Data` (ScriptInfo, BaseItem, CollegeTag), `Script parsing`, `Finding base videos`, `Copy into session`, `Session paths`, `Pro Tools control` (`enum PT`: Accessibility + keystrokes), `Model` (ObservableObject: the steps, scripting helper calls), `Views`. |
| `ptsl_helper.py` | Talks to Pro Tools' scripting service (PTSL, gRPC on `127.0.0.1:31416`) with a hand-rolled HTTP/2 + gRPC client. It also reads `.mov` files itself (2-pop and picture start, no ffmpeg). It is bundled inside the app. Commands: `probe`, `plan`, `finish`, `tags`, `layout`, `catalog` (plus the old `audio`). It takes one JSON plan file and prints one JSON event per line (`status`, `plan`, `item`, `layout`, `done`, `fatal`). |
| `build.sh` | Compiles (arm64, plus Intel if possible), builds `Nissan Tagging Prep.app`, ad-hoc signs it, closes the running copy, opens the new one, then runs `package.sh`. The version is in two `<string>1.x</string>` lines. |
| `package.sh` | Writes `dist/Nissan Tagging Prep.zip` (the app plus `README.rtf`) for sending to a colleague. It doesn't rebuild. |
| `README.md` | The GitHub page: what the app does, requirements, build, settings. |
| `docs/README.rtf` | Setup guide for colleagues, copied into the zip as `README.rtf`. Keep it **plain ASCII RTF**. |
| `tests/mock_pt.py` | Stand-in Pro Tools scripting server. It checks every request strictly against the real PTSL definitions from `py-ptsl` and keeps a small fake session. |
| `tests/run_helper_tests.py` | Helper tests against the stand-in: layout, finish, tags/playlists, and plan (plan needs ffmpeg). The `catalog` tests build a small fake vault and need no stand-in. |
| `AppIcon.icns`, `nissan_logo.png` | Icon and logo. |

## Build, run, test
```bash
cd ~/Downloads/NissanTaggingPrep          # wherever this folder is
./build.sh                                # compile + install + open; paste errors back if it fails
pip3 install py-ptsl grpcio               # once, for the tests
python3 tests/run_helper_tests.py         # all helper tests (about a minute)
python3 tests/run_helper_tests.py layout  # just the ones whose name contains "layout"
python3 tests/run_helper_tests.py catalog # the Vault catalog ones
python3 -c "import ast;ast.parse(open('ptsl_helper.py').read(),feature_version=(3,9))"   # still 3.9-clean?
```
- The tests start the stand-in on a random port and point the helper at it with `NTP_PTSL_PORT`, so they never touch a running Pro Tools.
- The real log is `~/Library/Logs/NissanTaggingPrep/scripting.log`; Brendan sends it when something fails. Each helper call starts with `=== ptsl_helper <command>`, and every request and reply is logged.
- Each rebuild changes the ad-hoc signature, so macOS may ask for Accessibility permission again (System Settings > Privacy & Security > Accessibility).
- Before handing over a build, test step 5 on a scratch Pro Tools session (`TEST`) with "First one only (test)" ticked.

## How step 2 gets its file list (`Model.scanAssets`), new in 1.7
- The Vault Browser (a separate team app, not ours) keeps a SQLite catalog of the whole vault at `Nissan Retail/_VaultApp/catalog/catalog.db`, with `catalog.json` beside it (who scanned it and when). Its `files` table has every file's `relpath` relative to the vault (`UNIQUE`, so indexed) plus `meta.scanned_at`. We only depend on those two.
- `ptsl_helper.py catalog plan.json` finds the nearest `_VaultApp/catalog/catalog.db` at or above the assets folder and opens it with `?mode=ro&immutable=1`: no lock, journal or write, ever.
  - It reads the assets folder's rows with an index range (`relpath >= 'X/' AND relpath < 'X0'`) and keeps what the folder walk would list: videos, nothing hidden, nothing inside a package.
  - Every folder holding one of the scripts' base or tag codes is re-listed live (`os.listdir`), so a new revision dropped next to the old one, or a deleted file, is seen.
  - It writes the paths to `plan["out"]` and emits one `catalog` event (`ok`, `count`, `folders`, `gone`, `missing`, `scanned_at`, `by`, `seconds`), or `ok: false` + `reason`.
  - Not used when the catalog is missing, unreadable, more than 7 days old, or doesn't cover the assets folder.
- The app then checks every base code (any file name) and tag code (college tag folders only) has a file, exactly as `Finder` matches. If any is missing, or the catalog wasn't used, it walks the folder as before. The line under the folder path says which happened.
- **Scan Again** always walks the folder. New scripts loaded after a catalog read make step 2 read it again. Setting: "Find bases with the Vault catalog" (`useVaultCatalog`, default on).
- Known limit: a new file in a *new* folder, for a code the catalog already has elsewhere, isn't seen until the catalog is rescanned. Scan Again covers it.

## How step 5 works (`Model.startImport`)
1. **`layout`** (if "Use open space" is on): `GetTrackList`, then `GetTrackPlaylists` + `GetPlaylistElements` for every video track and for `BASE VIDEO AUDIO` / `Base College Tag Audio*`, on all playlists.
   - Slot *k* is the window from 30 s before grid mark *k* to 30 s before mark *k+1*; anything there takes the slot.
   - If those commands aren't available, it falls back to **named** markers (the template's unnamed SPOT markers are ignored).
   - It also returns video clip names per slot. The app uses them to warn "this base is already in the session".
   - `Model.timecode(for:)` then gives each new base the next free slot. Bases already imported in this run keep their time.
   - If the layout can't be read at import time, nothing is imported; the user can turn the setting off.
2. **`plan`**: reads each base's head. It finds the 2-pop (1 kHz, about one frame, silence around it) and the picture start (from video frame sizes), then asks Pro Tools for the frame rate and session start. It returns `start_tc` (where the file starts so picture is on the mark), `trim_tc` (the 2-pop) and each college tag's `tag_tc`/`tag_end_tc`. A base that would start before the session start is skipped with a message.
3. **Video import by keystrokes** (`PT.importVideo`):
   - Click the Main Counter (found through Accessibility) and type **8 digits** with no separators (digits shift in from the right).
   - Press ⌥⇧⌘I, then in the file picker ⇧⌘G, paste the path, Return, Return. Pick "Main Video Track" and audio on/off in Video Import Options.
   - The cursor position is read back through Accessibility before each import.
4. **`finish`** (PTSL):
   - **Audio:** `ImportAudioToClipList` (if the video won't import directly, it falls back to an `afconvert` WAV in Audio Files), then `SpotClipsByID` onto BASE VIDEO AUDIO.
   - **Trim:** `SelectTracksByName` → `SetTimelineSelection` → read the selection back and refuse unless it is exactly those tracks and that range → `Clear`. This runs in Slip with link options on, and the edit mode and options are restored afterwards, including on Cancel (SIGTERM).
   - **Markers:** `CreateMemoryLocation`, on the SPOT ruler if the session already has markers there; duplicates are skipped.
5. **`tags`**, college tag audio, one helper call per playlist step:
   - **`first`:** spot the *last* school layer and rename that playlist `.0N`.
   - **`select`:** select only the tag track. The app then presses **Control+\\** (New Playlist; `PT.newPlaylist` accepts a naming dialog if one appears).
   - **`next`:** wait for the new playlist, name it, spot that layer.
   - The loop ends with the first schools on the playlist named exactly `Base College Tag Audio`, so the main playlist is showing.
   - **`recover`:** if no playlist appears, rename the showing playlist back, clear what went on it, and spot the first schools.
   - Playlists are only built when no tags are on the track yet. Otherwise extra schools are listed for doing by hand.

## Pro Tools facts learned the hard way
- PTSL reports Pro Tools version 2026 on Brendan's Mac. Header version 5 works. Status 3 means Completed and 4 means Failed.
- Timecode comes back **with subframes**: `00:59:52:00.00`. Always pass it through `tc_clean`/`tc_frames`.
- `SpotClipsByID` needs `dst_location_data: {location_type: "Start", location: {location: tc, time_type: "TLType_TimeCode"}}`. The older `location_value` form is refused.
- Track types are `TT_Video` / `TT_Audio`. Unselected tracks have `is_selected: "None"`. Track ids look like `{00000000-2a000000-…}` and survive renames.
- Renaming a track (`RenameTargetTrack`) renames its **active playlist**; playlist names are unique in a session.
- PTSL can't create or switch playlists (no such commands up to py-ptsl 602), hence the Control+\\ keystroke. `GetTrackPlaylists` (154) and `GetPlaylistElements` (158) are read-only.
- Brendan's TEST session runs at 23.976, starts at 00:59:52:00, and has one video track `BASE VIDEO`. The session must start before about 00:59:53:00, or the first slate won't fit.
- Importing video with "Import audio" always makes a new audio track per video. That's why audio goes through the Clip List instead.
- Open/Save panels belong to another process: drive them with keystrokes only.

## The media
- Bases: 23.976 ProRes, 16-bit stereo PCM. Slate is frames 0–119, the 2-pop is frame 120, black runs 121–167, picture starts at 168. Embedded timecode is unreliable (00:59:53:00, 00:00:00:00 or 01:00:00:00), so it is ignored.
- Oddities:
  - `NOBR6229H` and `NOBB3523H` have audio 1 frame late in the source. This is reported, not corrected.
  - `NOBR6554H` (Heisman) has no leader. It goes in with its first frame on the mark and isn't trimmed.
  - `NOAR0363H` pads every frame, so its picture start can't be read from frame sizes and the pop is used.
- College tags: `01_TV/NCAA COLLEGE TAGS 7s 5s/Base Video/<School>/…_07.mov` (7 s, 168 frames) and `_05` (5 s). They have no leader. Skip `old`, `Do_NOT_USE` and year folders.
  - Codes are usually `NIHQ…`, but Baylor is `NRCE649873` and newer ones are `NOBR…H`.
  - `NIHQ3943310R2` is in both the Texas and Arizona folders; the school name decides.
- How a script asks for a college tag: REF JOB # `College base - NORO3794H / Offers in …`, a title ending `/Tennessee Tag`, and a body line `INSERT TENNESSEE TAG - NIHQ3943320`.
  - Geo tags ("USING NOMW0136H CHICAGO TAG") are **not** college tags.

## Status
- 1.3–1.5 are in daily use: picture on the mark, one-track audio, trim to the 2-pop, markers, college tags under their base.
- **1.7 (this version):** step 2 reads the Vault catalog. Helper tests: 28 pass (19 + 9 catalog) on Linux, Python 3.13 with 3.9 syntax checked. The new Swift was type-checked and run on Linux against the real helper (catalog used / code missing / setting off / Scan Again / no catalog). Checked read-only against the real catalog on 17 Dec 2026. **Not yet built on the Mac.**
- **1.6:** "Use open space" plus the test harness and this file.
  - The helper side passes all 19 tests on the Mac (Python 3.9.6, including `plan` with ffmpeg), 11 Nov 2026.
  - The Swift built on the Mac with `./build.sh` on 11 Nov 2026 with no errors (Apple silicon and Intel). **Step 5 has not been run in 1.6 yet.**
  - `GetPlaylistElements` hasn't been seen against real Pro Tools yet. Check the log after the first run (look for `layout:` lines).

## Ideas not built
- Port the Python helper to Swift: no Command Line Tools needed, one less moving part.
- Video import through PTSL `ImportVideo` instead of keystrokes. It exists, but the keystroke path is proven and fast enough.
