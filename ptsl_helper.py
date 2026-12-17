#!/usr/bin/env python3
# Nissan Tagging Prep - Pro Tools scripting helper.
#
# Talks to Pro Tools' own scripting service (PTSL) on THIS Mac only (127.0.0.1:31416).
# Nothing leaves the machine. Python 3 standard library only (works with the python3
# that ships with Apple's Command Line Tools), so there is nothing to install.
#
# What it does for the app:
#   probe             - read-only check: PTSL version, open session, track names.
#   plan plan.json    - reads each base video (read-only) to find its 2-pop and where picture
#                       starts, and works out where it goes so picture lands on its mark.
#   finish plan.json  - after the videos are imported:
#                        1. audio: make the stereo track (BASE VIDEO AUDIO) if missing, import the
#                           video's audio into the Clip List, and spot it where the video is
#                           (if Pro Tools won't take audio straight from the video, the audio is
#                            first written to a WAV in the session's Audio Files folder with
#                            macOS's own afconvert, and that WAV is imported instead)
#                        2. trim: clear the slate before the 2-pop on the video and audio tracks
#                        3. marker: add a named marker where picture starts
#   catalog plan.json - step 2: the assets folder's video files from the Vault Browser's shared
#                       catalog (read-only), with the folders that hold the scripts' codes re-listed
#                       live. Never touches Pro Tools.
#
# Output: one JSON object per line on stdout (events for the app). Details go to the log file.

import array
import json
import math
import os
import pathlib
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import time

PORT = int(os.environ.get("NTP_PTSL_PORT", "31416"))  # tests point this at the stand-in server
COMPANY = "MixedbyBrendan"
APP_NAME = "Nissan Tagging Prep"

# PTSL command ids
CMD = {
    "GetTrackList": 3,
    "RenameTargetTrack": 8,
    "HostReadyCheck": 13,
    "Clear": 23,
    "GetSessionTimeCodeRate": 38,
    "GetSessionName": 42,
    "GetSessionPath": 43,
    "GetSessionStartTime": 44,
    "GetPTSLVersion": 55,
    "GetMemoryLocations": 69,
    "RegisterConnection": 70,
    "CreateMemoryLocation": 71,
    "CreateNewTracks": 72,
    "SelectTracksByName": 73,
    "GetEditMode": 74,
    "SetEditMode": 75,
    "GetEditModeOptions": 79,
    "SetEditModeOptions": 80,
    "SetTimelineSelection": 81,
    "GetTimelineSelection": 82,
    "ImportVideo": 83,
    "ImportAudioToClipList": 123,
    "SpotClipsByID": 124,
    "GetClipList": 125,
    "GetSessionSampleRate": 35,
    "GetTrackPlaylists": 154,
    "GetPlaylistElements": 158,
    "GetEditSelection": 131,
}
STATUS = {0: "Queued", 1: "Pending", 2: "InProgress", 3: "Completed", 4: "Failed",
          5: "WaitingForUserInput", 6: "CompletedWithBadResponse", 7: "FailedWithBadErrorResponse"}

VIDEO_TRACK_TYPES = ("VideoTrack", "TT_Video", "TType_Video", 5)
AFCONVERT = os.environ.get("BVF_AFCONVERT", "/usr/bin/afconvert")


class PTSLError(Exception):
    pass


# ---------------------------------------------------------------- output

_log_file = None


def log(text):
    if _log_file is not None:
        try:
            _log_file.write(time.strftime("[%H:%M:%S] ") + text + "\n")
            _log_file.flush()
        except Exception:
            pass


def emit(event, **fields):
    fields["event"] = event
    sys.stdout.write(json.dumps(fields) + "\n")
    sys.stdout.flush()
    log("EVENT " + json.dumps(fields))


# ---------------------------------------------------------------- protobuf (just what PTSL's envelope needs)

def _varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def _pb_bytes(field, data):
    return _varint((field << 3) | 2) + _varint(len(data)) + data


def _pb_int(field, n):
    return _varint((field << 3) | 0) + _varint(n)


def _pb_parse(data):
    """Returns {field_number: value}; value is int (varint) or bytes (length-delimited)."""
    out = {}
    i = 0
    n = len(data)
    while i < n:
        key = 0
        shift = 0
        while True:
            b = data[i]
            i += 1
            key |= (b & 0x7F) << shift
            shift += 7
            if not b & 0x80:
                break
        field, wire = key >> 3, key & 7
        if wire == 0:
            val = 0
            shift = 0
            while True:
                b = data[i]
                i += 1
                val |= (b & 0x7F) << shift
                shift += 7
                if not b & 0x80:
                    break
            out[field] = val
        elif wire == 2:
            ln = 0
            shift = 0
            while True:
                b = data[i]
                i += 1
                ln |= (b & 0x7F) << shift
                shift += 7
                if not b & 0x80:
                    break
            out[field] = bytes(data[i:i + ln])
            i += ln
        elif wire == 1:
            i += 8
        elif wire == 5:
            i += 4
        else:
            raise PTSLError("Unreadable reply from Pro Tools (wire type %d)" % wire)
    return out


# ---------------------------------------------------------------- HTTP/2 + gRPC (one unary call at a time)

F_DATA, F_HEADERS, F_RST, F_SETTINGS, F_PING, F_GOAWAY, F_WINDOW, F_CONT = 0, 1, 3, 4, 6, 7, 8, 9


def _hpack_int(value, prefix_bits):
    limit = (1 << prefix_bits) - 1
    if value < limit:
        return bytes([value])
    out = bytearray([limit])
    value -= limit
    while value >= 128:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def _hpack_literal(name, value):
    n = name.encode("ascii")
    v = value.encode("utf-8")
    # "Literal header field without indexing, new name", no Huffman
    return b"\x00" + _hpack_int(len(n), 7) + n + _hpack_int(len(v), 7) + v


