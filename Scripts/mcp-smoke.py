#!/usr/bin/env python3
"""End-to-end smoke test of RadarView's MCP server (milestone M7).

Starts `RadarView --mcp --headless`, speaks MCP over stdio as a client would, and runs two investigations against
public FMI data:

kuopio: the Kuopio case of 28 June 2009 ("large hail at Leppävirta, afternoon of 28 June 2009"):
    find_radars -> open_event fikuo 14:30-15:30Z -> find_couplets -> list_cells / cell_track
    -> render_image (reflectivity + velocity + 3D at 14:45Z) -> render_animation 14:30-15:30Z
    plus the other read-only tools and a few error cases.

trombi: the weak-signal regression of 16 August 2026 (a landspout-type vortex filmed from Tahmela, Tampere;
fikan 13:00-14:30Z; docs/test-cases.md, last row): session_status during a long open_event, column_history at
61.365 N 23.41 E against the case study's table (with its azimuth convention and edge-sensitive values), a 2x2 of
four elevations (elevation link off), VRADDH with a +-8 m/s colour range, observer annotations with the lightning
overlay, find_couplets near 61.38 N 23.45 E grouped by time step (13:40 and 13:45 cyclonic couplets in full; 13:25 broad shear), sweep_data,
a 16:9 loop with one VRADDH colour range and a 4-column contact sheet, local_wind_profile, lightning_summary and
surface_obs. Skipped cleanly when the volumes
are not cached (~/Library/Caches/RadarView/volumes/fmi/fikan/20260816HHMM_fikan_PVOL.h5) and FMI cannot be reached;
the lightning and observation steps are skipped when FMI cannot be reached.

    Scripts/mcp-smoke.py [--binary PATH] [--output DIR] [--quick] [--case kuopio|trombi|all]

Prints a transcript summary; the full JSON-RPC transcript is written to DIR/transcript.jsonl, inline images to
DIR/inline-*.png|jpg. Exit status 0 when every step behaved as expected.
"""

