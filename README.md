<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/nissan_logo_white.png">
    <img src="nissan_logo.png" alt="Nissan logo" width="180">
  </picture>
</p>

<h1 align="center">Nissan Tagging Prep</h1>

A macOS app that sets up a Pro Tools session for a week of Nissan retail TV tagging. Drop in the scripts, and it finds every base video, copies them into the session, makes a track per script, and lays the bases out on a half-hour grid. Each base comes in with picture on the mark, the slate trimmed off, a marker on it, and college tag audio where a script calls for one.

Built by Brendan McDonnell (MixedbyBrendan) for his own Nissan work. It runs **fully offline**: nothing leaves the Mac.

---

## The problem it solves

Every tagging round starts the same way: read a stack of scripts, work out which base spot each one rides on, dig those bases out of the vault, copy them into the session, make a track per ISCI, then import, line up, trim and label every base by hand. It's an hour of careful, repetitive work before any mixing starts, and every step is a chance to grab the wrong revision or drop a spot a frame off.

Nissan Tagging Prep does that setup in a few minutes and does it the same way every time.

## What it does, step by step

The window walks through five steps. Each one opens when the one before it is done.

| Step | What happens |
|---|---|
| **1. Scripts** | Drop in a folder of script `.docx` files. From each script's header table it reads the ISCI, title, spot and length, and the **base video** (the `REF JOB #` field: `BASE: X / INCENTIVE: Y` or `College base - X` means base X). The title is used as a cross-check. College tag scripts (`INSERT TENNESSEE TAG - NIHQ3943320`) are spotted too. |
| **2. Find Assets** | Finds each base in the TM assets folder (`…/Nissan Retail/02_TM ASSETS_ New`), read-only. An exact ad-code match is picked automatically. Otherwise it shows the closest files by title and length for you to confirm. College tags are found in `NCAA COLLEGE TAGS 7s 5s`, skipping `old` and `Do_NOT_USE` folders. Bases are grouped by car model. |
| **3. Copy to Session** | Copies the chosen bases and tags into the session's `Assets` folder. Copies are byte-for-byte and checksum-verified, and never overwrite anything. |
| **4. Create Tracks** | Makes one blank Pro Tools track per script, named with its ISCI, below the track you select. |
| **5. Import Videos** | Imports every base onto the grid and finishes the session (see below). |

### What you end up with in Pro Tools

Each base gets its own half-hour slot, starting at hour 1:

```
00:59:53:00  slate (trimmed away)
00:59:58:00  2-pop                      <- video and audio start here
01:00:00:00  picture starts             <- marker "Rogue - Comfortable :30"
01:00:23:00  college tag audio (7 s)    <- on "Base College Tag Audio"
01:00:30:00  end of spot
01:29:58:00  next base's 2-pop
01:30:00:00  next base's picture ...
```

- **Picture on the mark.** The first frame of picture lands exactly on the grid time, with the 2-pop two seconds before it. The app finds the pop and the picture start by reading the file itself. It doesn't trust embedded timecode, which is often wrong on these files.
- **One audio track.** Audio from every base goes on a single stereo track, `BASE VIDEO AUDIO`.
- **Trimmed.** Video and audio are cut up to the 2-pop, so the slate is gone and the pop stays.
- **Markers.** A marker at each picture start names the car, title and length (`Rogue - Comfortable :30`). College bases add their schools. Names can be edited before importing.
- **College tags.** Tag audio goes on `Base College Tag Audio`, under its 17-13 base, covering the last 7 or 5 seconds of the spot. When one base has several schools, the extra ones go on playlists `.01`, `.02` and so on.
- **Open space.** Going back to a session that already has bases in it? The app reads what's there first and puts new bases in the free slots, never on top of existing ones.

## Built to be safe

- **Offline.** No network calls, analytics or update checks. It only talks to Pro Tools on the same Mac.
- **Copy only.** Source videos in the vault are opened read-only. They are never moved, renamed, linked or modified. Pro Tools only ever imports the copy in the session's Assets folder.
- **Right session or nothing.** Before changing anything, it checks that the session open in Pro Tools is the one in the folder you chose.
- **Careful edits.** Before each trim it reads Pro Tools' selection back and refuses unless it's exactly the tracks and range it asked for. The edit mode is put back afterwards, even if you cancel.

