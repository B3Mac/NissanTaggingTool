#!/usr/bin/env python3
"""Stand-in for Pro Tools' scripting service (PTSL), for testing ptsl_helper.py without Pro Tools.

Every request body is checked strictly against the real PTSL message definitions (from the py-ptsl
package), so a misspelt field or enum name fails here the way it would in Pro Tools. It keeps a small
session in memory (tracks, playlists, clips on the timeline, markers, selection, edit mode) and writes
it to MOCK_OUT as JSON when it stops, so a test can check what the helper did.

  pip install py-ptsl grpcio
  MOCK_PORT=31499 MOCK_SECONDS=10 MOCK_OUT=/tmp/out.json python3 tests/mock_pt.py

Environment:
  MOCK_PORT      port to listen on (default 31499; the helper reads NTP_PTSL_PORT)
  MOCK_SECONDS   stop after this many seconds (default 10)
  MOCK_OUT       where to write the final session state
  MOCK_MODE      comma-separated behaviours:
                   shuffle          edit mode starts in Shuffle
                   wrong_sel        SelectTracksByName also selects "VO RECORD"
                   no_elements      GetTrackPlaylists/GetPlaylistElements are not supported
                   samples          playlist element times come back in samples
                   no_new_playlist  selecting the tag track does NOT make a new playlist
  MOCK_START     session start timecode (default 00:59:52:00)
  MOCK_EXISTING  JSON list of clips already in the session:
                   [{"track": "BASE VIDEO", "start": "01:00:00:00", "end": "01:00:30:00",
                     "name": "NORO3792H_x", "playlist": "optional playlist name"}]
                 A track named here that doesn't exist is made (video if its name has VIDEO
                 and not AUDIO, else stereo audio).
  MOCK_MARKERS   JSON list of markers already in the session: [{"name": "", "start": "01:00:00:00"}]

Pro Tools' Control+\\ (New Playlist) can't be pressed here, so selecting only a track whose name
starts with "Base College Tag Audio" makes a new playlist on it 0.8 s later, named "<name>.auto".
"""
import json
import os
import sys
import threading
import time
from concurrent import futures

import grpc
from google.protobuf import json_format
from ptsl import PTSL_pb2 as pt
from ptsl import PTSL_pb2_grpc as ptg

MODE = set(m for m in os.environ.get("MOCK_MODE", "").split(",") if m)
FPS = 24  # 23.976 session
TAG_TRACK = "Base College Tag Audio"


def tc_frames(tc):
    tc = tc.split(".")[0].replace(";", ":")
    h, m, s, f = (int(x) for x in tc.split(":"))
    return ((h * 60 + m) * 60 + s) * FPS + f