import argparse
import base64
import json
import math
import os
import shutil
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class Client:
    def __init__(self, argv, transcript):
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.transcript = transcript
        self.next_id = 1
        self.progress = {}
        self.responses = {}
        self.arrived = {}
        self.stderr_lines = []
        threading.Thread(target=self._drain_stderr, daemon=True).start()

    def _drain_stderr(self):
        for line in self.proc.stderr:
            self.stderr_lines.append(line.decode("utf-8", "replace").rstrip())

    def _send(self, message):
        line = json.dumps(message, ensure_ascii=False)
        assert "\n" not in line
        self.transcript.write(json.dumps({"dir": "out", "msg": message}, ensure_ascii=False) + "\n")
        self.proc.stdin.write(line.encode() + b"\n")
        self.proc.stdin.flush()

    def notify(self, method, params=None):
        self._send({"jsonrpc": "2.0", "method": method, **({"params": params} if params is not None else {})})

    def send_request(self, method, params=None):
        """Sends a request without waiting; `wait(id)` collects its response."""
        rid = self.next_id
        self.next_id += 1
        params = dict(params or {})
        params.setdefault("_meta", {})["progressToken"] = f"p{rid}"
        self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        return rid

    def request(self, method, params=None, timeout=1800):
        return self.wait(self.send_request(method, params), timeout)

    def wait(self, rid, timeout=1800):
        """Reads messages until the response to `rid` (responses to other requests are kept for their wait)."""
        if rid in self.responses:
            return self.responses.pop(rid)
        deadline = time.time() + timeout
        while time.time() < deadline:
            raw = self.proc.stdout.readline()
            if not raw:
                raise RuntimeError("server closed stdout; stderr:\n" + "\n".join(self.stderr_lines[-20:]))
            msg = json.loads(raw)
            logged = msg
            if "result" in msg and isinstance(msg["result"], dict):
                # Keep the transcript readable: image data shortened.
                logged = json.loads(json.dumps(msg))
                for block in logged["result"].get("content", []):
                    if block.get("type") == "image":
                        block["data"] = f"<{len(block['data'])} base64 chars>"
            self.transcript.write(json.dumps({"dir": "in", "msg": logged}, ensure_ascii=False) + "\n")
            if msg.get("method") == "notifications/progress":
                token = msg["params"].get("progressToken")
                self.progress.setdefault(token, []).append(msg["params"])
                continue
            if "method" in msg:
                continue
            if msg.get("id") == rid:
                return msg
            self.responses[msg.get("id")] = msg
        raise TimeoutError(f"request {rid}")

    def call(self, name, arguments=None, timeout=1800):
        started = time.time()
        msg = self.request("tools/call", {"name": name, "arguments": arguments or {}}, timeout=timeout)
        elapsed = time.time() - started
        if "error" in msg:
            return None, msg["error"], elapsed
        return msg["result"], None, elapsed

    def close(self):
        try:
            self.proc.stdin.close()
        except BrokenPipeError:
            pass
        try:
            return self.proc.wait(timeout=60)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return -9


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default=None)
    ap.add_argument("--output", default=None)
    ap.add_argument("--quick", action="store_true", help="skip the animations")
    ap.add_argument("--case", choices=["kuopio", "trombi", "all"], default="all")
    args = ap.parse_args()

    binary = args.binary
    if binary is None:
        for config in ("release", "debug"):
            candidate = ROOT / ".build-mcp" / "out" / "Products" / config.capitalize() / "RadarView"
            if candidate.exists():
                binary = str(candidate)
                break
    if binary is None:
        sys.exit("build RadarView first (swift build -c release --scratch-path .build-mcp --product RadarView) or pass --binary")
    out = Path(args.output or (ROOT / ".build-mcp" / "mcp-smoke")).resolve()
    out.mkdir(parents=True, exist_ok=True)

    transcript = open(out / "transcript.jsonl", "w", encoding="utf-8")
    # Saved events go to a fresh folder in the output, never the user's (Application Support/RadarView/Events).
    saved_events = out / "saved-events"
    if saved_events.exists():
        shutil.rmtree(saved_events)   # files and any subfolders a previous run left
    os.environ["RADARVIEW_SAVED_EVENTS_DIR"] = str(saved_events)
    client = Client([binary, "--mcp", "--headless", "--output-dir", str(out)], transcript)
    failures = []
    images = []

    def check(condition, what):
        print(("  ok   " if condition else "  FAIL ") + what)
        if not condition:
            failures.append(what)

    def step(name, arguments=None, expect_error=False, timeout=1800):
        result, error, elapsed = client.call(name, arguments, timeout)
        print(f"\n> {name} {json.dumps(arguments or {}, ensure_ascii=False)[:160]}  ({elapsed:.1f} s)")
        if error:
            print(f"  protocol error {error}")
            check(False, f"{name}: protocol error")
            return None
        text = next((b["text"] for b in result["content"] if b["type"] == "text"), "")
        print("  " + text.split("\n\n")[0][:600])
        for n, block in enumerate(b for b in result["content"] if b["type"] == "image"):
            ext = "png" if block["mimeType"] == "image/png" else "jpg"
            path = out / f"inline-{name}-{client.next_id - 1}-{n}.{ext}"
            path.write_bytes(base64.b64decode(block["data"]))
            images.append(str(path))
            print(f"  image {block['mimeType']} {len(block['data']) * 3 // 4} bytes -> {path}")
        progress = client.progress.get(f"p{client.next_id - 1}", [])
        if progress:
            print(f"  {len(progress)} progress notification(s), last: {progress[-1].get('message', '')[:100]}")
        check(bool(result.get("isError")) == expect_error, f"{name}: {'error expected' if expect_error else 'succeeded'}")
        return result.get("structuredContent")

    init = client.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                         "clientInfo": {"name": "mcp-smoke", "version": "1"}})
    client.notify("notifications/initialized")
    info = init["result"]["serverInfo"]
    print(f"server {info['name']} {info['version']}, protocol {init['result']['protocolVersion']}, "
          f"instructions {len(init['result'].get('instructions', ''))} chars")
    tools = client.request("tools/list")["result"]["tools"]
    print(f"{len(tools)} tools: " + ", ".join(t["name"] for t in tools))
    check(len(tools) >= 25, "tools/list lists every tool")
    # The budget that matters is Claude Code's: with tool search on "auto" it defers MCP tools once their
    # definitions exceed 10 % of the context window (20k tokens of a 200k window, shared with other servers);
    # 64 KB of JSON is about 16k tokens. Per tool, Claude Code cuts a description at 4,096 characters; full tool
    # names (mcp__<server>__<tool>) are kept within 64 characters, the strictest name limit clients apply.
    check(len(json.dumps(tools)) < 64_000, f"tool list is compact ({len(json.dumps(tools))} bytes, budget 64,000)")
    check(all(len(t["description"]) <= 4096 for t in tools), "every tool description fits 4,096 characters")
    check(all(len("mcp__radarview__" + t["name"]) <= 64 for t in tools), "every full tool name fits 64 characters")
    prompt = client.request("prompts/get", {"name": "investigate_report",
                                            "arguments": {"place": "Leppävirta", "time": "28 June 2009 afternoon (EEST)"}})
    check("result" in prompt and "UTC" in prompt["result"]["messages"][0]["content"]["text"], "investigate_report prompt renders")

    if args.case in ("trombi", "all"):
        run_trombi(client, check, step, out, quick=args.quick)
    if args.case == "trombi":
        return finish(client, transcript, check, failures, images, out)

    # Errors are readable sentences: an unknown place asks for lat/lon. Leppävirta is in the gazetteer once it
    # carries the Maanmittauslaitos names (fikuo nearest); before that it was an error asking for lat/lon too.
    step("find_radars", {"place": "Xqzvillebrook"}, expect_error=True)
    lepp = client.call("find_radars", {"place": "Leppävirta"})[0] or {}
    lepp_text = next((b["text"] for b in lepp.get("content", []) if b.get("type") == "text"), "")
    check(("fikuo" in lepp_text and not lepp.get("isError")) or (lepp.get("isError") and "lat" in lepp_text),
          f"find_radars Leppävirta: fikuo nearest, or lat/lon asked for ({lepp_text[:90]})")
    # Shared place names: settled by radar coverage, or the candidates returned (region, country, nearest radar).
    york = client.call("find_radars", {"place": "York", "source": "fmi"})[0]
    check(york is not None and york.get("isError") and len((york.get("structuredContent") or {}).get("candidates", [])) >= 2,
          "find_radars York (FMI only): no radar in reach, candidates listed")
    if york:
        print("  " + york["content"][0]["text"].replace("\n", "\n  ")[:600])
    moore = step("find_radars", {"place": "Moore, OK", "radius_km": 100})
    check(bool(moore) and "Oklahoma" in moore["place"]["name"] and any(r["site"] == "ktlx" for r in moore["radars"]),
          "find_radars Moore, OK: Moore, Oklahoma, KTLX listed")
    valencia = step("find_radars", {"place": "Valencia", "radius_km": 100})
    check(bool(valencia) and "Spain" in valencia["place"]["name"], "find_radars Valencia: Spain's (a Spanish radar covers it)")
    if valencia:
        print(f"  Valencia -> {valencia['place']['name']}; also {[p['country'] for p in valencia['place']['other_places_with_this_name']]}")
    toledo = client.call("find_radars", {"place": "Toledo"})[0]
    check(toledo is not None and toledo.get("isError") and "Ohio" in toledo["content"][0]["text"]
          and "Spain" in toledo["content"][0]["text"], "find_radars Toledo: Ohio and Spain both covered, candidates listed")
    step("render_image", {}, expect_error=True)
    escaped = client.call("render_image", {"filename": "../escape.png"})
    check(escaped[0] is not None and escaped[0].get("isError"), "a filename outside the output folder is refused")

    # 1. Radars for Leppävirta (62.49 N, 27.79 E), 28 June 2009 afternoon: 15:00 EEST = 12:00 UTC.
    radars = step("find_radars", {"lat": 62.49, "lon": 27.79, "time": "2009-06-28T12:00Z", "radius_km": 250})
    if radars:
        names = [r["site"] for r in radars.get("radars", [])]
        check("fikuo" in names, "find_radars lists Kuopio (fikuo)")
    step("list_volumes", {"site": "fikuo", "start": "2009-06-28T14:30Z", "end": "2009-06-28T15:30Z"})

    # 2. Load.
    event = step("open_event", {"sites": ["fikuo"], "start": "2009-06-28T14:30Z", "end": "2009-06-28T15:30Z"}, timeout=1800)
    if event:
        loaded = event["radars"][0].get("loaded", 0)
        check(loaded >= 10, f"open_event loaded {loaded} volumes")
        print("  scan types: " + json.dumps(event["radars"][0].get("scan_types"))[:300])
    step("session_status")
    sweeps = step("sweep_summary", {"time": "2009-06-28T14:45Z"})
    if sweeps:
        grades = [(s["sweep"], s["elevation_deg"], s["dealiasing"]["grade"]) for s in sweeps["sweeps"] if "grade" in s.get("dealiasing", {})]
        print(f"  dealiasing grades: {grades}; totals {sweeps.get('dealiasing_grades')}; chain {sweeps.get('dealias_chain')}")
        check(len(grades) > 0, "sweep_summary reports dealiasing grades")

    # 3. Cells: the supercell north of Kuopio at 14:45 and its track.
    cells = step("list_cells", {"time": "2009-06-28T14:45Z", "max_cells": 5})
    track_id, core = None, {"lat": 63.40, "lon": 27.29}
    check(bool(cells and cells["cells"]), f"list_cells lists cells at 14:45 ({len((cells or {}).get('cells') or [])})")
    if cells and cells["cells"]:
        c = cells["cells"][0]
        track_id, core = c["track_id"], c["max_dbz_at"]
        print(f"    top cell: {c['max_dbz']} dBZ at {c['max_dbz_height_km_msl']} km, at {c['max_dbz_at']}, VIL {c['vil_kg_m2']}, "
              f"VILD {c['vild_g_m3']}, POH {c['poh']}, tops {c['echo_tops_km_msl']}, motion {c.get('track', {}).get('motion')}, track {track_id}")
        print(f"    freezing level: {cells['freezing_level']}")
        check(c["max_dbz"] >= 55, "the strongest cell at 14:45 exceeds 55 dBZ")
    positions = {}
    if track_id is not None:
        track = step("cell_track", {"track_id": track_id})
        if track:
            for p in track["points"]:
                positions[p["time"][11:16]] = p["centroid"]
                print(f"    {p['time'][11:16]} {p['max_dbz']:5.1f} dBZ at {p['max_dbz_height_km_msl']:4.1f} km  VIL {p['vil_kg_m2']:5.1f}  "
                      f"VILD {p['vild_g_m3']:4.2f}  tops {p['echo_tops_km_msl']}  at {p['centroid']}")
            for t in track["trends"]:
                print("    trend: " + t)
            check(any("descent" in t.lower() for t in track["trends"]), "cell_track reports a core descent")
    # (lat, lon) at 14:55, where the earlier caliper measurement was made.
    at1455 = positions.get("14:55", {"lat": 63.351, "lon": 27.336})

    # 4. Couplets around the storm.
    couplets = step("find_couplets", {"lat": at1455["lat"], "lon": at1455["lon"], "radius_km": 30, "min_vrot_ms": 5, "max_results": 12,
                                      "group_by": "none"})
    if couplets:
        for c in couplets["couplets"]:
            print(f"    {c['time'][11:16]} s{c['sweep']} {c['elevation_deg']}° {c['gate_length_m']:.0f} m Vrot {c['vrot_ms']} ΔV {c['delta_v_ms']} "
                  f"sep {c['separation_km']} km h {c['beam_height_km_msl']} km {c['sense']} grade {c['dealiasing_grade']} "
                  f"gates {c['outbound_gate']}/{c['inbound_gate']} {c['reliability']}: "
                  f"{'; '.join(f[:48] for f in c['flags'])}")
        for p in couplets["peak_per_time"]:
            a, r, m = p.get("strongest") or {}, p.get("strongest_rotation") or {}, p.get("strongest_moderate_or_higher") or {}
            print(f"    {p['time'][11:16]}  max ΔV/2 {a.get('half_delta_v_ms')} ({a.get('sense')} {a.get('elevation_deg')}°/{a.get('gate_length_m')} m {a.get('reliability')})  "
                  f"rotation {r.get('vrot_ms')} ({r.get('elevation_deg')}° {r.get('sense')} {r.get('reliability')})  "
                  f"moderate+ {m.get('vrot_ms')} ({m.get('elevation_deg')}° {m.get('sense')})")
        # Rotation only when cyclonic/anticyclonic: radial-shear pairs carry no Vrot.
        check(bool(couplets["couplets"]) and all((c["vrot_ms"] is None) != c["rotation"] for c in couplets["couplets"]),
              f"Vrot is given exactly for the rotational couplets ({len(couplets['couplets'])} couplets)")
        # At 14:55 on the 0.3° sweeps: a plausible ΔV/2 (about 7–13 m/s, convergent, since the reader drops the
        # fill rays that once made a 21 m/s artefact), and flags that say how far to trust it. The list is ranked by
        # reliability first, so 14:55 is asked for on its own.
        only1455 = client.call("find_couplets", {"lat": at1455["lat"], "lon": at1455["lon"], "radius_km": 30, "min_vrot_ms": 5,
                                                 "start": "2009-06-28T14:55Z", "end": "2009-06-28T14:55Z", "max_results": 30,
                                                 "group_by": "none"})[0]
        window = (only1455 or {}).get("structuredContent") or {}
        check((window.get("continuity_volumes_outside_window") or 0) >= 1 and bool(window.get("couplets"))
              and all((c.get("other_volumes_loaded_15min") or 0) >= 1 for c in window.get("couplets", [])),
              f"a one-volume window checks continuity against the loaded volumes around it "
              f"({window.get('continuity_volumes_outside_window')} outside the window, {len(window.get('couplets') or [])} couplets)")
        near = [c for c in window.get("couplets", [])
                if c["time"][11:16] == "14:55" and c["elevation_deg"] < 1]
        # Prefer the 500 m sweep: the 125 m dual-PRF 0.3° sweeps are noisy (flagged low).
        coarse = [c for c in near if c["gate_length_m"] >= 250]
        best = max(coarse or near, key=lambda c: c["half_delta_v_ms"], default=None)
        check(best is not None and 3 <= best["half_delta_v_ms"] <= 30,
              f"a 0.3° velocity pair at 14:55 with a plausible ΔV/2 ({best and best['half_delta_v_ms']} m/s, {best and best['sense']}, "
              f"{best and best['gate_length_m']} m gates, grade {best and best['dealiasing_grade']})")
        check(best is not None and bool(best["flags"]) and (best["rotation"] or any("not rotation" in f for f in best["flags"])),
              f"that pair is flagged ({best and best['reliability']}: {best and best['flags'][:2]})")

    # 5. Point products at the 14:45 core.
    step("probe", {"lat": core["lat"], "lon": core["lon"], "time": "2009-06-28T14:45Z"})
    # B − A at the core: 2.0° minus 1.5° reflectivity (overlapping beams), both gates listed and the difference theirs.
    pair = step("probe", {"lat": core["lat"], "lon": core["lon"], "time": "2009-06-28T14:45Z", "quantities": ["DBZH"],
                          "elevation": 1.5, "difference": {"elevation": 2}})
    diff = (pair or {}).get("difference") or {}
    da, db = diff.get("a") or {}, diff.get("b") or {}
    numbers = all(isinstance(x, (int, float)) for x in (da.get("value"), db.get("value"), diff.get("b_minus_a")))
    check(numbers and da.get("sweep") != db.get("sweep") and abs((da.get("elevation_deg") or 0) - 1.5) < 0.1
          and abs((db.get("elevation_deg") or 0) - 2) < 0.1
          and abs(diff["b_minus_a"] - (db["value"] - da["value"])) <= 0.02 and diff.get("units") == "dBZ"
          and (diff.get("text") or "").startswith("B − A") and None not in (da.get("beam_centre_km_msl"), db.get("beam_centre_km_msl"))
          and bool(da.get("scan_time")) and bool(db.get("scan_time")),
          f"probe difference DBZH {db.get('elevation_deg')}° − {da.get('elevation_deg')}° = {diff.get('b_minus_a')} "
          f"({diff.get('text') or diff.get('not_comparable')})")
    # 1.5° over the lowest (0.3°) at 59 km: the beams do not overlap (gap about 0.3 km), so no number, both values kept.
    layers = step("probe", {"lat": core["lat"], "lon": core["lon"], "time": "2009-06-28T14:45Z", "quantities": ["DBZH"],
                            "difference": {"elevation": 1.5}})
    layers = (layers or {}).get("difference") or {}
    check("b_minus_a" in layers and layers["b_minus_a"] is None and "do not overlap" in (layers.get("not_comparable") or "")
          and all(isinstance((layers.get(k) or {}).get("value"), (int, float)) for k in ("a", "b")),
          f"probe difference between beams that do not overlap is refused ({layers.get('not_comparable')})")
    # Across units: no number, the reason, and both values still there.
    mixed = step("probe", {"lat": core["lat"], "lon": core["lon"], "time": "2009-06-28T14:45Z", "quantities": ["DBZH"],
                           "difference": {"quantity": "VRADDH"}})
    mixed = (mixed or {}).get("difference") or {}
    check("b_minus_a" in mixed and mixed["b_minus_a"] is None and "different units" in (mixed.get("not_comparable") or "")
          and isinstance((mixed.get("a") or {}).get("value"), (int, float)),
          f"probe difference across units is refused with A's value kept ({mixed.get('not_comparable')})")
    profile = step("vertical_profile", {"lat": core["lat"], "lon": core["lon"], "time": "2009-06-28T14:45Z"})
    if profile:
        for level in profile["levels"]:
            print(f"    {level['elevation_deg']:5.1f}° {level['beam_bottom_km_msl']:5.2f}–{level['beam_top_km_msl']:5.2f} km  {level['values']}")
        print(f"    products {profile['products']}")
    section = step("cross_section_data", {"through": {"lat": core["lat"], "lon": core["lon"], "bearing_deg": 65, "length_km": 50},
                                          "time": "2009-06-28T14:45Z", "columns": 40, "rows": 30})
    if section:
        check(section["maximum"] and section["maximum"]["value"] >= 50, f"section maximum {section['maximum']}")
    step("vad_profile", {"time": "2009-06-28T14:45Z"})
    step("data_quality_notes", {"lat": core["lat"], "lon": core["lon"], "time": "2009-06-28T14:45Z"})

    # 6. Images: reflectivity + velocity + 3D (+ section) at 14:45.
    view = {
        "protocol": 2,
        "time": "2009-06-28T14:45Z",
        "viewports": [
            {"index": 0, "content": "ppi", "quantity": "DBZH", "elevation": 0.3, "camera": {"lat": core["lat"] - 0.05, "lon": core["lon"], "range_km": 35}},
            {"index": 1, "content": "ppi", "quantity": "VRADDH", "elevation": 0.3},
            {"index": 2, "content": "3d", "quantity": "DBZH",
             "volume3d": {"preset": "cores", "region": {"lat": core["lat"], "lon": core["lon"], "half_size_km": 25, "top_km": 14}}},
            {"index": 3, "content": "section", "quantity": "DBZH",
             "section": {"through": {"lat": core["lat"], "lon": core["lon"], "bearing_deg": 65, "length_km": 50}, "top_km": 14}},
        ],
        "cursor": {"lat": core["lat"], "lon": core["lon"]},
    }
    rendered = step("render_image", {"view": view, "width": 1800, "height": 1400, "filename": "kuopio-20090628-1445-quad.png"})
    if rendered:
        print("    viewports: " + " | ".join(rendered["viewports"]))
        print("    notes: " + "; ".join(rendered["notes"]))
        check(os.path.exists(rendered["path"]), "render_image saved the PNG")
        check(not rendered["notes"], "every viewport shows data")
    state = step("get_view_state")
    if state:
        print("    " + json.dumps([(v["content"], v.get("quantity"), v.get("title")) for v in state["viewports"]], ensure_ascii=False)[:600])

    # 7. Loop.
    if not args.quick:
        loop = step("render_animation", {"view": {"protocol": 1, "viewports": [{"index": 0, "quantity": "DBZH", "elevation": 0.3,
                                                                                "camera": {"lat": 63.3, "lon": 27.4, "range_km": 50}}]},
                                         "start": "2009-06-28T14:30Z", "end": "2009-06-28T15:30Z", "format": "gif", "fps": 3})
        if loop:
            check(os.path.exists(loop["path"]) and os.path.exists(loop["contact_sheet"]), "render_animation saved the GIF and contact sheet")
            print(f"    {loop['frames']} frames, {loop['bytes']} bytes, sheet {loop['contact_sheet']}")

    # 8. Multi-radar: the two nearest radars to Leppävirta with data, in the multi-radar layout (composite).
    multi = step("open_event", {"lat": 62.49, "lon": 27.79, "max_radars": 2,
                                "start": "2009-06-28T14:40Z", "end": "2009-06-28T14:50Z"})
    if multi:
        loaded = [(r["site"], r.get("loaded", 0)) for r in multi["radars"]]
        print(f"    radars: {loaded}")
        check(sum(1 for _, n in loaded if n > 0) == 2, "open_event by place loaded two radars")
        comp = step("render_image", {"view": {"protocol": 9, "time": "2009-06-28T14:45Z"}, "width": 1600, "height": 1200,
                                     "filename": "multi-radar-1445.png"})
        if comp:
            print("    viewports: " + " | ".join(comp["viewports"]))
            print("    notes: " + "; ".join(comp["notes"]))
        step("run_command", {"name": "next_composite_method"})

    # 9. Saved events: the Kuopio load and its quad view saved under a name (step 6 left that view; the multi-radar
    # load replaced the data since), a second save under the same name refused, then opened again by name.
    if event:
        step("open_event", {"sites": ["fikuo"], "start": "2009-06-28T14:30Z", "end": "2009-06-28T15:30Z"})
        saved = step("set_view_state", {**view, "time": "2009-06-28T14:50Z", "save_as": "Kuopio smoke"})
        check(bool(saved) and (saved.get("saved_event") or {}).get("name") == "Kuopio smoke", "set_view_state save_as saved the event")
        before = (saved or {}).get("view") or {}
        step("set_view_state", {"protocol": 1, "save_as": "kuopio SMOKE"}, expect_error=True)
        status = step("session_status")
        names = [e["name"] for e in ((status or {}).get("saved_events") or {}).get("newest", [])]
        check(names == ["Kuopio smoke"], f"session_status lists the saved event ({names})")
        step("open_event", {"lat": 62.49, "lon": 27.79, "max_radars": 2, "start": "2009-06-28T14:40Z", "end": "2009-06-28T14:50Z"})
        reopened = step("open_event", {"saved": "Kuopio smoke"})
        # view_applied: true only when the event has a view (has_view) and every part of it was applied; each part
        # refused or left out is listed in view_notes (which may also carry information while view_applied stays true).
        came_back = (reopened or {}).get("saved_event") or {}
        check(bool(reopened) and came_back.get("has_view") is True and came_back.get("view_applied") is True
              and came_back.get("view_notes") == [] and reopened["radars"][0].get("loaded", 0) >= 10,
              f"open_event saved: the radars, span and the whole view come back (has_view {came_back.get('has_view')}, "
              f"view_applied {came_back.get('view_applied')}, view_notes {came_back.get('view_notes')})")
        if reopened:
            print("    view notes: " + json.dumps(reopened["saved_event"].get("view_notes"), ensure_ascii=False)[:400])
        back = step("get_view_state")
        if back:
            def shape(state):
                return (state.get("layout"), str(state.get("time"))[:16],
                        [(v["content"], v.get("quantity"), v.get("elevation")) for v in state.get("viewports", [])])
            check(shape(back) == shape(before) and shape(back)[1] == "2009-06-28T14:50",
                  f"the saved view is back ({shape(back)}; saved {shape(before)})")
        step("open_event", {"saved": "No such event"}, expect_error=True)
        files = sorted(p.name for p in saved_events.glob("*.json"))
        check(files == ["Kuopio smoke.json"], f"one saved-event file in the smoke folder ({files})")

    step("close_session")
    finish(client, transcript, check, failures, images, out)