## Finding files fast: the Vault catalog (1.7)

The team's Vault Browser app keeps a catalog of every file in the vault. When that catalog is there, step 2 reads the file list from it in about 0.1 s instead of scanning the network folder, which takes 10 s or more. It reads the catalog **read-only** and never writes to it. Then it re-checks live the folders that hold the scripts' codes, so a revision dropped in today is still seen.

If a code isn't in the catalog, or the catalog is over a week old or unreadable, step 2 scans the whole folder as before. **Scan Again** always scans the whole folder. Checked on 17 Dec 2026: same 5,431 files as a full scan.

## Requirements

- A Mac on **macOS 13** or later (Apple silicon; Intel too if built on a Mac that can).
- **Pro Tools** with its scripting service (PTSL), a recent version. Built and tested against Pro Tools 2026.
- **Apple's Command Line Tools**, for the bundled Python helper that step 5 uses: `xcode-select --install`
- The **omcprod** volume connected (the assets folder lives there).
- **Accessibility** permission for the app (System Settings > Privacy & Security > Accessibility). It types key commands into Pro Tools for track creation and video import.

## Build and install

```bash
git clone https://github.com/B3Mac/NissanTaggingTool.git
cd NissanTaggingTool
./build.sh
```

`build.sh` compiles the app with `swiftc` (no Xcode project needed), signs it for this Mac, replaces and opens it, and writes `dist/Nissan Tagging Prep.zip` (the app plus a colleague guide, `docs/README.rtf`) for sending to someone else.

To update later:

```bash
git pull && ./build.sh
```

Each rebuild changes the app's signature, so macOS may ask for Accessibility permission again.

## Using it well

- Try a new build on a scratch session first, and tick **First one only (test)** in step 5.
- Keep the Pro Tools Main Counter on **timecode**, and leave the keyboard and mouse alone while it imports.
- The session must start before about `00:59:53:00` so the first slate fits. A start of `00:59:50:00` or earlier is safe.

### Settings (⌘,)

| Setting | Default |
|---|---|
| Find bases with the Vault catalog | On |
| First base at hour / spacing between bases | Hour 1, 30 min |
| Use open space (skip slots already in use) | On |
| Trim each spot up to its 2-pop | On |
| Add a marker where picture starts | On |
| Audio from the base videos: one stereo track / a track per video / none | One track |
| Key delay (raise it if Pro Tools misses keystrokes) | 0.3 s |

## If something goes wrong

The row and the status line say what stopped. Every Pro Tools request and reply is logged here:

```bash
open ~/Library/Logs/NissanTaggingPrep/scripting.log
```

## What's in this repo

| File | What it is |
|---|---|
| `NissanTaggingPrep.swift` | The whole app (SwiftUI, one file). |
| `ptsl_helper.py` | Bundled helper: talks to Pro Tools' scripting service on `127.0.0.1`, reads `.mov` files to find the 2-pop and picture start, reads the Vault catalog. Python 3.9, standard library only. |
| `build.sh`, `package.sh` | Build, sign and install; make the zip to send. |
| `docs/README.rtf` | Setup guide for colleagues, shipped inside the zip. |
| `tests/` | Helper tests against a stand-in Pro Tools server (`pip3 install py-ptsl grpcio`, then `python3 tests/run_helper_tests.py`). |
| `CLAUDE.md` | Developer handoff: how everything works, Pro Tools quirks, status. |

## Version history

- **1.7** (Dec 2026): step 2 finds bases with the Vault catalog.
- **1.6** (Nov 2026): Use open space; test suite; developer handoff.
- **1.3–1.5** (Oct 2026): picture on the mark, one-track audio, trim to the 2-pop, markers, college tag audio with playlists.
- Earlier versions were called *Base Video Finder*.

---

Private, internal tool for Nissan work. Not affiliated with or endorsed by Nissan or Avid.