class Channel(object):
    def __init__(self, host, port, timeout):
        self.authority = "%s:%d" % (host, port)
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buf = b""
        self.next_stream = 1
        self.sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
        # SETTINGS: no server push, large stream window; then a large connection window
        self._frame(F_SETTINGS, 0, 0, struct.pack(">HI", 0x2, 0) + struct.pack(">HI", 0x4, 1 << 24))
        self._frame(F_WINDOW, 0, 0, struct.pack(">I", (1 << 24) - 65535))

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass

    def _frame(self, ftype, flags, stream, payload):
        head = struct.pack(">I", len(payload))[1:] + bytes([ftype, flags]) + struct.pack(">I", stream & 0x7FFFFFFF)
        self.sock.sendall(head + payload)

    def _read(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise PTSLError("Pro Tools closed the scripting connection")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _read_frame(self):
        head = self._read(9)
        length = struct.unpack(">I", b"\x00" + head[:3])[0]
        ftype, flags = head[3], head[4]
        stream = struct.unpack(">I", head[5:9])[0] & 0x7FFFFFFF
        return ftype, flags, stream, self._read(length)

    def unary(self, path, message, timeout):
        self.sock.settimeout(timeout)
        sid = self.next_stream
        self.next_stream += 2
        block = b"".join([
            _hpack_literal(":method", "POST"),
            _hpack_literal(":scheme", "http"),
            _hpack_literal(":path", path),
            _hpack_literal(":authority", self.authority),
            _hpack_literal("content-type", "application/grpc"),
            _hpack_literal("te", "trailers"),
            _hpack_literal("user-agent", "nissan-tagging-prep/1.0"),
        ])
        self._frame(F_HEADERS, 0x4, sid, block)  # END_HEADERS
        body = b"\x00" + struct.pack(">I", len(message)) + message
        pos = 0
        while True:
            chunk = body[pos:pos + 16384]
            pos += len(chunk)
            last = pos >= len(body)
            self._frame(F_DATA, 0x1 if last else 0, sid, chunk)  # END_STREAM on the last one
            if last:
                break

        data = b""
        ended = False
        while not ended:
            try:
                ftype, flags, stream, payload = self._read_frame()
            except socket.timeout:
                raise PTSLError("Pro Tools did not answer within %d seconds. It may be showing a dialog." % int(timeout))
            if ftype == F_SETTINGS:
                if not flags & 0x1:
                    self._frame(F_SETTINGS, 0x1, 0, b"")
            elif ftype == F_PING:
                if not flags & 0x1:
                    self._frame(F_PING, 0x1, 0, payload)
            elif ftype == F_GOAWAY:
                raise PTSLError("Pro Tools ended the scripting connection")
            elif ftype == F_RST and stream == sid:
                code = struct.unpack(">I", payload[:4])[0] if len(payload) >= 4 else -1
                raise PTSLError("Pro Tools refused the request (stream reset %d)" % code)
            elif ftype == F_DATA and stream == sid:
                chunk = payload
                if flags & 0x8 and chunk:  # PADDED
                    pad = chunk[0]
                    chunk = chunk[1:len(chunk) - pad]
                data += chunk
                if payload:
                    self._frame(F_WINDOW, 0, 0, struct.pack(">I", len(payload)))
                    if not flags & 0x1:
                        self._frame(F_WINDOW, 0, sid, struct.pack(">I", len(payload)))
                if flags & 0x1:
                    ended = True
            elif ftype in (F_HEADERS, F_CONT) and stream == sid:
                if ftype == F_HEADERS and flags & 0x1:
                    ended = True
            # anything else (WINDOW_UPDATE, other streams) is ignored

        if len(data) < 5:
            raise PTSLError("Pro Tools' scripting service rejected the call (no reply body)")
        if data[0] != 0:
            raise PTSLError("Pro Tools sent a compressed reply, which this helper does not read")
        ln = struct.unpack(">I", data[1:5])[0]
        return data[5:5 + ln]


# ---------------------------------------------------------------- PTSL client

class PTSL(object):
    def __init__(self):
        self.chan = None
        self.session_id = ""
        self.version = (5, 0, 0)        # what current clients send
        self.server_version = None      # what Pro Tools reports

    def connect(self):
        last = None
        for host in ("127.0.0.1", "::1", "localhost"):
            try:
                self.chan = Channel(host, PORT, 5)
                log("connected to %s:%d" % (host, PORT))
                return
            except Exception as e:  # noqa
                last = e
                log("connect %s failed: %r" % (host, e))
        raise PTSLError("Could not reach Pro Tools' scripting service on this Mac (port %d). "
                        "Is Pro Tools open? (%s)" % (PORT, last))

    def close(self):
        if self.chan is not None:
            self.chan.close()

    def _send(self, command, body_json, version, timeout):
        header = _pb_int(2, CMD[command]) + _pb_int(3, version[0])
        if self.session_id:
            header += _pb_bytes(4, self.session_id.encode("utf-8"))
        if version[1]:
            header += _pb_int(5, version[1])
        if version[2]:
            header += _pb_int(6, version[2])
        request = _pb_bytes(1, header)
        if body_json:
            request += _pb_bytes(2, body_json.encode("utf-8"))
        reply = _pb_parse(self.chan.unary("/ptsl.PTSL/SendGrpcRequest", request, timeout))
        head = _pb_parse(reply.get(1, b""))
        status = head.get(3, 0)
        body = reply.get(2, b"").decode("utf-8", "replace")
        error = reply.get(3, b"").decode("utf-8", "replace")
        return status, body, error

    @staticmethod
    def _error_text(error_json):
        try:
            errs = json.loads(error_json).get("errors", [])
            parts = []
            for e in errs:
                msg = e.get("command_error_message") or ""
                typ = e.get("command_error_type")
                parts.append(("%s (%s)" % (msg, typ)) if msg else str(typ))
            if parts:
                return "; ".join(parts)
        except Exception:
            pass
        return error_json or "no details given"

    def call(self, command, body=None, timeout=60):
        body_json = json.dumps(body) if body is not None else ""
        log(">> %s %s" % (command, body_json))
        status, reply, error = self._send(command, body_json, self.version, timeout)
        if status in (4, 7) and self.server_version and self.server_version != self.version \
                and "version" in error.lower():
            log("   retrying %s with server version %r" % (command, self.server_version))
            self.version = self.server_version
            status, reply, error = self._send(command, body_json, self.version, timeout)
        log("<< %s status=%s body=%s error=%s" % (command, STATUS.get(status, status), reply, error))
        if status in (3, 6):
            if reply:
                try:
                    return json.loads(reply)
                except Exception:
                    return {"_raw": reply}
            return {}
        if status in (4, 7):
            raise PTSLError(self._error_text(error))
        raise PTSLError("Pro Tools answered %s to %s" % (STATUS.get(status, status), command))

    def register(self):
        r = self.call("RegisterConnection", {"company_name": COMPANY, "application_name": APP_NAME})
        self.session_id = r.get("session_id", "")
        if not self.session_id:
            raise PTSLError("Pro Tools did not accept the connection")
        try:
            v = self.call("GetPTSLVersion")
            self.server_version = (int(v.get("version", 0)), int(v.get("version_minor", 0)),
                                   int(v.get("version_revision", 0)))
        except Exception as e:  # noqa
            log("GetPTSLVersion failed: %r" % (e,))

    # ---- things the app needs

    def session_name(self):
        return self.call("GetSessionName").get("session_name", "")

    def tracks(self):
        body = {"page_limit": 0,
                "track_filter_list": [{"filter": "All", "is_inverted": False}],
                "is_filter_list_additive": False,
                "pagination_request": {"limit": 1000, "offset": 0}}
        try:
            r = self.call("GetTrackList", body)
        except PTSLError:
            r = self.call("GetTrackList", {"page_limit": 1000,
                                           "track_filter_list": [{"filter": "All", "is_inverted": False}]})
        return r.get("track_list", [])

    def ensure_stereo_track(self, name, after=None):
        """Returns True if the track was created, False if it was already there. The new track goes
        under the first of the `after` tracks that exists, else under the first video track."""
        tracks = self.tracks()
        if any(t.get("name") == name for t in tracks):
            return False
        base = {"number_of_tracks": 1, "track_name": name, "track_format": "TF_Stereo",
                "track_type": "AudioTrack", "track_timebase": "TTB_Samples"}
        names = [t.get("name") for t in tracks]
        anchors = [a for a in (after or []) if a and a in names]
        if not anchors:
            anchors = [t.get("name") for t in tracks if t.get("type") in VIDEO_TRACK_TYPES and t.get("name")][:1]
        variants = []
        if anchors:
            placed = dict(base)
            placed["insertion_point_position"] = "TIPoint_After"
            placed["insertion_point_track_name"] = anchors[0]
            variants.append(placed)
        variants.append(base)
        last = None
        for body in variants:
            try:
                self.call("CreateNewTracks", body)
                break
            except PTSLError as e:
                last = e
        else:
            raise PTSLError("Could not create the %s track: %s" % (name, last))
        # Pro Tools may add a suffix if the name was taken; make sure ours exists now
        if not any(t.get("name") == name for t in self.tracks()):
            raise PTSLError("Pro Tools made a track but not with the name %s" % name)
        return True

    def import_to_clip_list(self, path, audio_folder, ops=("ConvertAudio", "Default", "CopyAudio")):
        """Imports the audio of `path` into the Clip List. Returns the new clip ids."""
        last = None
        for op in ops:
            for folder in (audio_folder, ""):
                body = {"file_list": [path], "audio_operations": op, "destination_path": folder}
                try:
                    r = self.call("ImportAudioToClipList", body, timeout=300)
                except PTSLError as e:
                    last = e
                    continue
                ids = []
                for entry in r.get("file_list", []):
                    for f in entry.get("destination_file_list", []):
                        ids.extend(f.get("clip_id_list", []))
                if ids:
                    return ids
                fails = "; ".join(x.get("failure_message", "") for x in r.get("failure_list", []))
                last = PTSLError(fails or "Pro Tools imported nothing from this file")
        raise PTSLError("Could not bring the audio into the Clip List: %s" % last)

    def spot(self, clip_ids, track, timecode, what="audio"):
        legacy = {"location_type": "Start", "location_value": timecode, "location_options": "TimeCode"}
        modern = {"location_type": "Start", "location": {"location": timecode, "time_type": "TLType_TimeCode"}}
        groups = [clip_ids]
        if len(clip_ids) > 1:
            groups += [clip_ids[:1], clip_ids[-1:]]
        last = None
        for ids in groups:
            for where in (legacy, modern):
                body = {"src_clips": ids, "dst_track_name": track, "dst_location_data": where}
                try:
                    self.call("SpotClipsByID", body, timeout=120)
                    return
                except PTSLError as e:
                    last = e
        raise PTSLError("Could not spot the %s onto %s: %s" % (what, track, last))

    # ---- college tags: their audio on one track, extra schools on playlists

    def track_by_id(self, track_id):
        for t in self.tracks():
            if t.get("id") == track_id:
                return t
        return None

    def rename_track(self, new, old="", track_id=""):
        body = {"new_name": new}
        if track_id:
            body["track_id"] = track_id
        if old:
            body["current_name"] = old
        self.call("RenameTargetTrack", body)

    def select_only(self, name):
        """Selects just this track, and checks Pro Tools agrees. Returns the track."""
        self.call("SelectTracksByName", {"track_names": [name], "selection_mode": "SM_Replace"})
        tracks = self.tracks()
        selected = [t.get("name", "") for t in tracks
                    if _is_set((t.get("track_attributes") or {}).get("is_selected"))]
        if selected != [name]:
            raise PTSLError("Pro Tools has these tracks selected: %s. Expected only %s"
                            % (", ".join(selected) or "none", name))
        return next(t for t in tracks if t.get("name") == name)

    # ---- session facts

    def session_timing(self):
        """(frames per second of the session's timecode, drop-frame?, session start timecode or "")."""
        name = str(self.call("GetSessionTimeCodeRate").get("current_setting", ""))
        digits = "".join(ch for ch in name.split("Fps")[-1] if ch.isdigit())
        fps = {"23976": 24, "2997": 30, "47952": 48, "5994": 60, "11988": 120}.get(digits)
        if fps is None:
            fps = int(digits) if digits else 0
        start = ""
        try:
            start = tc_clean(self.call("GetSessionStartTime").get("session_start_time", ""))
        except PTSLError:
            pass
        return fps, "Drop" in name, start

    def sample_rate(self):
        name = str(self.call("GetSessionSampleRate").get("sample_rate", ""))
        digits = "".join(ch for ch in name if ch.isdigit())
        return int(digits) if digits else 0

    # ---- what is already on the timeline

    def track_playlists(self, track):
        try:
            r = self.call("GetTrackPlaylists", {"track_name": track, "pagination_request": {"limit": 1000, "offset": 0}})
        except PTSLError:
            r = self.call("GetTrackPlaylists", {"track_name": track})
        return [p.get("playlist_name", "") for p in (r.get("playlists") or []) if p.get("playlist_name")]

    def playlist_elements(self, playlist):
        body = {"playlist_name": playlist, "time_format": "TLType_TimeCode",
                "pagination_request": {"limit": 10000, "offset": 0}}
        try:
            r = self.call("GetPlaylistElements", body)
        except PTSLError:
            del body["pagination_request"]
            r = self.call("GetPlaylistElements", body)
        return r.get("elements_list", []) or []

    def clip_names(self):
        """clip id -> name, for telling which bases are already in the session."""
        try:
            r = self.call("GetClipList", {"pagination_request": {"limit": 100000, "offset": 0}})
        except PTSLError:
            r = self.call("GetClipList")
        out = {}
        for c in r.get("clips", []) or []:
            out[c.get("clip_id", "")] = c.get("clip_root_name") or c.get("clip_full_name") or ""
        return out

    # ---- trimming

    def prepare_editing(self):
        """Makes Clear safe to use: no Shuffle (it would slide later clips), and the edit selection
        linked to the timeline and track selections. Returns what was changed, for restore_editing."""
        saved = {"mode": None, "options": None}
        mode = str(self.call("GetEditMode").get("current_setting", ""))
        if "Shuffle" in mode:
            self.call("SetEditMode", {"edit_mode": "EMO_Slip"})
            saved["mode"] = mode
        options = self.call("GetEditModeOptions").get("edit_mode_options", {}) or {}
        wanted = dict(options)
        wanted["link_timeline_and_edit_selection"] = True
        wanted["link_track_and_edit_selection"] = True
        if wanted != options:
            self.call("SetEditModeOptions", {"edit_mode_options": wanted})
            saved["options"] = options
        return saved

    def restore_editing(self, saved):
        for command, key, body in (("SetEditModeOptions", "options", lambda v: {"edit_mode_options": v}),
                                   ("SetEditMode", "mode", lambda v: {"edit_mode": v})):
            if saved.get(key):
                try:
                    self.call(command, body(saved[key]))
                except PTSLError as e:
                    log("could not restore %s: %s" % (key, e))

    def _selection(self):
        """The current edit selection as (in, out), or None if Pro Tools will not say."""
        for command, bodies in (("GetEditSelection", ({"location_type": "TLType_TimeCode"}, None)),
                                ("GetTimelineSelection", ({"location_type": "TLType_TimeCode"},
                                                          {"time_scale": "TimeCode"}, None))):
            for body in bodies:
                try:
                    r = self.call(command, body)
                except PTSLError:
                    continue
                if r.get("in_time") and r.get("out_time"):
                    return str(r["in_time"]), str(r["out_time"])
        return None

    def trim_head(self, tracks, start_tc, end_tc):
        """Removes start_tc..end_tc from the named tracks and nothing else. Before clearing, reads the
        selection back from Pro Tools and stops unless it is exactly these tracks and this range."""
        self.call("SelectTracksByName", {"track_names": tracks, "selection_mode": "SM_Replace"})
        body = {"play_start_marker_time": start_tc, "in_time": start_tc, "out_time": end_tc}
        try:
            self.call("SetTimelineSelection", dict(body, location_type="TLType_TimeCode"))
        except PTSLError:
            self.call("SetTimelineSelection", body)
        got = self._selection()
        if got is None:
            raise PTSLError("could not read the selection back from Pro Tools, so nothing was trimmed")
        if _tc_digits(got[0]) != _tc_digits(start_tc) or _tc_digits(got[1]) != _tc_digits(end_tc):
            raise PTSLError("Pro Tools' selection is %s to %s, not %s to %s, so nothing was trimmed"
                            % (got[0], got[1], start_tc, end_tc))
        selected = sorted(t.get("name", "") for t in self.tracks()
                          if _is_set((t.get("track_attributes") or {}).get("is_selected")))
        if selected != sorted(tracks):
            raise PTSLError("Pro Tools has these tracks selected: %s. Expected only %s, so nothing was trimmed"
                            % (", ".join(selected) or "none", ", ".join(tracks)))
        self.call("Clear")

    # ---- markers

    def memory_locations(self):
        try:
            r = self.call("GetMemoryLocations", {"pagination_request": {"limit": 2000, "offset": 0}})
        except PTSLError:
            r = self.call("GetMemoryLocations")
        return r.get("memory_locations", []) or []

    def add_marker(self, name, timecode, existing, ruler):
        """Adds a marker unless one with this name is already at this time. Uses the session's
        `ruler` marker ruler when the session already has markers on it, else the main ruler.
        Returns a short description of what happened."""
        for m in existing:
            if m.get("name") == name and _tc_digits(str(m.get("start_time", ""))) == _tc_digits(timecode):
                return "marker already there"
        base = {"name": name, "start_time": timecode, "end_time": timecode,
                "time_properties": "TP_Marker", "reference": "MLR_Absolute",
                "general_properties": {"zoom_settings": False, "pre_post_roll_times": False,
                                       "track_visibility": False, "track_heights": False,
                                       "group_enables": False, "window_configuration": False},
                "comments": ""}
        homes = []
        like = next((m for m in existing if ruler and m.get("track_name") == ruler and m.get("location")), None)
        if like is not None:
            homes.append(({"location": like["location"], "track_name": ruler}, "on the %s ruler" % ruler))
        homes.append(({"location": "MLC_MainRuler"}, "on the main marker ruler"))
        numbers = [int(m.get("number", 0) or 0) for m in existing]
        last = None
        for home, where in homes:
            for number in (None, (max(numbers) if numbers else 0) + 1):
                body = dict(base)
                body.update(home)
                if number is not None:
                    body["number"] = number
                try:
                    self.call("CreateMemoryLocation", body)
                except PTSLError as e:
                    last = e
                    continue
                made = dict(body)
                made["number"] = number or (max(numbers) if numbers else 0) + 1
                existing.append(made)
                return "marker added " + where
        raise PTSLError("could not add the marker: %s" % last)


def _tc_digits(text):
    return "".join(ch for ch in text if ch.isdigit())[:8]


def _is_set(state):
    return state not in (None, "", 0, "None", "TAState_None", "TAState_Unknown")


def extract_wav(video_path, audio_folder):
    """Writes the video's audio to <Audio Files>/<name>.wav (24-bit) and returns that path.
    The video itself is only read. An existing WAV from an earlier run is reused, never overwritten."""
    if not os.path.isdir(audio_folder):
        raise PTSLError("The session has no Audio Files folder")
    base = os.path.splitext(os.path.basename(video_path))[0]
    out = os.path.join(audio_folder, base + ".wav")
    if os.path.isfile(out) and os.path.getsize(out) > 44:
        log("reusing " + out)
        return out
    tmp = os.path.join(audio_folder, base + ".partial.wav")
    try:
        proc = subprocess.run([AFCONVERT, "-f", "WAVE", "-d", "LEI24", video_path, tmp],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600)
        text = proc.stdout.decode("utf-8", "replace").strip()
        code = proc.returncode
    except Exception as e:  # noqa
        text, code = repr(e), -1
    log("afconvert exit %s: %s" % (code, text))
    if code != 0 or not os.path.isfile(tmp) or os.path.getsize(tmp) <= 44:
        try:
            os.remove(tmp)
        except Exception:
            pass
        raise PTSLError("could not extract the audio from the video (%s)" % (text[-200:] or "afconvert failed"))
    os.rename(tmp, out)
    return out


def bring_in_audio(pt, video_path, audio_folder):
    """Clip ids for the video's audio: straight from the video if Pro Tools allows, else via a WAV."""
    try:
        return pt.import_to_clip_list(video_path, audio_folder)
    except PTSLError as direct:
        log("direct import failed (%s); extracting a WAV instead" % direct)
        try:
            wav = extract_wav(video_path, audio_folder)
        except PTSLError as e:
            raise PTSLError("%s; and %s" % (direct, e))
        return pt.import_to_clip_list(wav, audio_folder, ops=("AddAudio", "Default", "CopyAudio"))


# ---------------------------------------------------------------- reading the head of a QuickTime file
#
# Finds, without any outside tools: the frame rate, the start timecode, where the 2-pop is in the
# audio, and where picture starts. The file is only read. Works on QuickTime files with
# uncompressed (PCM) audio, which is what the BroadcastMix base videos are.

class MovError(Exception):
    pass


def _iter_atoms(buf, start, end):
    pos = start
    while pos + 8 <= end:
        size, typ = struct.unpack_from(">I4s", buf, pos)
        head = 8
        if size == 1:
            if pos + 16 > end:
                break
            size = struct.unpack_from(">Q", buf, pos + 8)[0]
            head = 16
        elif size == 0:
            size = end - pos
        if size < head or pos + size > end:
            break
        yield typ, pos + head, pos + size
        pos += size


def _find_atom(buf, start, end, *path):
    for typ, s, e in _iter_atoms(buf, start, end):
        if typ == path[0]:
            if len(path) == 1:
                return s, e
            return _find_atom(buf, s, e, *path[1:])
    return None


def _read_moov(f):
    """Returns the bytes inside the file's moov atom."""
    f.seek(0, 2)
    total = f.tell()
    pos = 0
    while pos + 8 <= total:
        f.seek(pos)
        head = f.read(8)
        if len(head) < 8:
            break
        size, typ = struct.unpack(">I4s", head)
        hdr = 8
        if size == 1:
            size = struct.unpack(">Q", f.read(8))[0]
            hdr = 16
        elif size == 0:
            size = total - pos
        if size < hdr:
            break
        if typ == b"moov":
            if size > 256 * 1024 * 1024:
                raise MovError("movie header is unexpectedly large")
            f.seek(pos + hdr)
            return f.read(size - hdr)
        pos += size
    raise MovError("not a QuickTime movie (no movie header found)")


def _table(buf, span, fmt, skip=8):
    """Entries of a simple sample table atom: 4 bytes version/flags, 4 bytes count, then rows."""
    if span is None:
        return []
    s, e = span
    count = struct.unpack_from(">I", buf, s + 4)[0]
    width = struct.calcsize(fmt)
    count = min(count, max(0, (e - s - skip) // width))
    return [struct.unpack_from(fmt, buf, s + skip + i * width) for i in range(count)]


def _track(buf, s, e, movie_scale):
    t = {"kind": b"", "scale": 0, "delay": 0.0}
    hd = _find_atom(buf, s, e, b"mdia", b"hdlr")
    if hd:
        t["kind"] = bytes(buf[hd[0] + 8:hd[0] + 12])
    md = _find_atom(buf, s, e, b"mdia", b"mdhd")
    if md:
        ver = buf[md[0]]
        t["scale"] = struct.unpack_from(">I", buf, md[0] + (20 if ver == 1 else 12))[0]
    stbl = _find_atom(buf, s, e, b"mdia", b"minf", b"stbl")
    if stbl is None:
        return t
    a, b = stbl
    sd = _find_atom(buf, a, b, b"stsd")
    if sd:
        size = struct.unpack_from(">I", buf, sd[0] + 8)[0]
        t["entry"] = bytes(buf[sd[0] + 8:sd[0] + 8 + size])
    t["stts"] = _table(buf, _find_atom(buf, a, b, b"stts"), ">II")
    t["stsc"] = _table(buf, _find_atom(buf, a, b, b"stsc"), ">III")
    sz = _find_atom(buf, a, b, b"stsz")
    if sz:
        t["sample_size"], t["samples"] = struct.unpack_from(">II", buf, sz[0] + 4)
        if t["sample_size"] == 0:
            n = min(t["samples"], 3000, max(0, (sz[1] - sz[0] - 12) // 4))
            t["sizes"] = list(struct.unpack_from(">%dI" % n, buf, sz[0] + 12))
    co = _find_atom(buf, a, b, b"stco")
    if co:
        t["chunks"] = [x[0] for x in _table(buf, co, ">I")]
    else:
        t["chunks"] = [x[0] for x in _table(buf, _find_atom(buf, a, b, b"co64"), ">Q")]
    # Edit list: where this track's media starts on the movie's own timeline.
    el = _find_atom(buf, s, e, b"edts", b"elst")
    if el and movie_scale and t["scale"]:
        ver = buf[el[0]]
        rows = _table(buf, el, ">qqI" if ver == 1 else ">IiI")
        delay = 0.0
        for dur, media_time, _rate in rows:
            if media_time == -1 or (ver == 0 and media_time == 0xFFFFFFFF):
                delay += dur / float(movie_scale)     # empty edit: track starts late
                continue
            delay -= media_time / float(t["scale"])    # media skipped at the head
            break
        t["delay"] = delay
    return t


def _audio_format(entry):
    """(channels, bytes per sample, kind, little_endian) or raises MovError for non-PCM audio."""
    fourcc = entry[4:8]
    version, = struct.unpack_from(">H", entry, 16)
    channels, bits = struct.unpack_from(">HH", entry, 24)
    little = False
    kind = "int"
    i = entry.find(b"enda")
    if i >= 0 and i + 6 <= len(entry):
        little = struct.unpack_from(">H", entry, i + 4)[0] == 1
    if fourcc == b"sowt":
        little = True
    elif fourcc == b"twos":
        little = False
    elif fourcc == b"in24":
        bits = 24
    elif fourcc == b"in32":
        bits = 32
    elif fourcc == b"fl32":
        bits, kind = 32, "float"
    elif fourcc == b"lpcm" and version == 2:
        channels, _pad, bits, flags = struct.unpack_from(">IIII", entry, 48)
        kind = "float" if flags & 1 else "int"
        little = not (flags & 2)
    else:
        raise MovError("audio is %s, not uncompressed PCM" % fourcc.decode("latin-1").strip())
    if bits not in (16, 24, 32) or channels < 1 or channels > 64:
        raise MovError("unsupported audio layout (%d-bit, %d channels)" % (bits, channels))
    return channels, bits // 8, kind, little


def _read_audio(f, t, seconds):
    """First `seconds` of the first two channels, mixed to mono, as 16-bit values. Returns (samples, rate)."""
    channels, width, kind, little = _audio_format(t["entry"])
    delta = t["stts"][0][1] if t.get("stts") else 1
    rate = t["scale"] / float(delta or 1)
    frame_bytes = channels * width
    want = int(seconds * rate)
    stsc = t.get("stsc") or [(1, 1, 1)]
    raw = bytearray()
    got = 0
    for index, offset in enumerate(t.get("chunks", []), 1):
        per = stsc[0][1]
        for first, count, _d in stsc:
            if first <= index:
                per = count
            else:
                break
        n = min(per, want - got)
        if n <= 0:
            break
        f.seek(offset)
        raw += f.read(n * frame_bytes)
        got += n
    usable = (len(raw) // frame_bytes) * frame_bytes
    raw = bytes(raw[:usable])
    frames = usable // frame_bytes
    use = min(channels, 2)
    cols = []
    for ch in range(use):
        if kind == "float":
            a = array.array("f")
            a.frombytes(b"".join(raw[i:i + 4] for i in range(ch * 4, usable, frame_bytes)))
            if little != (sys.byteorder == "little"):
                a.byteswap()
            cols.append([int(max(-1.0, min(1.0, v)) * 32767) for v in a])
            continue
        # keep the two most significant bytes of every sample
        hi = ch * width + (width - 1 if little else 0)
        lo = ch * width + (width - 2 if little else 1)
        pair = bytearray(frames * 2)
        pair[0::2] = raw[lo::frame_bytes]
        pair[1::2] = raw[hi::frame_bytes]
        a = array.array("h")
        a.frombytes(bytes(pair))
        if sys.byteorder != "little":
            a.byteswap()
        cols.append(a)
    if use == 1:
        return list(cols[0]), rate
    mono = [(x + y) >> 1 for x, y in zip(cols[0], cols[1])]
    if max((abs(v) for v in mono), default=0) < 40:     # channels cancel each other: use the left one
        mono = list(cols[0])
    return mono, rate


def _goertzel(seg, freq, rate):
    w = 2.0 * math.pi * freq / rate
    c = 2.0 * math.cos(w)
    s1 = s2 = 0.0
    for v in seg:
        s0 = v + c * s1 - s2
        s2 = s1
        s1 = s0
    return (s1 * s1 + s2 * s2 - c * s1 * s2) / float(len(seg) * len(seg))


def find_pop(samples, rate):
    """Sample index where a 2-pop starts, or None. A 2-pop is a burst of 1 kHz tone about one
    frame long, with silence before it and about two seconds of silence after it."""
    win = max(1, int(rate * 0.005))
    quiet = 50.0
    levels = []
    for i in range(0, len(samples) - win + 1, win):
        seg = samples[i:i + win]
        levels.append(math.sqrt(sum(v * v for v in seg) / float(win)))
    runs = []
    start = None
    for i, lv in enumerate(levels):
        if lv > quiet and start is None:
            start = i
        elif lv <= quiet and start is not None:
            runs.append((start, i))
            start = None
    if start is not None:
        runs.append((start, len(levels)))
    for k, (a, b) in enumerate(runs):
        length = (b - a) * win / rate
        if length < 0.015 or length > 0.110:
            continue
        before = (a - runs[k - 1][1]) * win / rate if k > 0 else a * win / rate
        after = ((runs[k + 1][0] if k + 1 < len(runs) else len(levels)) - b) * win / rate
        if before < 0.3 or after < 1.2:
            continue
        seg = samples[a * win:b * win]
        power = sum(v * v for v in seg) / float(len(seg))
        if power <= 0 or _goertzel(seg, 1000.0, rate) / (power / 2.0) < 0.5:
            continue
        peak = max(abs(v) for v in seg)
        floor = max(30, peak * 0.05)
        for j in range(max(0, (a - 1) * win), b * win):
            if abs(samples[j]) > floor:
                return j
    return None


def find_picture_start(sizes):
    """Frame number where picture starts after the black that follows the 2-pop, read from the
    size of each video frame (black frames are tiny). None when the sizes say nothing, for
    example when every frame is padded to one size, or when there is no leader."""
    head = sizes[:600]
    if len(head) < 60:
        return None
    small = min(head)
    if small <= 0 or max(head) < small * 4:
        return None
    limit = small * 1.25
    i = 0
    while i < len(head):
        if head[i] > limit:
            i += 1
            continue
        j = i
        while j < len(head) and head[j] <= limit:
            j += 1
        if i >= 24 and j - i >= 24 and j < len(head) and head[j] >= small * 4:
            return j
        i = j
    return None


def _timecode(f, t):
    """(start frame number, frames per second, drop-frame) from a timecode track, or None."""
    entry = t.get("entry") or b""
    chunks = t.get("chunks") or []
    if len(entry) < 34 or not chunks:
        return None
    flags, _scale, _dur = struct.unpack_from(">III", entry, 20)
    fps = entry[32]
    f.seek(chunks[0])
    data = f.read(4)
    if len(data) < 4 or fps == 0:
        return None
    return struct.unpack(">I", data)[0], fps, bool(flags & 1)


def tc_string(frames, fps):
    frames = int(frames)
    sign = "-" if frames < 0 else ""
    frames = abs(frames)
    return "%s%02d:%02d:%02d:%02d" % (sign, frames // (fps * 3600), frames // (fps * 60) % 60,
                                      frames // fps % 60, frames % fps)


def tc_clean(text):
    """Pro Tools reports timecode with subframes ("00:59:52:00.00"). This keeps HH:MM:SS:FF."""
    text = str(text or "").strip()
    return text.split(".")[0] if text.count(":") + text.count(";") == 3 else text


def tc_frames(text, fps):
    fields = tc_clean(text).replace(";", ":").split(":")
    if len(fields) != 4:
        raise MovError("bad timecode %r" % text)
    try:
        parts = [int(p) for p in fields]
    except ValueError:
        raise MovError("bad timecode %r" % text)
    return ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * fps + parts[3]


def analyze_movie(path, seconds=20.0):
    """What the app needs to know about one base video. Never raises for an odd file: the
    problem is reported in 'note' and the caller falls back to placing the file start on the mark."""
    info = {"fps": 0.0, "nominal": 0, "frames": 0, "file_tc": "", "tc_frames": None, "tc_fps": 0,
            "drop": False, "pop_frame": None, "picture_frame": None, "note": ""}
    try:
        with open(path, "rb") as f:
            moov = _read_moov(f)
            mv = _find_atom(moov, 0, len(moov), b"mvhd")
            movie_scale = 0
            if mv:
                movie_scale = struct.unpack_from(">I", moov, mv[0] + (20 if moov[mv[0]] == 1 else 12))[0]
            tracks = [_track(moov, s, e, movie_scale) for typ, s, e in _iter_atoms(moov, 0, len(moov)) if typ == b"trak"]
            video = next((t for t in tracks if t["kind"] == b"vide" and t.get("stts")), None)
            audio = next((t for t in tracks if t["kind"] == b"soun" and t.get("entry")), None)
            tcode = next((t for t in tracks if t["kind"] == b"tmcd"), None)
            if video is None:
                raise MovError("no video track")
            delta = video["stts"][0][1] or 1
            info["fps"] = video["scale"] / float(delta)
            info["nominal"] = int(round(info["fps"]))
            info["frames"] = video.get("samples", 0)
            info["picture_frame"] = find_picture_start(video.get("sizes") or [])
            if tcode is not None:
                tc = _timecode(f, tcode)
                if tc:
                    info["tc_frames"], info["tc_fps"], info["drop"] = tc
                    info["file_tc"] = tc_string(tc[0], tc[1])
            if audio is None:
                info["note"] = "no audio in this file"
                return info
            samples, rate = _read_audio(f, audio, seconds)
            at = find_pop(samples, rate)
            if at is not None:
                exact = (at / rate + audio.get("delay", 0.0) - video.get("delay", 0.0)) * info["fps"]
                info["pop_frame"] = int(round(exact))
                if abs(exact - round(exact)) > 0.3:
                    info["note"] = "the 2-pop is not on a frame line"
    except MovError as e:
        info["note"] = str(e)
    except (OSError, struct.error, IndexError, ValueError) as e:
        info["note"] = "could not read this file (%s)" % e.__class__.__name__
    return info


# ---------------------------------------------------------------- commands

def cmd_probe():
    pt = PTSL()
    pt.connect()
    try:
        pt.register()
        name = pt.session_name()
        tracks = pt.tracks()
        emit("probe", ptsl_version=list(pt.server_version or ()), session=name,
             track_count=len(tracks), tracks=[t.get("name") for t in tracks][:200])
    finally:
        pt.close()
    return 0


def cmd_audio(plan_path):
    with open(plan_path, "r") as f:
        plan = json.load(f)
    track = plan.get("track") or "BASE VIDEO AUDIO"
    session_dir = plan["session_dir"]
    audio_folder = os.path.join(session_dir, "Audio Files")
    expected = plan.get("expected_sessions") or []
    items = plan.get("items") or []

    pt = PTSL()
    pt.connect()
    placed = failed = 0
    try:
        pt.register()
        emit("status", message="Connected to Pro Tools scripting")

        name = pt.session_name()
        if not name:
            raise PTSLError("No session is open in Pro Tools")
        if expected and name not in expected:
            raise PTSLError("Pro Tools has \"%s\" open, but the session folder you chose holds %s. "
                            "Nothing was changed." % (name, ", ".join(expected)))

        created = pt.ensure_stereo_track(track)
        emit("status", message=("Created stereo track %s" if created else "Using existing track %s") % track)

        for it in items:
            path, tc, ident = it["file"], it["tc"], it.get("id", "")
            label = os.path.basename(path)
            if not os.path.isfile(path):
                failed += 1
                emit("item", id=ident, ok=False, message="File is not in the session's Assets folder")
                continue
            emit("status", message="Audio %d of %d at %s: %s" % (placed + failed + 1, len(items), tc, label))
            try:
                ids = bring_in_audio(pt, path, audio_folder)
                pt.spot(ids, track, tc)
            except PTSLError as e:
                failed += 1
                emit("item", id=ident, ok=False, message=str(e))
                continue
            placed += 1
            emit("item", id=ident, ok=True, message="Audio on %s at %s" % (track, tc))
    finally:
        pt.close()
    emit("done", placed=placed, failed=failed)
    return 0 if failed == 0 else 2


def plan_item(item, info, session_fps, session_drop, session_start):
    """Where one base goes so that picture starts on its mark, and where its slate ends.
    All positions are timecode strings in the session's frame rate."""
    mark = item["mark"]
    out = {"id": item.get("id", ""), "mark": mark, "start_tc": mark, "trim_tc": "", "ok": True,
           "file_tc": info.get("file_tc", ""), "note": ""}
    notes = []
    if info.get("note"):
        notes.append(info["note"])
    fn = info.get("nominal") or 0
    if session_drop:
        notes.append("drop-frame session: the file start is on the mark and nothing is trimmed")
    elif not fn:
        notes.append("the file start is on the mark and nothing is trimmed")
    else:
        use = session_fps or fn
        two = 2 * fn
        pop = info.get("pop_frame")
        picture = info.get("picture_frame")
        trim = None
        if pop is not None:
            ffoa = pop + two
            if picture is not None and abs(picture - ffoa) <= 3 and picture != ffoa:
                late = ffoa - picture
                notes.append("audio is %d frame%s %s against picture in this file"
                             % (abs(late), "" if abs(late) == 1 else "s", "late" if late > 0 else "early"))
                ffoa = picture
            trim = min(pop, ffoa - two)
        else:
            ffoa = 0
            tcf = info.get("tc_frames")
            hour = 3600 * fn
            if tcf is not None and info.get("tc_fps") == fn and 0 < hour - tcf <= 60 * fn:
                ffoa = hour - tcf
                notes.append("no 2-pop found: placed by the file's timecode and not trimmed")
            elif not info.get("note"):
                notes.append("no 2-pop in this file: it starts on the mark and is not trimmed")

        def conv(frames):
            return int(round(frames * use / float(fn)))

        start = tc_frames(mark, use) - conv(ffoa)
        floor = 0
        if session_start and len(_tc_digits(session_start)) == 8 and ":" in session_start:
            try:
                floor = tc_frames(session_start, use)
            except MovError:
                floor = 0
        if start < floor:
            out["ok"] = False
            notes.insert(0, "this spot would start at %s, before the session start (%s)"
                         % (tc_string(start, use), session_start or tc_string(0, use)))
        else:
            out["start_tc"] = tc_string(start, use)
            if trim is not None and trim > 0:
                out["trim_tc"] = tc_string(start + conv(trim), use)
    out["note"] = "; ".join(notes)
    return out


def plan_tag(item, info, session_fps, session_drop):
    """Where a college tag goes: its picture ends where the spot ends, so a 7-second tag on a :30
    covers the last 7 seconds. Returns tag_tc (where the start of the tag file goes) and a note."""
    out = {"tag_tc": "", "tag_end_tc": "", "tag_seconds": 0, "tag_note": ""}
    fn = info.get("nominal") or 0
    secs = int(item.get("spot_seconds") or 0)
    if not fn:
        out["tag_note"] = "could not read the college tag file" + ((": " + info["note"]) if info.get("note") else "")
        return out
    if session_drop:
        out["tag_note"] = "drop-frame session: place the college tag by hand"
        return out
    if not secs:
        out["tag_note"] = "the spot length is unknown, so the college tag was not placed"
        return out
    use = session_fps or fn
    frames = int(info.get("frames") or 0)
    ffoa = 0
    pop = info.get("pop_frame")
    if pop is not None:
        ffoa = pop + 2 * fn
        if info.get("picture_frame") is not None and abs(info["picture_frame"] - ffoa) <= 3:
            ffoa = info["picture_frame"]
    picture = frames - ffoa
    if picture <= 0:
        out["tag_note"] = "the college tag file has no picture after its leader"
        return out

    def conv(n):
        return int(round(n * use / float(fn)))

    start = tc_frames(item["mark"], use) + secs * use - conv(frames)
    out["tag_tc"] = tc_string(start, use)
    out["tag_end_tc"] = tc_string(start + conv(frames), use)
    out["tag_seconds"] = round(picture / float(fn), 2)
    notes = []
    if ffoa:
        notes.append("the college tag has a leader; it is lined up so its picture ends with the spot")
    if picture > secs * fn:
        notes.append("the college tag is longer than the spot")
    out["tag_note"] = "; ".join(notes)
    return out


def cmd_plan(plan_path):
    """Reads each base video and works out where it goes. Asks Pro Tools for the session's frame
    rate and start time if it is open; without Pro Tools it assumes the session matches the files."""
    with open(plan_path, "r") as f:
        plan = json.load(f)
    fps, drop, start, asked = 0, False, "", False
    pt = PTSL()
    try:
        pt.connect()
        pt.register()
        fps, drop, start = pt.session_timing()
        asked = True
    except PTSLError as e:
        log("plan without Pro Tools: %s" % e)
    finally:
        pt.close()
    for item in plan.get("items") or []:
        info = analyze_movie(item["file"])
        log("analyze %s -> %s" % (os.path.basename(item["file"]), json.dumps(info)))
        result = plan_item(item, info, fps, drop, start)
        tags = []
        for tag in item.get("tags") or []:
            tinfo = analyze_movie(tag["file"])
            log("analyze tag %s -> %s" % (os.path.basename(tag["file"]), json.dumps(tinfo)))
            placed = plan_tag(item, tinfo, fps, drop)
            placed["tag_id"] = tag.get("tag_id", "")
            tags.append(placed)
        result["tags"] = tags
        emit("plan", **result)
    emit("done", session_checked=asked, session_fps=fps, session_start=start)
    return 0


def cmd_finish(plan_path):
    """After the videos are in: audio onto the one track, slate trimmed off, marker added."""
    with open(plan_path, "r") as f:
        plan = json.load(f)
    audio_track = plan.get("track") or "BASE VIDEO AUDIO"
    ruler = plan.get("marker_ruler") or ""
    session_dir = plan["session_dir"]
    audio_folder = os.path.join(session_dir, "Audio Files")
    expected = plan.get("expected_sessions") or []
    items = plan.get("items") or []

    pt = PTSL()
    pt.connect()
    failed = 0
    saved = None
    try:
        pt.register()
        emit("status", message="Connected to Pro Tools scripting")
        name = pt.session_name()
        if not name:
            raise PTSLError("No session is open in Pro Tools")
        if expected and name not in expected:
            raise PTSLError("Pro Tools has \"%s\" open, but the session folder you chose holds %s. "
                            "Nothing was changed." % (name, ", ".join(expected)))

        if any(it.get("do_audio") for it in items):
            created = pt.ensure_stereo_track(audio_track)
            emit("status", message=("Created stereo track %s" if created else "Using existing track %s") % audio_track)
        video = [t.get("name") for t in pt.tracks() if t.get("type") in VIDEO_TRACK_TYPES and t.get("name")]
        video_track = video[0] if video else ""
        if any(it.get("do_trim") for it in items):
            saved = pt.prepare_editing()
        markers = pt.memory_locations() if any(it.get("do_marker") for it in items) else []

        for n, it in enumerate(items, 1):
            ident, path = it.get("id", ""), it["file"]
            label = os.path.basename(path)
            audio_ok = True
            if it.get("do_audio"):
                emit("status", message="Audio %d of %d: %s" % (n, len(items), label))
                try:
                    if not os.path.isfile(path):
                        raise PTSLError("the file is not in the session's Assets folder")
                    pt.spot(bring_in_audio(pt, path, audio_folder), audio_track, it["start_tc"])
                    emit("item", id=ident, stage="audio", ok=True, message="audio on %s" % audio_track)
                except PTSLError as e:
                    audio_ok = False
                    failed += 1
                    emit("item", id=ident, stage="audio", ok=False, message=str(e))
            if it.get("do_trim") and it.get("trim_tc"):
                if not audio_ok:
                    emit("item", id=ident, stage="trim", ok=False, message="not trimmed, because the audio step failed")
                elif not video_track:
                    failed += 1
                    emit("item", id=ident, stage="trim", ok=False, message="no video track found to trim")
                else:
                    emit("status", message="Trimming %d of %d to the 2-pop: %s" % (n, len(items), label))
                    tracks = [video_track] + ([audio_track] if it.get("trim_audio") else [])
                    try:
                        pt.trim_head(tracks, it["start_tc"], it["trim_tc"])
                        emit("item", id=ident, stage="trim", ok=True, message="trimmed to the 2-pop at %s" % it["trim_tc"])
                    except PTSLError as e:
                        failed += 1
                        emit("item", id=ident, stage="trim", ok=False, message=str(e))
            if it.get("do_marker") and it.get("marker_name"):
                try:
                    what = pt.add_marker(it["marker_name"], it["mark"], markers, ruler)
                    emit("item", id=ident, stage="marker", ok=True, message=what)
                except PTSLError as e:
                    failed += 1
                    emit("item", id=ident, stage="marker", ok=False, message=str(e))
    finally:
        if saved is not None:
            try:
                if _stopping:
                    # Cancelled part-way through a call: put things back over a fresh connection.
                    pt.close()
                    pt = PTSL()
                    pt.connect()
                    pt.register()
                pt.restore_editing(saved)
            except Exception as e:  # noqa
                log("could not restore the edit mode: %r" % (e,))
        pt.close()
    emit("done", failed=failed)
    return 0 if failed == 0 else 2


_stopping = False


def _stop(signum, frame):
    """The app's Cancel button ends this helper with SIGTERM. Leave through the normal exits,
    so Pro Tools' edit mode and options are put back first."""
    global _stopping
    _stopping = True
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    log("cancelled")
    raise SystemExit(1)


def _location_frames(loc, fps, rate, start_frames):
    """A timeline location from Pro Tools as frames of session timecode, or None."""
    if isinstance(loc, dict):
        loc = loc.get("location", "")
    text = str(loc or "").strip()
    if not text:
        return None
    if ":" in text or ";" in text:
        try:
            return tc_frames(text, fps)
        except MovError:
            return None
    if text.isdigit() and rate:
        return start_frames + int(text) * fps // rate  # samples from the session start
    return None


# ---------------------------------------------------------------- Vault catalog (step 2)
#
# The Vault Browser (a team app) keeps a catalog of the whole Nissan Retail vault in
#   <vault>/_VaultApp/catalog/catalog.db   (SQLite, rebuilt by a scan and swapped in whole)
# with every file's path relative to <vault>. Reading the paths from it takes about a second,
# where walking the folder over the network takes much longer. It is only opened read-only
# (immutable, so no lock or journal is ever written next to it), and nothing in it is changed.

VIDEO_EXT = (".mov", ".mp4", ".m4v", ".mxf", ".avi")  # the same list as Finder.videoExt in the app
PACKAGE_EXT = (".app", ".bundle", ".framework", ".plugin", ".fcpbundle", ".photoslibrary",
               ".imovielibrary", ".theater", ".logicx", ".band", ".rtfd")
CATALOG_MAX_DAYS = 7  # an older catalog is not used; the app walks the folder instead
CATALOG_REL = os.path.join("_VaultApp", "catalog", "catalog.db")


def _listable(rel):
    """Would the app's own folder walk list this file? A video, nothing hidden, not inside a package."""
    parts = rel.split("/")
    if not parts[-1].lower().endswith(VIDEO_EXT):
        return False
    for i, part in enumerate(parts):
        if part.startswith("."):
            return False
        if i < len(parts) - 1 and part.lower().endswith(PACKAGE_EXT):
            return False
    return True


def find_catalog(root):
    """The catalog that covers `root`: the nearest <folder>/_VaultApp/catalog/catalog.db at or above it."""
    folder = root
    for _ in range(8):
        db = os.path.join(folder, CATALOG_REL)
        if os.path.isfile(db):
            return db, folder
        up = os.path.dirname(folder)
        if up == folder:
            break
        folder = up
    return None, None


def cmd_catalog(plan_path):
    """Step 2. Every video under the assets folder, as the catalog lists them, written to plan["out"].
    The folders that hold the scripts' codes (plan["codes"]) are listed again live, so a file added or
    removed there since the catalog's scan is seen. Emits one `catalog` event: ok, or ok=false + reason
    (the app then walks the folder itself, as before)."""
    t0 = time.time()
    with open(plan_path, "r") as f:
        plan = json.load(f)
    root = os.path.normpath(plan["root"])
    out_path = plan["out"]
    max_days = float(plan.get("max_days") or CATALOG_MAX_DAYS)
    wanted = {}
    for c in plan.get("codes") or []:
        if c and c.strip():
            wanted[c.strip().lower()] = c.strip()

    def not_used(reason):
        log("catalog: not used: " + reason)
        emit("catalog", ok=False, reason=reason)
        return 0

    if plan.get("db"):  # tests
        db, vault = plan["db"], plan.get("vault") or ""
    else:
        db, vault = find_catalog(root)
    if not db or not os.path.isfile(db):
        return not_used("there is no Vault catalog in or above the assets folder")
    if not vault:
        vault = os.path.dirname(os.path.dirname(os.path.dirname(db)))
    vault = os.path.normpath(vault)
    rel = os.path.relpath(root, vault)
    if rel == os.curdir:
        prefix = ""
    elif rel == os.pardir or rel.startswith(os.pardir + os.sep):
        return not_used("the assets folder is not inside the vault the catalog covers")
    else:
        prefix = rel.replace(os.sep, "/") + "/"
    log("catalog: %s, assets folder %r" % (db, prefix or "(whole vault)"))

    try:
        con = sqlite3.connect(pathlib.Path(os.path.abspath(db)).as_uri() + "?mode=ro&immutable=1", uri=True)
        try:
            meta = dict(con.execute("SELECT key, value FROM meta").fetchall())
            scanned = float(meta.get("scanned_at") or 0)
            age = (time.time() - scanned) / 86400.0
            if not scanned:
                return not_used("the catalog doesn't say when it was made")
            if age > max_days:
                return not_used("the catalog is %d days old" % int(age))
            if prefix:
                # relpath is UNIQUE, so this range is read from its index: only this folder's rows.
                # Everything under "<prefix>" sorts between "<prefix>" and the same text with "/" -> "0".
                rows = con.execute("SELECT relpath FROM files WHERE relpath >= ? AND relpath < ?",
                                   (prefix, prefix[:-1] + "0")).fetchall()
            else:
                rows = con.execute("SELECT relpath FROM files").fetchall()
        finally:
            con.close()
    except sqlite3.Error as e:
        return not_used("the catalog can't be read (%s)" % e)
    except ValueError:
        return not_used("the catalog's scan time is unreadable")

    folders = {}  # path relative to the vault -> file names in it
    for (relpath,) in rows:
        if not relpath.startswith(prefix) or not _listable(relpath[len(prefix):]):
            continue
        d, _, name = relpath.rpartition("/")
        folders.setdefault(d, []).append(name)
    listed = sum(len(v) for v in folders.values())
    if listed == 0:
        return not_used("the catalog has no videos in the assets folder")

    # Re-list, live, every folder that holds one of the codes: a new revision dropped next to the
    # old one, or a file removed since the scan, is seen. Other folders are taken as the catalog says.
    hinted = [d for d in sorted(folders) if any(c in n.lower() for n in folders[d] for c in wanted)]
    checked = gone = 0
    for d in hinted:
        try:
            names = os.listdir(os.path.join(vault, d))
        except OSError:
            folders.pop(d, None)
            gone += 1
            continue
        folders[d] = [n for n in names if _listable(n)]
        checked += 1

    paths = [os.path.join(vault, d, n) for d in sorted(folders) for n in sorted(folders[d])]
    lower = [os.path.basename(p).lower() for p in paths]
    missing = [wanted[c] for c in sorted(wanted) if not any(c in n for n in lower)]
    with open(out_path, "w") as f:
        json.dump({"files": paths}, f)
    by = ""
    try:
        with open(os.path.join(os.path.dirname(db), "catalog.json"), "r") as f:
            by = str(json.load(f).get("by") or "")
    except Exception:
        pass
    log("catalog: %d rows, %d videos; %d folders re-listed live (%d gone); %d codes not in it; %.2f s"
        % (len(rows), len(paths), checked, gone, len(missing), time.time() - t0))
    emit("catalog", ok=True, count=len(paths), folders=checked, gone=gone, missing=missing,
         scanned_at=scanned, age_days=round(age, 1), by=by, seconds=round(time.time() - t0, 2))
    return 0


def cmd_layout(plan_path):
    """What is already in the session: which half-hour slots of the grid hold something on a video
    track, the base audio track or the college tag track (any of its playlists). Changes nothing.
    Slot k is the window from 30 seconds before mark k to 30 seconds before mark k+1, so a base's
    slate and the spot itself fall in its own slot."""
    with open(plan_path, "r") as f:
        plan = json.load(f)
    first = plan.get("first") or "01:00:00:00"
    step = int(plan.get("step_minutes") or 30)
    lead = int(plan.get("lead_seconds") or 30)
    slots = int(plan.get("slots") or 96)
    audio_names = plan.get("audio_tracks") or ["BASE VIDEO AUDIO", "Base College Tag Audio"]
    tag_name = plan.get("tag_track") or "Base College Tag Audio"

    pt = PTSL()
    pt.connect()
    try:
        pt.register()
        if not pt.session_name():
            raise PTSLError("No session is open in Pro Tools")
        fps, drop, start = pt.session_timing()
        fps = fps or 24
        start_frames = tc_frames(start, fps) if start else 0
        rate = 0
        origin = tc_frames(first, fps) - lead * fps
        width = step * 60 * fps

        def slot_range(a, b):
            if b <= a:
                b = a + 1
            lo, hi = (a - origin) // width, (b - 1 - origin) // width
            return range(max(lo, 0), min(hi, slots - 1) + 1)

        taken, clips, how, tag_used = set(), {}, "timeline", False
        check = []
        for tr in pt.tracks():
            name = tr.get("name", "")
            if tr.get("type") in VIDEO_TRACK_TYPES:
                check.append((name, True))
            elif any(name == n or name.startswith(n + ".") for n in audio_names):
                check.append((name, False))
        log("layout: checking %s" % ", ".join(n for n, _ in check))
        video_ids = {}
        try:
            for name, is_video in check:
                try:
                    playlists = pt.track_playlists(name) or [name]
                except PTSLError:
                    playlists = [name]
                for pl in playlists:
                    for el in pt.playlist_elements(pl):
                        chans = el.get("channel_clips") or []
                        if chans and all(c.get("is_null") for c in chans):
                            continue
                        a = _location_frames(el.get("start_time") or el.get("element_location"), fps, rate, start_frames)
                        b = _location_frames(el.get("end_time") or el.get("stop_time"), fps, rate, start_frames)
                        if a is None and rate == 0:
                            # positions came back in samples: learn the sample rate once
                            rate = pt.sample_rate()
                            a = _location_frames(el.get("start_time") or el.get("element_location"), fps, rate, start_frames)
                            b = _location_frames(el.get("end_time") or el.get("stop_time"), fps, rate, start_frames)
                        if a is None:
                            continue
                        if name.startswith(tag_name):
                            tag_used = True
                        for k in slot_range(a, b if b is not None else a + 1):
                            taken.add(k)
                            if is_video:
                                for c in chans:
                                    if c.get("clip_id"):
                                        video_ids.setdefault(k, set()).add(c["clip_id"])
        except PTSLError as e:
            # No playlist reading in this Pro Tools: fall back to named markers.
            log("layout: playlist elements unavailable (%s); using markers" % e)
            how = "markers"
            taken.clear()
            for m in pt.memory_locations():
                if not str(m.get("name", "")).strip():
                    continue  # the session template's unnamed markers
                a = _location_frames(m.get("start_time"), fps, rate, start_frames)
                if a is not None:
                    taken.update(slot_range(a, a + 1))
        if video_ids:
            try:
                names = pt.clip_names()
                for k, ids in video_ids.items():
                    clips[str(k)] = sorted(set(names.get(i, "") for i in ids if names.get(i)))
            except PTSLError as e:
                log("layout: clip names unavailable: %s" % e)
        emit("layout", taken=sorted(taken), clips=clips, how=how, tag_track_used=tag_used,
             session_fps=fps, checked=[n for n, _ in check])
        emit("done", failed=0)
    finally:
        pt.close()
    return 0


def cmd_tags(plan_path):
    """College tag audio onto one stereo track. Called once per playlist:
      step "first": makes the track if needed, spots `items`, then (if asked) renames the track
                    (that is, its playlist) so the next playlist can take the track's own name.
      step "select": selects only the track, ready for the app to make a new playlist (Control+\\).
      step "next":  waits for the new playlist to show (the track's name changes), names it, spots `items`.
      step "recover": if a playlist could not be made: the playlist showing is named `track` again, the
                    college tags on it are cleared, and `items` (the first schools) are spotted onto it.
    Emits item events (stage "tag_audio") and done with the track's id and name."""
    with open(plan_path, "r") as f:
        plan = json.load(f)
    step = plan.get("step") or "first"
    track = plan.get("track") or "Base College Tag Audio"
    session_dir = plan["session_dir"]
    audio_folder = os.path.join(session_dir, "Audio Files")
    expected = plan.get("expected_sessions") or []
    items = plan.get("items") or []

    pt = PTSL()
    pt.connect()
    failed = 0
    extra = {}
    try:
        pt.register()
        name = pt.session_name()
        if not name:
            raise PTSLError("No session is open in Pro Tools")
        if expected and name not in expected:
            raise PTSLError("Pro Tools has \"%s\" open, but the session folder you chose holds %s. "
                            "Nothing was changed." % (name, ", ".join(expected)))

        if step == "select":
            t = pt.select_only(plan["name"])
            emit("done", failed=0, track_id=t.get("id", ""), track=t.get("name", ""))
            return 0

        if step == "recover":
            t = pt.track_by_id(plan["track_id"])
            if t is None:
                raise PTSLError("the college tag track is gone")
            current = t.get("name")
            extra["made_playlist"] = current != plan.get("old_name")
            # Still on the playlist the last layer went on? Then that layer comes off; otherwise the new
            # (partly filled) playlist is showing and only what went on it comes off.
            if current == plan.get("old_name"):
                gone = plan.get("clear_if_same") or []
            else:
                gone = plan.get("clear_if_new") or []
            if current != track:
                try:
                    pt.rename_track(track, old=current, track_id=plan["track_id"])
                    current = track
                except PTSLError as e:
                    log("could not rename %s back to %s: %s" % (current, track, e))
            saved = pt.prepare_editing()
            try:
                for c in gone:
                    if c.get("tag_tc") and c.get("tag_end_tc"):
                        try:
                            pt.trim_head([current], c["tag_tc"], c["tag_end_tc"])
                        except PTSLError as e:
                            log("could not clear %s: %s" % (c.get("id"), e))
                    emit("item", id=c.get("id", ""), stage="tag_audio", ok=False, playlist="",
                         message="taken off again, because Pro Tools did not make a playlist for it")
            finally:
                pt.restore_editing(saved)
            track_id = plan["track_id"]
        elif step == "first":
            created = pt.ensure_stereo_track(track, after=plan.get("after") or [])
            emit("status", message=("Created stereo track %s" if created else "Using existing track %s") % track)
            current = track
            track_id = next((t.get("id", "") for t in pt.tracks() if t.get("name") == track), "")
        else:
            track_id, old = plan["track_id"], plan["old_name"]
            current = ""
            deadline = time.time() + float(plan.get("wait_seconds") or 8)
            while time.time() < deadline:
                t = pt.track_by_id(track_id)
                if t is None:
                    raise PTSLError("the college tag track is gone")
                if t.get("name") != old:
                    current = t.get("name")
                    break
                time.sleep(0.4)
            if not current:
                raise PTSLError("Pro Tools did not make a new playlist on %s" % old)
            target = plan.get("name") or current
            if target != current:
                pt.rename_track(target, old=current, track_id=track_id)
                current = target
            emit("status", message="New playlist %s" % current)

        clips = {}
        shown = plan.get("rename_to") or current  # the name this playlist ends up with
        for it in items:
            ident, path, tc = it.get("id", ""), it.get("file", ""), it.get("tag_tc", "")
            emit("status", message="College tag %s on %s at %s" % (os.path.basename(path), shown, tc))
            try:
                if not os.path.isfile(path):
                    raise PTSLError("the college tag is not in the session's Assets folder")
                ids = clips.get(path) or bring_in_audio(pt, path, audio_folder)
                clips[path] = ids
                pt.spot(ids, current, tc, what="college tag audio")
                emit("item", id=ident, stage="tag_audio", ok=True, playlist=shown,
                     message="on %s at %s" % (shown, tc))
            except PTSLError as e:
                failed += 1
                emit("item", id=ident, stage="tag_audio", ok=False, playlist=shown, message=str(e))

        rename_to = plan.get("rename_to")
        if rename_to and rename_to != current:
            pt.rename_track(rename_to, old=current, track_id=track_id)
            current = rename_to
        emit("done", failed=failed, track_id=track_id, track=current, **extra)
    finally:
        pt.close()
    return 0 if failed == 0 else 2


def main(argv):
    global _log_file
    try:
        signal.signal(signal.SIGTERM, _stop)
    except Exception:
        pass
    log_path = os.environ.get("BVF_LOG")
    if log_path:
        try:
            folder = os.path.dirname(log_path)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            _log_file = open(log_path, "a")
            log("=== %s %s" % (time.strftime("%Y-%m-%d"), " ".join(argv[1:])))
        except Exception:
            _log_file = None
    try:
        if len(argv) >= 2 and argv[1] == "probe":
            return cmd_probe()
        if len(argv) >= 3 and argv[1] == "audio":
            return cmd_audio(argv[2])
        if len(argv) >= 3 and argv[1] == "plan":
            return cmd_plan(argv[2])
        if len(argv) >= 3 and argv[1] == "finish":
            return cmd_finish(argv[2])
        if len(argv) >= 3 and argv[1] == "tags":
            return cmd_tags(argv[2])
        if len(argv) >= 3 and argv[1] == "layout":
            return cmd_layout(argv[2])
        if len(argv) >= 3 and argv[1] == "catalog":
            return cmd_catalog(argv[2])
        emit("fatal", message="usage: ptsl_helper.py probe | plan plan.json | finish plan.json | tags plan.json | layout plan.json | catalog plan.json")
        return 64
    except PTSLError as e:
        emit("fatal", message=str(e))
        return 1
    except Exception as e:  # noqa
        emit("fatal", message="Helper error: %r" % (e,))
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