def finish(client, transcript, check, failures, images, out):
    status = client.close()
    transcript.close()
    check(status == 0, f"server exited cleanly on stdin EOF (status {status})")
    print("\nserver stderr (last lines):\n  " + "\n  ".join(client.stderr_lines[-12:]))
    print("\ninline images:\n  " + "\n  ".join(images))
    print(f"\ntranscript: {out / 'transcript.jsonl'}")
    print(f"\n{'PASSED' if not failures else 'FAILED'}: {len(failures)} failure(s)" + ("" if not failures else ": " + "; ".join(failures)))
    sys.exit(0 if not failures else 1)


TROMBI_CACHE = Path.home() / "Library" / "Caches" / "RadarView" / "volumes" / "fmi" / "fikan"


def fmi_reachable():
    try:
        request = urllib.request.Request("https://opendata.fmi.fi/wfs?service=WFS&request=GetCapabilities", method="HEAD",
                                         headers={"User-Agent": "RadarView/0.2.1"})
        with urllib.request.urlopen(request, timeout=8):
            return True
    except Exception:
        return False


def run_trombi(client, check, step, out, quick=False):
    """The weak-signal regression: fikan, 16 Aug 2026 (docs/test-cases.md)."""
    print("\n=== trombi, fikan 2026-08-16 13:00-14:30Z ===")
    times = [f"{h:02d}{m:02d}" for h in (13, 14) for m in range(0, 60, 5) if (h, m) <= (14, 30)]
    cached = [t for t in times if (TROMBI_CACHE / f"20260816{t}_fikan_PVOL.h5").exists()]
    network = fmi_reachable()
    if len(cached) < len(times) and not network:
        print(f"  SKIP: {len(cached)} of {len(times)} fikan volumes cached and FMI open data cannot be reached")
        return
    print(f"  {len(cached)} of {len(times)} volumes cached; FMI {'reachable' if network else 'not reachable'}")
    S = "2026-08-16T"

    # 9. Status answers within 1 s while a long open_event (wait=all) holds the one-at-a-time gate.
    rid = client.send_request("tools/call", {"name": "open_event", "arguments": {
        "sites": ["fikan"], "start": S + "13:00Z", "end": S + "14:30Z", "wait": "all"}})
    time.sleep(1.5)
    t0 = time.time()
    status = client.request("tools/call", {"name": "session_status", "arguments": {}}, timeout=60)
    status_s = time.time() - t0
    event_done = rid in client.responses
    load = (status.get("result", {}).get("structuredContent") or {}).get("load") or {}
    print(f"\n> session_status during open_event: {status_s:.2f} s; load {json.dumps(load)[:300]}")
    if event_done:
        # Every volume cached: the load ended before session_status was asked, so neither claim was exercised.
        print(f"  not tested: open_event had finished within 1.5 s, so session_status ({status_s:.2f} s) did not run beside "
              "a load, and the running load was not reported")
    else:
        check(status_s < 1.0, f"session_status answers within 1 s during open_event ({status_s:.2f} s)")
        check(load.get("state") == "running", "session_status reports the running load (volumes, MB, ETA)")
    event = client.wait(rid, timeout=1800)["result"]
    print("  open_event: " + next(b["text"] for b in event["content"] if b["type"] == "text").split("\n\n")[0][:500])
    radar = (event.get("structuredContent") or {}).get("radars", [{}])[0]
    check(radar.get("loaded", 0) >= 18, f"open_event loaded {radar.get('loaded')} volumes")
    check(any(t.startswith(S + "13:20") for t in radar.get("high_nyquist_low_sweep_volumes", [])),
          f"open_event marks 13:20 as carrying a high-Nyquist low sweep ({radar.get('high_nyquist_low_sweep_volumes')})")
    listed = step("list_volumes", {"site": "fikan", "start": S + "13:00Z", "end": S + "14:30Z"})
    if listed:
        check(any(t.startswith(S + "13:20") for t in listed.get("high_nyquist_low_sweep_volumes", [])),
              "list_volumes marks the 13:20 volume (cached) as high-Nyquist")

    # 3. Column history: the case study's table (column.py: max DBZH of gate centres within 3 km, 4/3 earth).
    column = step("column_history", {"lat": 61.365, "lon": 23.41, "radius_km": 3, "start": S + "13:10Z", "end": S + "13:40Z",
                                      "image": True, "filename": "trombi-column-1310-1340.png"})
    if column:
        for row in column["table"]:
            print(f"    {row['elevation_deg']:4.1f}° {row['gate_length_m']:3.0f} m {row['beam_height_km_msl']:4.1f} km: {row['values']}")
        # The report's table (index.html, from column.py): 13:10, 13:15, 13:20, 13:25, 13:30 and 13:40 (13:35 left
        # out) at 0.8, 2.3, 4.1 and 5.3 km. column.py takes ray i as [i, i+1]°; fikan's measured ray azimuths (ODIM
        # startazA/stopazA) are centred 0.44° counter-clockwise of that, which moves weak, patchy echo across the
        # circle's edge: with the measured azimuths strong echo (>= 30 dBZ) agrees, with azimuths=nominal every value.
        report_times = ["13:10", "13:15", "13:20", "13:25", "13:30", "13:40"]
        expected = {(0.3, 500): [17, 19, 17, 47, 53, 41], (1.5, 500): [19, -1, 31, 46, 45, 43],
                    (3.0, 500): [17, 22, 44, 49, 51, 53], (4.0, 250): [5, 38, 48, 45, 49, 48]}

        def compare(result, tolerance, strong_only):
            index = [next((k for k, t in enumerate(result["times"]) if t[11:16] == want), None) for want in report_times]
            for (el, gate), want in expected.items():
                row = next((r for r in result["table"] if r["elevation_deg"] == el and r["gate_length_m"] == gate), None)
                got = [row["values"][k] if row and k is not None and k < len(row["values"]) else None for k in index]
                within = [g is not None and abs(g - w) <= tolerance for g, w in zip(got, want)]
                ok = all(w_ok for w_ok, w in zip(within, want) if w >= 40 or not strong_only)
                print(f"    {el}° report {want} RadarView {[None if g is None else round(g) for g in got]}: "
                      f"{sum(within)} of {len(want)} within {tolerance} dB")
                check(ok, f"column_history ({result['azimuths'][:8]}) {el}° ({row and row['beam_height_km_msl']} km) ≈ report "
                          f"{'where >= 40 dBZ' if strong_only else 'everywhere'}")

        compare(column, 3, strong_only=True)
        convention = column.get("azimuth_convention") or {}
        print(f"    azimuth convention: {convention.get('used')}, measured - nominal {convention.get('measured_minus_nominal_deg')} deg")
        check(convention.get("used") == "measured" and abs((convention.get("measured_minus_nominal_deg") or 0) + 0.44) < 0.05,
              "column_history states the measured convention and fikan's -0.44 deg offset")
        # The default detail sums the edge values up (edge.values only with detail "full"); the table flags each.
        edge = column.get("edge") or {}
        print(f"    edge-sensitive: {edge.get('count')} value(s) {edge.get('first')} to {edge.get('last')}, "
              f"value - inner {edge.get('value_minus_inner')}, {edge.get('inner_none')} with none inside")
        k20 = next((k for k, t in enumerate(column["times"]) if t.startswith(S + "13:20")), None)
        flagged = [r for r in column["table"] if k20 is not None and r["elevation_deg"] < 0.5
                   and k20 < len(r.get("edge_sensitive") or []) and r["edge_sensitive"][k20] and (r["values"][k20] or 0) >= 30]
        check(bool(flagged) and "values" not in edge and (edge.get("count") or 0) >= 1 and edge.get("first", "") <= S + "13:20",
              "the 13:20Z lowest-beam value (>= 30 dBZ, measured azimuths) is flagged edge-sensitive (table; edge in short)")
        first = column.get("first_echo_aloft") or {}
        print(f"    first echo aloft (measured azimuths): {first.get('text')}")
        check(first.get("time", "").startswith(S + "13:15") and (first.get("lowest_beam_time") or "") >= S + "13:20",
              "first echo aloft at 13:15Z, then at the lowest beam (13:20Z measured; the report has 13:25Z)")
        nominal = step("column_history", {"lat": 61.365, "lon": 23.41, "radius_km": 3, "start": S + "13:10Z", "end": S + "13:40Z",
                                          "azimuths": "nominal"})
        if nominal:
            check((nominal.get("azimuth_convention") or {}).get("used") == "nominal", "azimuths=nominal says so")
            compare(nominal, 1, strong_only=False)
            first = nominal.get("first_echo_aloft") or {}
            print(f"    first echo aloft (nominal azimuths): {first.get('text')}")
            check(first.get("time", "").startswith(S + "13:15") and (first.get("lowest_beam_time") or "").startswith(S + "13:25"),
                  "with the report's ray convention: first echo aloft at 13:15Z, at the lowest beam at 13:25Z")

    # 2. Four elevations in a 2x2 in one call, from the default linked state: the elevation link goes off, with a note.
    step("set_view_state", {"links": {"elevation": True}})
    quad = step("set_view_state", {"layout": "twoByTwo", "time": S + "13:30Z", "viewports": [
        {"index": i, "content": "ppi", "quantity": "DBZH", "elevation": e} for i, e in enumerate([0.3, 0.7, 1.5, 3.0])]})
    if quad:
        elevations = [v.get("elevation") for v in quad["view"]["viewports"]]
        print(f"    elevations {elevations}, links {quad['view']['links']}, notes {quad['notes']}")
        check(len(set(elevations)) == 4, "2x2 shows four elevations")
        check(quad["view"]["links"]["elevation"] is False and any("elevation link" in n for n in quad["notes"]),
              "links.elevation = false, with a note")

    # 1. VRADDH at 13:30, 0.3°, colours ±8 m/s: the convergence line through Tottijärvi–Narva.
    boundary = step("render_image", {"layout": "single", "view": {
        "time": S + "13:30Z", "colour_range": {"quantity": "VRADDH", "min": -8, "max": 8}, "overlays": {"labels": "dense"},
        "viewports": [{"index": 0, "content": "ppi", "quantity": "VRADDH", "elevation": 0.3,
                       "camera": {"lat": 61.37, "lon": 23.42, "range_km": 22}}]},
        "width": 1400, "height": 1200, "filename": "trombi-1330-vraddh-pm8.png"})
    if boundary:
        print(f"    colour ranges {boundary['colour_ranges']}")
        r = boundary["colour_ranges"][0] or {}
        check(r.get("min") == -8 and r.get("max") == 8 and r.get("source") == "set", "render_image states the ±8 m/s range it used")
    adaptive = step("set_view_state", {"colour_range": {"quantity": "VRADDH", "clear": True}})
    if adaptive:
        r = adaptive["view"]["viewports"][0].get("colour_range") or {}
        print(f"    with the override cleared: {r}")
        check(r.get("source") == "adaptive", f"clearing the VRADDH override goes back to the adaptive range ({r.get('source')})")

    # 6 and 7. Observer geometry from Tahmela on the 0.3° PPI at 13:40, a 60 km view with dense labels.
    overlays = {"labels": "dense"}
    if network:
        overlays["lightning"] = {"on": True, "window_minutes": 2.5, "age_colours": True}
    tahmela = step("render_image", {"layout": "single", "view": {
        "time": S + "13:40Z", "overlays": overlays,
        "viewports": [{"index": 0, "content": "ppi", "quantity": "DBZH", "elevation": 0.3,
                       "camera": {"lat": 61.40, "lon": 23.55, "range_km": 30}}],
        "annotations": {"clear": True, "add": [
            {"type": "point", "id": "tahmela", "lat": 61.497, "lon": 23.725, "label": "Tahmela (observer)", "colour": "yellow"},
            {"type": "rays", "id": "sight", "lat": 61.497, "lon": 23.725, "bearings_deg": [215, 229, 248], "length_km": 50, "colour": "yellow"},
            {"type": "rings", "id": "rings", "lat": 61.497, "lon": 23.725, "radii_km": [10, 20, 30], "colour": "cyan"},
            {"type": "text", "id": "line", "lat": 61.365, "lon": 23.41, "label": "convergence line (13:30Z)"}]}},
        "width": 1400, "height": 1200, "filename": "trombi-1340-tahmela.png"})
    if tahmela:
        check(tahmela.get("annotations") == 4, "the four annotations are in the view")
        if network:
            print(f"    lightning: {tahmela.get('lightning')}; credits: {tahmela.get('credits')}")
            check("Lightning: FMI" in json.dumps(tahmela.get("credits"), ensure_ascii=False) and "ground" in (tahmela.get("lightning") or ""),
                  "render_image draws lightning and credits FMI beside the radar data")
        step("set_view_state", {"overlays": {"lightning": {"on": False}}})

    # 8. Couplets 13:00-14:30 near 61.38 N 23.45 E: echo only, grouped by time step (the default), so the weaker
    # 13:40 and 13:45 cyclonic couplets (6.0 and 6.6 m/s) are listed in full beside the stronger 14:20 shear. The extremes
    # are picked among gates in echo: the 13:30-13:35 pairs of 6.3-7.6 m/s that ended at noise gates (TH -6 to -8 dBZ)
    # are gone, and stronger noise gates are named instead. The 13:25 cyclonic pair of 6.0 m/s spans 4.9 km, beyond
    # max(3 km, 4 beam widths): broad shear, listed only with broad_shear.
    couplets = step("find_couplets", {"lat": 61.38, "lon": 23.45, "start": S + "13:00Z", "end": S + "14:30Z", "min_vrot_ms": 5,
                                      "max_results": 10})
    if couplets:
        for c in couplets["couplets"]:
            print(f"    {c['time'][11:16]} s{c['sweep']} {c['elevation_deg']}° {c['gate_length_m']:.0f} m Vrot {c['vrot_ms']} ΔV/2 "
                  f"{c['half_delta_v_ms']} {c['sense']} dBZ {c['reflectivity_median_dbz']} vols {c['other_volumes_with_couplet']} "
                  f"sweeps {c['other_sweeps_with_couplet']} {c['reliability']} ({c['listed_as']}) at {c['at']}")
        print(f"    dropped below min_dbz: {couplets['dropped_below_min_dbz']}; by reliability {couplets['by_reliability']}; "
              f"high-NI volumes {couplets['high_nyquist_low_sweep_volumes']}")
        top = couplets.get("top_overall") or []
        print("    top overall: " + ", ".join(f"{c['time'][11:16]} {c['sense']} {c['half_delta_v_ms']}" for c in top[:5]))
        check(couplets.get("group_by") == "time" and isinstance(couplets.get("per_time"), list), "find_couplets groups by time step")
        check(all(isinstance(c["reflectivity_median_dbz"], (int, float)) and c["reflectivity_median_dbz"] >= 20 for c in couplets["couplets"]),
              "no clear-air couplet is listed")
        full = ["vrot_ms", "half_delta_v_ms", "flags", "reliability", "at", "dealiasing_grade", "other_volumes_with_couplet",
                "other_sweeps_with_couplet", "beam_height_km_msl"]
        for hhmm in ["13:40", "13:45"]:
            here = [c for c in couplets["couplets"] if c["time"][11:16] == hhmm and c["sense"] == "cyclonic"]
            check(any(all(c.get(k) is not None for k in full) and (c["vrot_ms"] or 0) >= 5 for c in here),
                  f"the {hhmm}Z cyclonic couplet is listed in full ({here and here[0]['vrot_ms']} m/s, {here and here[0]['reliability']})")
        check(not any(f.startswith("noise at the") for c in couplets["couplets"] for f in c["flags"])
              and any(f.startswith("noise gate of") for c in couplets["couplets"] for f in c["flags"]),
              "no extreme gate is noise; stronger noise gates left out are named")
        check(any(c["time"][11:16] == "14:20" for c in top[:5]) or any("13:25" <= c["time"][11:16] <= "13:45" and c["sense"] == "cyclonic"
                                                                         for c in top[:5]),
              "top_overall leads with the 14:20 Narva shear zone or the 13:25-13:45 cyclonic couplets")
        rotation = step("find_couplets", {"lat": 61.38, "lon": 23.45, "start": S + "13:20Z", "end": S + "13:50Z", "min_vrot_ms": 5,
                                          "sense": "cyclonic", "rank_by": "vrot", "group_by": "none", "max_results": 5})
        if rotation:
            check(rotation["couplets"] and all(c["sense"] == "cyclonic" for c in rotation["couplets"])
                  and rotation["couplets"] == sorted(rotation["couplets"], key=lambda c: -c["half_delta_v_ms"]),
                  "sense=cyclonic, rank_by=vrot lists cyclonic couplets by Vrot")
        broad = step("find_couplets", {"lat": 61.38, "lon": 23.45, "start": S + "13:25Z", "end": S + "13:25Z", "min_vrot_ms": 5,
                                       "sense": "cyclonic", "broad_shear": True, "group_by": "none"})
        if broad:
            wide = [c for c in broad.get("broad_shear_pairs", []) if c["sense"] == "cyclonic"]
            check(not broad["couplets"] and any(c["separation_km"] > c["separation_limit_km"] and c["reliability"] == "low"
                                                and any(f.startswith("broad shear") for f in c["flags"]) for c in wide),
                  f"13:25Z: the cyclonic pair is broad shear, not a couplet "
                  f"({[(c['half_delta_v_ms'], c['separation_km'], c['separation_limit_km']) for c in wide[:3]]})")
        tracked = step("find_couplets", {"lat": 61.38, "lon": 23.45, "start": S + "13:25Z", "end": S + "13:45Z", "min_vrot_ms": 5,
                                         "group_by": "track"})
        if tracked:
            best = (tracked.get("tracks") or [{}])[0]
            for t in tracked.get("tracks", [])[:3]:
                print(f"    track {t['track']}: {t['sense']} {t['start'][11:16]}-{t['end'][11:16]} {t['volumes']} vol(s) "
                      f"({t['volumes_missing']} missing), {t['depth']['lowest_km_msl']}-{t['depth']['highest_km_msl']} km, "
                      f"motion {t['motion']}, {t['reliability']}: {t['reasons'][0]}")
            check(tracked.get("group_by") == "track" and best.get("sense") == "cyclonic" and best.get("volumes", 0) >= 2
                  and best.get("reliability") != "higher"
                  and (best.get("start") or "").startswith(S + "13:30") and (best.get("end") or "").startswith(S + "13:45")
                  and all(k in best for k in ["path", "depth", "members", "motion", "reasons", "show"]),
                  f"group_by track links the weak 13:30-13:45Z cyclonic couplets into one track, not rated higher "
                  f"({best.get('start')} - {best.get('end')}, {best.get('volumes')} volumes, {best.get('reliability')})")

    # 4. sweep_data: 60 x 60 km around 61.4 N 23.5 E at 13:30, 0.3°, three quantities in one call.
    data = step("sweep_data", {"lat": 61.4, "lon": 23.5, "width_km": 60, "time": S + "13:30Z", "elevation": 0.3,
                               "quantities": ["DBZH", "VRADH", "VRADDH"], "filename": "trombi-1330-0p3.csv"})
    if data:
        check(data["rows"] > 1000 and os.path.exists(data["path"]) and data["columns"][-3:] == ["DBZH", "VRADH", "VRADDH"],
              f"sweep_data wrote {data['rows']} gates to {data['path']}")
        print(f"    statistics {json.dumps(data['statistics'])[:400]}")

    # 13. Local wind over a 20 km circle at the storm, 13:30.
    vvp = step("local_wind_profile", {"lat": 61.38, "lon": 23.45, "radius_km": 20, "time": S + "13:30Z"})
    if vvp:
        for layer in vvp["layers"][:10]:
            print(f"    {layer['height_km_msl']:4.1f} km {layer['model']:7s} from {layer['from_deg']:3.0f}° {layer['speed_ms']:4.1f} m/s "
                  f"(±{layer['se_u_ms']}/{layer['se_v_ms']}) along {layer['along_beam_ms']} across {layer['across_beam_ms']} "
                  f"div {layer.get('divergence_1e4_per_s')}")
        check(len(vvp["layers"]) >= 3, "local_wind_profile fits at least three layers")

    # 3b. Cells at 13:30 with the new-updraft flag.
    cells = step("list_cells", {"time": S + "13:30Z", "lat": 61.37, "lon": 23.42, "radius_km": 25, "max_cells": 5,
                                "lightning": network})
    if cells:
        for c in cells["cells"]:
            print(f"    cell {c['track_id']}: {c['max_dbz']} dBZ at {c['max_dbz_height_km_msl']} km {c['centroid']} "
                  f"updraft {(c.get('new_updraft') or {}).get('text')} lightning {(c.get('lightning') or {}).get('this_volume')}")
        def near_point(u):
            a = u["at"]
            return math.hypot((a["lat"] - 61.365) * 111.2, (a["lon"] - 23.41) * 111.2 * math.cos(math.radians(61.365))) <= 4
        # The cue needs growth and no stronger core beside the first echo, and keeps 3 per cell (6 per track): by 13:30 the
        # 13:15Z updraft is a few km outside the cells' scanned columns, so the track through the point must list it.
        updrafts = [u for c in cells["cells"] for u in c.get("new_updrafts", [])]
        check(bool(cells["cells"]), f"list_cells lists cells near the point at 13:30 ({len(cells['cells'])})")
        check(sum(1 for c in cells["cells"] if c.get("new_updraft")) <= 3,
              "list_cells flags at most 3 of the 5 cells near the point with a new updraft (the cue no longer fires everywhere)")
        if cells["cells"]:
            track = step("cell_track", {"track_id": cells["cells"][0]["track_id"], "lightning": network})
            if track:
                for t in track["trends"][:4]:
                    print("    trend: " + t)
                for u in track.get("new_updrafts", []):
                    print(f"    updraft {u['first_echo_time'][11:16]} at {u['at']} {u['first_echo_height_km_msl']} km "
                          f"{u['first_echo_dbz']} dBZ -> lowest beam {u['lowest_beam_time'] and u['lowest_beam_time'][11:16]}")
                updrafts += track.get("new_updrafts", [])
        check(any(u["first_echo_time"].startswith(S + "13:15") and near_point(u) for u in updrafts),
              "the 13:15Z updraft at the convergence line is listed (list_cells at 13:30 or the track through the point)")

    # 10. A 12-frame DBZH + VRADDH loop: 16:9 frames, a 4-column contact sheet.
    if not quick:
        loop = step("render_animation", {"layout": "oneByTwo", "view": {"links": {"elevation": True}, "viewports": [
            {"index": 0, "quantity": "DBZH", "elevation": 0.3, "camera": {"lat": 61.38, "lon": 23.45, "range_km": 25}},
            {"index": 1, "quantity": "VRADDH", "elevation": 0.3}]},
            "start": S + "13:05Z", "end": S + "14:00Z", "max_frames": 12, "aspect": "16:9", "columns": 4, "format": "gif",
            "filename": "trombi-loop.gif"})
        if loop:
            ratio = loop["width"] / loop["height"]
            check(loop["frames"] == 12 and abs(ratio - 16 / 9) < 0.02, f"12 frames of {loop['width']}x{loop['height']} (16:9)")
            check(loop["columns"] == 4 and os.path.exists(loop["contact_sheet"]), f"4-column contact sheet {loop['contact_sheet_size']}")
            ranges = loop.get("loop_colour_ranges") or []
            print(f"    loop colour ranges: {json.dumps(ranges)[:300]}")
            check(any(r.get("viewport") == 1 and r.get("max") == -r.get("min") and r.get("frames") == 12
                      and r["frame_ranges_ms"][0] <= r["max"] <= r["frame_ranges_ms"][1] for r in ranges),
                  "the VRADDH viewport keeps one colour range for the whole loop")

    # 5 and 11. Lightning and station observations (FMI open data, needs the network).
    if network:
        flashes = step("lightning_summary", {"lat": 61.365, "lon": 23.41, "radius_km": 12, "start": S + "12:30Z", "end": S + "15:30Z"})
        if flashes:
            peak = flashes.get("peak_bin") or {}
            print(f"    first bin {flashes['first_active_bin']}, peak {peak}")
            check((flashes["first_active_bin"] or "").startswith(S + "13:15"), "first non-zero lightning bin at 13:15Z")
            check(peak.get("start", "").startswith(S + "13:40") and peak.get("total") == 81 and peak.get("cg") == 14,
                  "lightning peaks at 81 strokes (14 CG) in the 13:40Z bin")
        obs = step("surface_obs", {"lat": 61.50, "lon": 23.65, "radius_km": 40, "start": S + "13:00Z", "end": S + "15:30Z"})
        if obs:
            for f in obs["gust_fronts"]:
                print(f"    gust front {f['station']} {f['time'][11:16]} {f['max_gust_ms']} m/s {f['evidence']}")
            check(any("Pirkkala" in f["station"] and f["time"].startswith(S + "14:20") for f in obs["gust_fronts"]),
                  "a gust front at Pirkkala airport at 14:20Z")
    else:
        print("  SKIP lightning_summary and surface_obs: FMI open data cannot be reached")
    step("set_view_state", {"annotations": {"clear": True}, "overlays": {"labels": "normal"}, "links": {"elevation": True}})
    step("close_session")


if __name__ == "__main__":
    main()
