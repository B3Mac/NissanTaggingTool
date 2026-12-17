#!/usr/bin/env python3
"""Tests for ptsl_helper.py against the stand-in Pro Tools server (tests/mock_pt.py).

  pip3 install py-ptsl grpcio          # once
  python3 tests/run_helper_tests.py    # all tests
  python3 tests/run_helper_tests.py layout tags   # only tests whose name contains these words
  python3 tests/run_helper_tests.py catalog       # the Vault catalog tests (no Pro Tools stand-in needed)

Nothing here touches Pro Tools: the helper is pointed at the stand-in with NTP_PTSL_PORT.
The plan tests make small movies with ffmpeg and are skipped if ffmpeg isn't installed.
"""
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
HELPER = os.path.join(HERE, "..", "ptsl_helper.py")
MOCK = os.path.join(HERE, "mock_pt.py")
WORK = tempfile.mkdtemp(prefix="ntp-tests-")
RESULTS = []


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Run:
    """One stand-in Pro Tools session; helper commands run against it; .state() after stop()."""

    def __init__(self, name, mode="", existing=None, markers=None, start=None, seconds=20):
        self.dir = os.path.join(WORK, name)
        os.makedirs(os.path.join(self.dir, "TEST", "Assets"), exist_ok=True)
        os.makedirs(os.path.join(self.dir, "TEST", "Audio Files"), exist_ok=True)
        self.port = free_port()
        self.out = os.path.join(self.dir, "state.json")
        env = dict(os.environ, MOCK_PORT=str(self.port), MOCK_SECONDS=str(seconds), MOCK_OUT=self.out, MOCK_MODE=mode)
        if existing is not None:
            env["MOCK_EXISTING"] = json.dumps(existing)
        if markers is not None:
            env["MOCK_MARKERS"] = json.dumps(markers)
        if start:
            env["MOCK_START"] = start
        self.proc = subprocess.Popen([sys.executable, MOCK], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                break
            except OSError:
                time.sleep(0.1)

    def asset(self, name, src=None):
        path = os.path.join(self.dir, "TEST", "Assets", name)
        if src:
            shutil.copy(src, path)
        elif not os.path.exists(path):
            with open(path, "wb") as f:
                f.write(b"\0" * 64)
        return path

    def helper(self, command, plan):
        path = os.path.join(self.dir, "plan-%s.json" % command)
        with open(path, "w") as f:
            json.dump(plan, f)
        env = dict(os.environ, NTP_PTSL_PORT=str(self.port), BVF_LOG=os.path.join(self.dir, "helper.log"))
        p = subprocess.run([sys.executable, "-I", HELPER, command, path], capture_output=True, text=True, env=env, timeout=120)
        return [json.loads(line) for line in p.stdout.splitlines() if line.startswith("{")]

    def stop(self):
        self.proc.wait(timeout=60)
        with open(self.out) as f:
            return json.load(f)

    def kill(self):
        self.proc.kill()


def check(name, ok, detail=""):
    RESULTS.append((name, ok, detail))
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  -- " + detail))


def event(events, kind):
    return next((e for e in events if e.get("event") == kind), None)


def items(events, stage=None):
    return [e for e in events if e.get("event") == "item" and (stage is None or e.get("stage") == stage)]


def track(state, name):
    return next((t for t in state["tracks"] if t["name"] == name), None)


# ---------------------------------------------------------------- layout: what is already in the session

GRID = {"first": "01:00:00:00", "step_minutes": 30}


def test_layout_empty():
    r = Run("layout_empty", seconds=5)
    ev = r.helper("layout", GRID)
    r.stop()
    lay = event(ev, "layout")
    check("layout: empty session has no taken slots", lay is not None and lay["taken"] == [], str(ev))


def test_layout_taken():
    existing = [
        {"track": "BASE VIDEO", "start": "00:59:53:00", "end": "01:00:30:00", "name": "NORO3792H_Rogue"},
        {"track": "BASE VIDEO AUDIO", "start": "00:59:58:00", "end": "01:00:30:00", "name": "NORO3792H_Rogue.L"},
        {"track": "BASE VIDEO", "start": "01:59:53:00", "end": "02:00:30:00", "name": "NOFR3817H_Frontier"},
    ]
    r = Run("layout_taken", existing=existing, seconds=5)
    ev = r.helper("layout", GRID)
    r.stop()
    lay = event(ev, "layout") or {}
    check("layout: bases at 01:00 and 02:00 take slots 0 and 2", lay.get("taken") == [0, 2], str(lay))
    check("layout: clip names come back per slot", lay.get("clips", {}).get("2") == ["NOFR3817H_Frontier"], str(lay))


def test_layout_audio_only_and_samples():
    existing = [{"track": "BASE VIDEO AUDIO", "start": "01:29:58:00", "end": "01:30:30:00", "name": "x.L"}]
    r = Run("layout_samples", mode="samples", existing=existing, seconds=5)
    ev = r.helper("layout", GRID)
    r.stop()
    lay = event(ev, "layout") or {}
    check("layout: audio alone takes its slot, times given in samples", lay.get("taken") == [1], str(lay))


def test_layout_tag_playlist():
    existing = [{"track": "Base College Tag Audio", "playlist": "Base College Tag Audio.01",
                 "start": "02:30:23:00", "end": "02:30:30:00", "name": "Tennessee"}]
    r = Run("layout_tag", existing=existing, seconds=5)
    ev = r.helper("layout", GRID)
    r.stop()
    lay = event(ev, "layout") or {}
    check("layout: a tag on an alternate playlist takes its slot and marks the tag track used",
          lay.get("taken") == [3] and lay.get("tag_track_used") is True, str(lay))


def test_layout_markers_fallback():
    markers = [{"name": "", "start": "01:10:00:00"}, {"name": "Rogue - Comfortable :30", "start": "01:30:00:00"}]
    r = Run("layout_markers", mode="no_elements", markers=markers, seconds=5)
    ev = r.helper("layout", GRID)
    r.stop()
    lay = event(ev, "layout") or {}
    check("layout: without playlist reading, named markers count and unnamed ones don't",
          lay.get("taken") == [1] and lay.get("how") == "markers", str(lay))


def test_layout_no_protools():
    plan = os.path.join(WORK, "noserver.json")
    with open(plan, "w") as f:
        json.dump(GRID, f)
    env = dict(os.environ, NTP_PTSL_PORT=str(free_port()), BVF_LOG=os.path.join(WORK, "noserver.log"))
    p = subprocess.run([sys.executable, "-I", HELPER, "layout", plan], capture_output=True, text=True, env=env, timeout=60)
    ev = [json.loads(line) for line in p.stdout.splitlines() if line.startswith("{")]
    check("layout: no Pro Tools gives a fatal, not an empty layout", event(ev, "fatal") is not None and event(ev, "layout") is None, str(ev))


# ---------------------------------------------------------------- finish: audio, trim, markers

def finish_plan(r, items_):
    return {"session_dir": os.path.join(r.dir, "TEST"), "track": "BASE VIDEO AUDIO", "marker_ruler": "SPOT",
            "expected_sessions": ["TEST"], "items": items_}


def base_item(r, ident, name, mark, trim=True):
    h, m = int(mark[:2]), int(mark[3:5])
    total = h * 60 + m
    before = total - 1
    start = "%02d:%02d:53:00" % (before // 60, before % 60)
    pop = "%02d:%02d:58:00" % (before // 60, before % 60)
    return {"id": ident, "file": r.asset(name), "start_tc": start, "trim_tc": pop, "mark": mark,
            "marker_name": "Spot " + ident, "do_audio": True, "do_trim": trim, "trim_audio": True, "do_marker": True}


def test_finish_normal():
    r = Run("finish_normal", seconds=8)
    ev = r.helper("finish", finish_plan(r, [base_item(r, "A", "NOAR0363H_Armada.mov", "01:00:00:00"),
                                            base_item(r, "B", "NOFR3817H_Frontier.mov", "01:30:00:00")]))
    st = r.stop()
    oks = [(e["id"], e["stage"]) for e in items(ev) if e["ok"]]
    check("finish: audio, trim and marker for both", len(oks) == 6 and not event(ev, "fatal"), str(ev))
    audio = track(st, "BASE VIDEO AUDIO")
    starts = sorted(e["start"] for p in (audio or {}).get("playlists", []) for e in p["elements"])
    check("finish: audio trimmed to start at the 2-pop", starts == ["00:59:58:00", "01:29:58:00"], str(starts))
    check("finish: two markers added", len(st["markers"]) == 2, str(st["markers"]))


def test_finish_shuffle_restored():
    r = Run("finish_shuffle", mode="shuffle", seconds=6)
    r.helper("finish", finish_plan(r, [base_item(r, "A", "NOAR0363H_Armada.mov", "01:00:00:00")]))
    st = r.stop()
    check("finish: Shuffle is put back after trimming", st["mode"] == "EMO_Shuffle" and ("SetEditMode", "EMO_Slip") in [tuple(x) for x in st["log"]], str(st["log"]))


def test_finish_wrong_selection_refused():
    r = Run("finish_wrongsel", mode="wrong_sel", seconds=6)
    ev = r.helper("finish", finish_plan(r, [base_item(r, "A", "NOAR0363H_Armada.mov", "01:00:00:00")]))
    st = r.stop()
    trim = [e for e in items(ev, "trim")]
    check("finish: trim refused when Pro Tools selects other tracks too",
          trim and not trim[0]["ok"] and not any(x[0] == "Clear" for x in st["log"]), str(trim))


# ---------------------------------------------------------------- college tags and playlists

def tags_base(r):
    return {"session_dir": os.path.join(r.dir, "TEST"), "expected_sessions": ["TEST"],
            "track": "Base College Tag Audio", "after": ["BASE VIDEO AUDIO"]}


def tag(r, ident, name, tc, end):
    return {"id": ident, "file": r.asset(name), "tag_tc": tc, "tag_end_tc": end}


def run_layers(r, layers, wait=3):
    """What the app's placeTags does (minus the Control+\\ keystroke, which the stand-in fakes)."""
    name = lambda k: "Base College Tag Audio" if k == 0 else "Base College Tag Audio.%02d" % k  # noqa
    top = len(layers) - 1
    first = dict(tags_base(r), step="first", items=layers[top])
    if top > 0:
        first["rename_to"] = name(top)
    all_ev = r.helper("tags", first)
    tid = event(all_ev, "done")["track_id"]
    for k in range(top - 1, -1, -1):
        ev = r.helper("tags", dict(tags_base(r), step="select", name=name(k + 1)))
        all_ev += ev
        made = event(ev, "done") is not None
        if made:
            ev = r.helper("tags", dict(tags_base(r), step="next", track_id=tid, old_name=name(k + 1), name=name(k),
                                       items=layers[k], wait_seconds=wait))
            all_ev += ev
            made = event(ev, "done") is not None
        if not made:
            all_ev += r.helper("tags", dict(tags_base(r), step="recover", track_id=tid, old_name=name(k + 1),
                                            clear_if_same=layers[k + 1], clear_if_new=layers[k] if k > 0 else [],
                                            items=layers[0]))
            break
    return all_ev


def three_layers(r):
    return [
        [tag(r, "A-TN", "NIHQ3943320_Tennessee_07.mov", "01:00:23:00", "01:00:30:00"),
         tag(r, "B-TN", "NIHQ3943320_Tennessee_07.mov", "01:30:23:00", "01:30:30:00")],
        [tag(r, "A-GA", "NIHQ353551_Georgia_07.mov", "01:00:23:00", "01:00:30:00")],
        [tag(r, "A-AL", "NIHQ353602_Alabama_05.mov", "01:00:25:00", "01:00:30:00")],
    ]


def test_tags_playlists():
    r = Run("tags_playlists", seconds=20)
    ev = run_layers(r, three_layers(r))
    st = r.stop()
    t = track(st, "Base College Tag Audio")
    pls = {p["name"]: sorted(e["clip"].split("_")[1] + "@" + e["start"] for e in p["elements"]) for p in (t or {}).get("playlists", [])}
    check("tags: first schools end on the main playlist, which is the one showing",
          t is not None and [p for p in t["playlists"] if p["active"]][0]["name"] == "Base College Tag Audio", str(pls))
    check("tags: second and third schools on .01 and .02",
          pls.get("Base College Tag Audio.01") == ["Georgia@01:00:23:00"] and pls.get("Base College Tag Audio.02") == ["Alabama@01:00:25:00"], str(pls))
    check("tags: every tag reported placed", len([e for e in items(ev) if e["ok"]]) == 4, str(items(ev)))


def test_tags_no_playlist_recovers():
    r = Run("tags_recover", mode="no_new_playlist", seconds=20)
    ev = run_layers(r, three_layers(r), wait=2)
    st = r.stop()
    t = track(st, "Base College Tag Audio")
    main = [p for p in (t or {}).get("playlists", []) if p["active"]]
    clips = sorted(e["clip"].split("_")[1] + "@" + e["start"] for e in main[0]["elements"]) if main else []
    check("tags: with no new playlist, the track is named back and holds just the first schools",
          clips == ["Tennessee@01:00:23:00", "Tennessee@01:30:23:00"], str(clips))
    check("tags: the school that was taken off again is reported", any(e["id"] == "A-AL" and not e["ok"] for e in items(ev)), str(items(ev)))


# ---------------------------------------------------------------- plan: 2-pop and placement (needs ffmpeg)

def make_base_movie(path):
    """A small base like the real ones: slate frames 0-119, a one-frame 1 kHz pop at 120, black to 167,
    picture from 168, 23.976 fps, 16-bit stereo."""
    ff = shutil.which("ffmpeg")
    fps = "24000/1001"
    pop = "sin(2*PI*1000*t)*0.5*between(t\\,120*1001/24000\\,121*1001/24000-0.0001)"
    cmd = [ff, "-v", "error", "-y",
           "-f", "lavfi", "-i", "testsrc=size=320x180:rate=%s:duration=5.005" % fps,
           "-f", "lavfi", "-i", "color=black:size=320x180:rate=%s:duration=2.002" % fps,
           "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=%s:duration=6" % fps,
           "-f", "lavfi", "-i", "aevalsrc=%s|%s:s=48000:d=13.013" % (pop, pop),
           "-filter_complex", "[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]",
           "-map", "[v]", "-map", "3:a", "-c:v", "prores_ks", "-profile:v", "0", "-c:a", "pcm_s16le", path]
    subprocess.run(cmd, check=True)


def test_plan_picture_on_mark():
    if not shutil.which("ffmpeg"):
        check("plan: (skipped, no ffmpeg)", True)
        return
    r = Run("plan", seconds=8)
    base = os.path.join(r.dir, "TEST", "Assets", "NOTEST001H_base.mov")
    make_base_movie(base)
    tag07 = os.path.join(r.dir, "TEST", "Assets", "NIHQ0000007_Test_07.mov")
    subprocess.run([shutil.which("ffmpeg"), "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24000/1001:duration=7.007",
                    "-f", "lavfi", "-i", "sine=f=440:sample_rate=48000:d=7.007", "-c:v", "prores_ks", "-c:a", "pcm_s16le", "-ac", "2", tag07], check=True)
    ev = r.helper("plan", {"items": [{"id": "A", "file": base, "mark": "01:00:00:00", "spot_seconds": 30,
                                      "tags": [{"tag_id": "t", "file": tag07}]}]})
    r.stop()
    p = event(ev, "plan") or {}
    check("plan: clip starts 7 s before the mark, 2-pop 2 s before", p.get("start_tc") == "00:59:53:00" and p.get("trim_tc") == "00:59:58:00", str(p))
    t = (p.get("tags") or [{}])[0]
    check("plan: a 7 s tag on a :30 starts 23 s after picture start", t.get("tag_tc") == "01:00:23:00" and t.get("tag_end_tc") == "01:00:30:00", str(t))


# ---------------------------------------------------------------- catalog: the Vault Browser's file list (step 2)

ASSETS = "02_TM ASSETS_ New"
ROGUE = ASSETS + "/01_TV/Rogue/2026"
TAGS = ASSETS + "/01_TV/NCAA COLLEGE TAGS 7s 5s/Base Video/University of Tennessee"


def make_vault(name, rows, age_days=1.0, live=None):
    """A small vault like the real one: <vault>/_VaultApp/catalog/catalog.db listing `rows` (paths relative
    to the vault), plus real folders and files from `live` ({folder: [names]}) for the live re-listing.
    The vault's name has a space and a '#' so the catalog's file: URI must be escaped properly."""
    import sqlite3
    vault = os.path.join(WORK, name, "Nissan Retail #1")
    os.makedirs(os.path.join(vault, "_VaultApp", "catalog"))
    db = os.path.join(vault, "_VaultApp", "catalog", "catalog.db")
    con = sqlite3.connect(db)
    con.execute("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
    con.execute("CREATE TABLE files(id TEXT PRIMARY KEY, relpath TEXT NOT NULL UNIQUE, name TEXT NOT NULL, "
                "ext TEXT NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL, root TEXT NOT NULL, "
                "kind TEXT NOT NULL, excluded_reason TEXT)")
    con.execute("INSERT INTO meta VALUES('scanned_at', ?)", (str(time.time() - age_days * 86400),))
    for i, rel in enumerate(rows):
        n = rel.rsplit("/", 1)[-1]
        con.execute("INSERT INTO files VALUES(?,?,?,?,0,0,'tm','video',NULL)", ("id%d" % i, rel, n, os.path.splitext(n)[1]))
    con.commit()
    con.close()
    with open(os.path.join(vault, "_VaultApp", "catalog", "catalog.json"), "w") as f:
        json.dump({"scanned_at": time.time(), "by": "Test Editor"}, f)
    for folder, names in (live or {}).items():
        os.makedirs(os.path.join(vault, folder), exist_ok=True)
        for n in names:
            with open(os.path.join(vault, folder, n), "wb") as f:
                f.write(b"\0")
    return vault, db


def run_catalog(name, plan):
    d = os.path.join(WORK, name)
    os.makedirs(d, exist_ok=True)
    plan = dict(plan, out=os.path.join(d, "files.json"))
    path = os.path.join(d, "plan-catalog.json")
    with open(path, "w") as f:
        json.dump(plan, f)
    env = dict(os.environ, BVF_LOG=os.path.join(d, "helper.log"))
    p = subprocess.run([sys.executable, "-I", HELPER, "catalog", path], capture_output=True, text=True, env=env, timeout=60)
    ev = event([json.loads(line) for line in p.stdout.splitlines() if line.startswith("{")], "catalog") or {}
    files = []
    if ev.get("ok"):
        with open(plan["out"]) as f:
            files = json.load(f)["files"]
    return ev, files


def test_catalog_lists_and_rechecks_live():
    rows = [ROGUE + "/NORO3792H_Nissan_RogueMY26_Comfortable_R2_TM_16x9_BroadcastMix_23-07sec.mov",
            ROGUE + "/NORO3792H_Nissan_RogueMY26_Comfortable_R2_TM_16x9_BroadcastMix_23-07sec.wav",  # not a video
            ROGUE + "/._NORO3792H_Nissan_RogueMY26_Comfortable_R2.mov",                            # hidden
            ROGUE + "/NORO3793H_Nissan_RogueMY26_Removed_TM_16x9_BroadcastMix_23-07sec.mov",      # deleted since
            ASSETS + "/01_TV/Frontier/2026/NOFR3817H_Nissan_FrontierMY26_GetThere_R1_TM_23-07sec.mov",
            ASSETS + "/01_TV/Gone/2025/NOGN0001H_gone_23-07sec.mov",          # folder removed since the scan
            ASSETS + "/01_TV/Edit.fcpbundle/Media/NOFR3817H_inside_a_package.mov",
            ASSETS + "/01_TV/.hidden/NOFR3817H_hidden_folder.mov",
            TAGS + "/NIHQ3943320_Tennessee_07.mov",
            "01_Monthly Incentive Tagging/NORO3792H_not_in_the_assets_folder.mov",
            ASSETS + "2/NORO3792H_next_door.mov",                               # "...New2/" sorts just after
            ASSETS + " /NORO3792H_space.mov"]                                   # "...New /" sorts just before
    live = {ROGUE: ["NORO3792H_Nissan_RogueMY26_Comfortable_R2_TM_16x9_BroadcastMix_23-07sec.mov",
                    "NORO3792H_Nissan_RogueMY26_Comfortable_R3_TM_16x9_BroadcastMix_23-07sec.mov",  # new since
                    "._NORO3792H_R3.mov", "notes.txt"],
            TAGS: ["NIHQ3943320_Tennessee_07.mov"]}
    vault, db = make_vault("catalog_live", rows, live=live)
    before = sorted(os.listdir(os.path.dirname(db)))
    mtime = os.path.getmtime(db)
    ev, files = run_catalog("catalog_live", {"root": os.path.join(vault, ASSETS),
                                             "codes": ["NORO3792H", "NOGN0001H", "NIHQ3943320", "NOXX9999H"]})
    rel = sorted(os.path.relpath(f, vault) for f in files)
    want = sorted([ROGUE + "/NORO3792H_Nissan_RogueMY26_Comfortable_R2_TM_16x9_BroadcastMix_23-07sec.mov",
                   ROGUE + "/NORO3792H_Nissan_RogueMY26_Comfortable_R3_TM_16x9_BroadcastMix_23-07sec.mov",
                   ASSETS + "/01_TV/Frontier/2026/NOFR3817H_Nissan_FrontierMY26_GetThere_R1_TM_23-07sec.mov",
                   TAGS + "/NIHQ3943320_Tennessee_07.mov"])
    check("catalog: found the catalog above the assets folder", ev.get("ok") is True, str(ev))
    check("catalog: videos only, nothing hidden, packaged or outside the folder; live folders re-listed",
          rel == want, "\n   got  %s\n   want %s" % (rel, want))
    check("catalog: 2 folders re-listed, 1 gone, missing code reported, who scanned it",
          ev.get("folders") == 2 and ev.get("gone") == 1 and ev.get("missing") == ["NOGN0001H", "NOXX9999H"]
          and ev.get("by") == "Test Editor", str(ev))
    check("catalog: the catalog file is untouched (no journal or lock next to it)",
          sorted(os.listdir(os.path.dirname(db))) == before and os.path.getmtime(db) == mtime,
          str(os.listdir(os.path.dirname(db))))


def test_catalog_not_used():
    rows = [ROGUE + "/NORO3792H_x_23-07sec.mov"]
    vault, db = make_vault("catalog_old", rows, age_days=10)
    ev, _ = run_catalog("catalog_old", {"root": os.path.join(vault, ASSETS), "codes": ["NORO3792H"]})
    check("catalog: a 10-day-old catalog is not used", ev.get("ok") is False and "days old" in ev.get("reason", ""), str(ev))
    bare = os.path.join(WORK, "catalog_none", ASSETS)
    os.makedirs(bare)
    ev, _ = run_catalog("catalog_none", {"root": bare, "codes": []})
    check("catalog: no catalog -> not used", ev.get("ok") is False and "no Vault catalog" in ev.get("reason", ""), str(ev))
    vault, db = make_vault("catalog_elsewhere", rows)
    ev, _ = run_catalog("catalog_elsewhere", {"root": bare, "codes": [], "db": db})
    check("catalog: assets folder outside the catalog's vault -> not used",
          ev.get("ok") is False and "not inside" in ev.get("reason", ""), str(ev))
    vault, db = make_vault("catalog_broken", [])
    with open(db, "wb") as f:
        f.write(b"this is not a database")
    ev, _ = run_catalog("catalog_broken", {"root": os.path.join(vault, ASSETS), "codes": []})
    check("catalog: unreadable catalog -> not used", ev.get("ok") is False and "can't be read" in ev.get("reason", ""), str(ev))
    vault, db = make_vault("catalog_empty", ["01_Monthly Incentive Tagging/x.mov"])
    ev, _ = run_catalog("catalog_empty", {"root": os.path.join(vault, ASSETS), "codes": []})
    check("catalog: no videos in the assets folder -> not used", ev.get("ok") is False and "no videos" in ev.get("reason", ""), str(ev))


TESTS = [v for k, v in sorted(globals().items()) if k.startswith("test_")]

if __name__ == "__main__":
    want = sys.argv[1:]
    for fn in TESTS:
        if want and not any(w in fn.__name__ for w in want):
            continue
        try:
            fn()
        except Exception as e:  # a crash is a failure, not the end of the run
            check(fn.__name__, False, "crashed: %r" % (e,))
    failed = [r for r in RESULTS if not r[1]]
    print("\n%d passed, %d failed. Logs and states: %s" % (len(RESULTS) - len(failed), len(failed), WORK))
    sys.exit(1 if failed else 0)