def tc_string(frames, subframes=True):
    s = "%02d:%02d:%02d:%02d" % (frames // (FPS * 3600), frames // (FPS * 60) % 60, frames // FPS % 60, frames % FPS)
    return s + ".00" if subframes else s  # real Pro Tools adds subframes


class Session:
    def __init__(self):
        self.lock = threading.RLock()
        self.n = 0
        self.start = tc_frames(os.environ.get("MOCK_START", "00:59:52:00"))
        self.tracks = []
        for name, kind in (("BASE VIDEO", "TT_Video"), ("VO RECORD", "TT_Audio"), ("BASE AUDIO", "TT_Audio")):
            self.add_track(name, kind)
        self.clips = {}         # clip id -> {"name", "type", "file", "frames"}
        self.markers = []
        self.selected = []
        self.selection = None   # (in, out) frames
        self.mode = "EMO_Shuffle" if "shuffle" in MODE else "EMO_Slip"
        self.options = {"link_timeline_and_edit_selection": False, "link_track_and_edit_selection": True,
                        "tab_to_transients": False}
        self.log = []           # (command, short description) of every change
        for c in json.loads(os.environ.get("MOCK_EXISTING", "[]")):
            t = self.track(c["track"]) or self.add_track(
                c["track"], "TT_Video" if "VIDEO" in c["track"].upper() and "AUDIO" not in c["track"].upper() else "TT_Audio")
            if c.get("playlist") and c["playlist"] != t["name"]:
                pl = next((p for p in t["playlists"] if p["name"] == c["playlist"]), None)
                if pl is None:
                    pl = {"name": c["playlist"], "elements": []}
                    t["playlists"].append(pl)
            else:
                pl = t["playlists"][t["active"]]
            cid = self.new_clip(c.get("name", "existing"), "ClipType_Video" if t["type"] == "TT_Video" else "ClipType_Audio", "")
            pl["elements"].append({"a": tc_frames(c["start"]), "b": tc_frames(c["end"]), "clip": cid})
        for m in json.loads(os.environ.get("MOCK_MARKERS", "[]")):
            self.markers.append({"number": len(self.markers) + 1, "name": m.get("name", ""),
                                 "start_time": tc_string(tc_frames(m["start"])), "location": "MLC_MainRuler"})

    def add_track(self, name, kind):
        self.n += 1
        t = {"id": "{00000000-2a000000-%08x-00000000}" % self.n, "name": name, "type": kind,
             "playlists": [{"name": name, "elements": []}], "active": 0}
        self.tracks.append(t)
        return t

    def track(self, name):
        return next((t for t in self.tracks if t["name"] == name), None)

    def new_clip(self, name, kind, path, frames=0):
        self.n += 1
        cid = "clip-%d" % self.n
        self.clips[cid] = {"name": name, "type": kind, "file": path, "frames": frames}
        return cid

    def playlist_names(self):
        return [p["name"] for t in self.tracks for p in t["playlists"]]

    def rename(self, t, new):
        t["playlists"][t["active"]]["name"] = new
        t["name"] = new

    def state(self):
        return {
            "tracks": [{"name": t["name"], "type": t["type"], "id": t["id"],
                        "playlists": [{"name": p["name"], "active": i == t["active"],
                                       "elements": [{"start": tc_string(e["a"], False), "end": tc_string(e["b"], False),
                                                     "clip": self.clips[e["clip"]]["name"]} for e in p["elements"]]}
                                      for i, p in enumerate(t["playlists"])]} for t in self.tracks],
            "markers": self.markers, "mode": self.mode, "options": self.options, "log": self.log,
        }


S = Session()


def body_of(cmd_name, text, ok_empty=True):
    """Parses the request body strictly against the real PTSL definition."""
    cls = getattr(pt, cmd_name + "RequestBody", None)
    if not text:
        return cls() if cls else None
    if cls is None:
        raise ValueError("%s takes no request body" % cmd_name)
    msg = cls()
    json_format.Parse(text, msg, ignore_unknown_fields=False)
    return msg


def clip_frames(path):
    """Length of a file in frames: real .mov files are read with the helper's own reader."""
    try:
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
        import ptsl_helper
        info = ptsl_helper.analyze_movie(path)
        if info.get("frames") and info.get("nominal"):
            return int(info["frames"] * FPS / info["nominal"])
    except Exception:
        pass
    name = os.path.basename(path)
    return 7 * FPS if "_07" in name else 5 * FPS if "_05" in name else 37 * FPS


def handle(cmd_name, b):
    s = S
    if cmd_name == "RegisterConnection":
        return {"session_id": "mock-session"}
    if cmd_name == "GetPTSLVersion":
        return {"version": 2026, "version_minor": 3, "version_revision": 0}
    if cmd_name == "GetSessionName":
        return {"session_name": "TEST"}
    if cmd_name == "GetSessionTimeCodeRate":
        return {"current_setting": "STCR_Fps23976"}
    if cmd_name == "GetSessionStartTime":
        return {"session_start_time": tc_string(s.start)}
    if cmd_name == "GetSessionSampleRate":
        return {"sample_rate": "SR_48000"}
    if cmd_name == "GetTrackList":
        return {"track_list": [{"name": t["name"], "type": t["type"], "id": t["id"],
                                "track_attributes": {"is_selected": "SetExplicitly" if t["name"] in s.selected else "None"}}
                               for t in s.tracks]}
    if cmd_name == "CreateNewTracks":
        if b.track_type != pt.TT_Audio or b.track_format != pt.TF_Stereo:
            raise RuntimeError("mock: only stereo audio tracks expected")
        t = s.add_track(b.track_name, "TT_Audio")
        s.tracks.remove(t)
        names = [x["name"] for x in s.tracks]
        at = names.index(b.insertion_point_track_name) + 1 if b.insertion_point_track_name in names else len(s.tracks)
        s.tracks.insert(at, t)
        s.log.append(("CreateNewTracks", b.track_name))
        return {"created_track_names": [b.track_name]}
    if cmd_name == "RenameTargetTrack":
        if b.new_name in s.playlist_names():
            raise RuntimeError("name already in use: " + b.new_name)
        t = next((x for x in s.tracks if (b.track_id and x["id"] == b.track_id) or (not b.track_id and x["name"] == b.current_name)), None)
        if t is None or (b.current_name and t["name"] != b.current_name):
            raise RuntimeError("no such track")
        s.log.append(("RenameTargetTrack", "%s -> %s" % (t["name"], b.new_name)))
        s.rename(t, b.new_name)
        return {}
    if cmd_name == "ImportAudioToClipList":
        ids = []
        for path in b.file_list:
            if not os.path.isfile(path):
                return {"failure_list": [{"file_path": path, "failure_message": "file not found"}]}
            frames = clip_frames(path)
            base = os.path.splitext(os.path.basename(path))[0]
            ids += [s.new_clip(base + ".L", "ClipType_Audio", path, frames), s.new_clip(base + ".R", "ClipType_Audio", path, frames)]
        return {"file_list": [{"destination_file_list": [{"clip_id_list": ids}]}]}
    if cmd_name == "SpotClipsByID":
        loc = b.dst_location_data
        if not loc.location.location:
            raise RuntimeError("Invalid location data (Pro Tools refuses the location_value form)")
        t = s.track(b.dst_track_name)
        if t is None:
            raise RuntimeError("no track named " + b.dst_track_name)
        a = tc_frames(loc.location.location)
        frames = max(s.clips[c]["frames"] for c in b.src_clips if c in s.clips)
        pl = t["playlists"][t["active"]]
        pl["elements"] = [e for e in pl["elements"] if e["b"] <= a or e["a"] >= a + frames]  # overwrites
        pl["elements"].append({"a": a, "b": a + frames, "clip": b.src_clips[0]})
        s.log.append(("SpotClipsByID", "%s @ %s on %s" % (s.clips[b.src_clips[0]]["name"], loc.location.location, pl["name"])))
        return {}
    if cmd_name == "SelectTracksByName":
        s.selected = list(b.track_names) + (["VO RECORD"] if "wrong_sel" in MODE else [])
        if len(b.track_names) == 1 and b.track_names[0].startswith(TAG_TRACK) and "no_new_playlist" not in MODE:
            def new_playlist(name=b.track_names[0]):
                with s.lock:
                    t = s.track(name)
                    if t:  # what Control+\ would do in Pro Tools
                        t["playlists"].append({"name": name + ".auto", "elements": []})
                        t["active"] = len(t["playlists"]) - 1
                        t["name"] = name + ".auto"
                        s.log.append(("NewPlaylist", t["name"]))
            threading.Timer(0.8, new_playlist).start()
        return {}
    if cmd_name == "SetTimelineSelection":
        s.selection = (tc_frames(b.in_time), tc_frames(b.out_time))
        return {}
    if cmd_name in ("GetEditSelection", "GetTimelineSelection"):
        if not s.selection:
            return {}
        return {"in_time": tc_string(s.selection[0]), "out_time": tc_string(s.selection[1])}
    if cmd_name == "Clear":
        a, z = s.selection
        for name in s.selected:
            t = s.track(name)
            pl = t["playlists"][t["active"]]
            kept = []
            for e in pl["elements"]:
                if e["b"] <= a or e["a"] >= z:
                    kept.append(e)
                else:
                    if e["a"] < a:
                        kept.append(dict(e, b=a))
                    if e["b"] > z:
                        kept.append(dict(e, a=z))
            pl["elements"] = kept
        s.log.append(("Clear", "%s %s-%s" % (",".join(s.selected), tc_string(a, False), tc_string(z, False))))
        return {}
    if cmd_name == "GetEditMode":
        return {"current_setting": s.mode}
    if cmd_name == "SetEditMode":
        s.mode = pt.EditMode.Name(b.edit_mode)
        s.log.append(("SetEditMode", s.mode))
        return {}
    if cmd_name == "GetEditModeOptions":
        return {"edit_mode_options": s.options}
    if cmd_name == "SetEditModeOptions":
        s.options = json.loads(json_format.MessageToJson(b.edit_mode_options, preserving_proto_field_name=True))
        return {}
    if cmd_name == "GetMemoryLocations":
        return {"memory_locations": s.markers}
    if cmd_name == "CreateMemoryLocation":
        if b.location != pt.MLC_MainRuler and not b.track_name:
            raise RuntimeError("marker ruler needs a track name")
        s.markers.append({"number": b.number or len(s.markers) + 1, "name": b.name, "start_time": tc_string(tc_frames(b.start_time)),
                          "location": pt.MarkerLocation.Name(b.location), "track_name": b.track_name})
        s.log.append(("CreateMemoryLocation", "%s @ %s" % (b.name, b.start_time)))
        return {}
    if cmd_name == "GetClipList":
        return {"clips": [{"clip_id": k, "clip_full_name": v["name"], "clip_root_name": v["name"], "clip_type": v["type"]}
                          for k, v in s.clips.items()]}
    if cmd_name == "GetTrackPlaylists":
        if "no_elements" in MODE:
            raise RuntimeError("Command not supported")
        t = s.track(b.track_name) or next((x for x in s.tracks if x["id"] == b.track_id), None)
        if t is None:
            raise RuntimeError("no such track")
        return {"playlists": [{"playlist_id": "pl-%s-%d" % (t["id"], i), "playlist_name": p["name"], "is_target": i == t["active"],
                               "playlist_type": "PType_Main" if i == 0 else "PType_Alternate"} for i, p in enumerate(t["playlists"])]}
    if cmd_name == "GetPlaylistElements":
        if "no_elements" in MODE:
            raise RuntimeError("Command not supported")
        pl = next((p for t in s.tracks for p in t["playlists"] if p["name"] == b.playlist_name), None)
        if pl is None:
            raise RuntimeError("no playlist named " + b.playlist_name)

        def where(f):
            if "samples" in MODE:
                return {"location": str((f - s.start) * 48000 // FPS), "time_type": "TLType_Samples"}
            return {"location": tc_string(f), "time_type": "TLType_TimeCode"}
        return {"elements_list": [{"element_location": where(e["a"]), "start_time": where(e["a"]), "end_time": where(e["b"]),
                                   "channel_clips": [{"clip_id": e["clip"], "is_null": False}]}
                                  for e in sorted(pl["elements"], key=lambda e: e["a"])]}
    raise RuntimeError("mock: %s is not implemented" % cmd_name)


class Servicer(ptg.PTSLServicer):
    def SendGrpcRequest(self, request, context):
        h = request.header
        name = pt.CommandId.Name(h.command).replace("CId_", "")
        out = pt.Response()
        out.header.task_id = "mock"
        out.header.command = h.command
        try:
            with S.lock:
                b = body_of(name, request.request_body_json)
                reply = handle(name, b)
            out.header.status = pt.Completed
            out.response_body_json = json.dumps(reply)
        except Exception as e:  # anything wrong comes back the way Pro Tools reports failures
            out.header.status = pt.Failed
            out.response_error_json = json.dumps({"errors": [{"command_error_type": "PT_UnknownError",
                                                                     "command_error_message": str(e), "is_critical": True}]})
        return out


def main():
    port = int(os.environ.get("MOCK_PORT", "31499"))
    server = grpc.server(futures.ThreadPoolExecutor(max_workers=4))
    ptg.add_PTSLServicer_to_server(Servicer(), server)
    server.add_insecure_port("127.0.0.1:%d" % port)
    server.start()
    time.sleep(float(os.environ.get("MOCK_SECONDS", "10")))
    server.stop(0)
    if os.environ.get("MOCK_OUT"):
        with open(os.environ["MOCK_OUT"], "w") as f:
            json.dump(S.state(), f, indent=1)


if __name__ == "__main__":
    main()
