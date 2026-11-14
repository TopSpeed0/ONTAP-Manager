"""Upgrade watcher dashboard: read-only gauges, health and a timeline for ONTAP NDU upgrades.

Run through Start-UpgradeWatcher.ps1, which writes <run>/config.json and starts:
    python app.py --run <run-dir> [--port 5055]

Everything cluster-specific comes from config.json; nothing is hardcoded here.
"""
import argparse
import json
import re
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path

from flask import Flask, jsonify, request

HERE = Path(__file__).parent

_ap = argparse.ArgumentParser()
_ap.add_argument("--run", required=True, help="run directory holding config.json")
_ap.add_argument("--port", type=int, default=5055)
ARGS, _ = _ap.parse_known_args()

RUN = Path(ARGS.run)
CFG = json.loads((RUN / "config.json").read_text(encoding="utf-8-sig"))
LOG = RUN / "updates.jsonl"
RAW = RUN / "raw.json"
CLUSTERS = {c["name"]: c["target"] for c in CFG["clusters"]}
NODES = {c["name"]: c.get("nodes", []) for c in CFG["clusters"]}
ORDER = list(CLUSTERS)
POLL_SECONDS = int(CFG.get("pollSeconds", 20))
TITLE = CFG.get("title", "ONTAP upgrade watch")

app = Flask(__name__)
GAUGES = {"polled": None, "clusters": {}}

PHASE_RE = re.compile(r"^(Pre-update checks|ONTAP updates|Post-update checks)\s+(\S+)\s+(\d\d:\d\d:\d\d)\s+(\d\d:\d\d:\d\d)")
VER_RE = re.compile(r"^(\S+)\s+(9\.\d+\.\d+\S*)\s+\d+/\d+/\d{4}")
NODE_RE = re.compile(r"^(\S+)\s+(waiting|in-progress|completed|failed|paused-on-error|paused-by-user|cancelled)\b\s*(.*)$")
SFO_RE = re.compile(r"^(\S+)\s+(true|false|-)\s+(.+)$")


def node_score(version, target, status, desc):
    d = desc.lower()
    if version == target:
        return 40 if ("giveback" in d and "stabilize" not in d and status == "in-progress") else 50
    if status != "in-progress":
        return 0
    steps = [
        ("installing", 6), ("performing takeover", 12), ("stabilize after takeover", 18),
        ("not yet in waiting for giveback", 24), ("retrying giveback", 32), ("waiting for giveback", 30),
        ("performing giveback", 38), ("stabilize after giveback", 48),
    ]
    for key, val in steps:
        if key in d:
            return val
    return 10


def parse(cluster, txt):
    target = CLUSTERS[cluster]
    if txt.startswith("ERR:"):
        return {"pct": None, "label": "poll failed", "state": "error", "detail": txt[:160]}
    phases, versions, nodes, sfo = {}, {}, {}, {}
    ndmp_active, ndmp_bytes = False, None
    for raw in txt.splitlines():
        line = raw.rstrip()
        if m := PHASE_RE.match(line):
            phases[m.group(1)] = {"status": m.group(2), "est": m.group(3), "elapsed": m.group(4)}
        elif m := VER_RE.match(line):
            versions[m.group(1)] = m.group(2)
        elif m := NODE_RE.match(line):
            nodes[m.group(1)] = (m.group(2), m.group(3).strip())
        elif "ACTIVE" in line and re.search(r"\d+:\d+\s+ACTIVE", line):
            ndmp_active = True
            nb = re.search(r"ACTIVE\s+(\d+)", line)
            ndmp_bytes = int(nb.group(1)) if nb else None
        if (m := SFO_RE.match(line)) and m.group(1) in NODES.get(cluster, []):
            sfo[m.group(1)] = (m.group(2), m.group(3).strip())

    upd = phases.get("ONTAP updates", {})
    statuses = {p["status"] for p in phases.values()} | {s for s, _ in nodes.values()}
    bad = statuses & {"failed", "paused-on-error", "paused-by-user", "cancelled"}
    names = sorted(set(versions) | set(nodes) | set(sfo))
    on_target = [n for n in names if versions.get(n) == target]
    running = upd.get("status") == "in-progress" or phases.get("Post-update checks", {}).get("status") == "in-progress"
    started = running or bool(on_target)

    ndmp_note = None
    if ndmp_active:
        ndmp_note = f"NDMP backup active ({ndmp_bytes / 1e12:.2f} TB)" if ndmp_bytes else "NDMP backup active"

    if not started:
        label = "not started"
        if ndmp_note:
            label += " - " + ndmp_note + " (blocks the update)"
        return {"pct": 0, "label": label, "state": "idle", "detail": ", ".join(f"{n} {v}" for n, v in versions.items())}

    if names and len(on_target) == len(names) and not running:
        pct, state, label = 100, "done", "completed"
    else:
        score = sum(node_score(versions.get(n), target, *nodes.get(n, ("waiting", ""))) for n in names) if names else 0
        pct = min(99, round(2 + score * 0.96 * (2 / max(len(names), 2))))
        cur = [f"{n}: {nodes[n][1] or nodes[n][0]}" for n in names if n in nodes and nodes[n][0] == "in-progress"]
        label = cur[0] if cur else "in progress"
        state = "bad" if bad else "run"
    if bad:
        state, label = "bad", "/".join(sorted(bad)) + " - " + label
    detail = " | ".join(f"{n} {versions.get(n, '?')}" for n in names)
    if upd:
        detail += f" | updates {upd['elapsed']} of ~{upd['est']}"
    return {"pct": pct, "label": label, "state": state, "detail": detail}


RING_UNITS = {"mgmt", "vldb", "vifmgr", "bcomd", "crs"}
PROTOCOLS = ["nfs", "cifs", "iscsi", "s3"]


def parse_health(cluster, txt):
    if not txt or txt.startswith("ERR:"):
        return {"error": (txt or "no data")[:160]}
    status, alerts = None, 0
    nodes, ring, svm_state, lifs = {}, {}, {}, []
    services = {"nfs": {}, "cifs": {}, "iscsi": {}}
    section = None
    for raw in txt.splitlines():
        line = raw.strip()
        low = line.lower().rstrip("~")
        if low in ("ok", "degraded", "ok-with-suppressed", "unknown"):
            status = low
            continue
        if line.startswith("Vserver~General NFS Access"):
            section = "nfs"; continue
        if line.startswith("Vserver~CIFS Server Administrative Status"):
            section = "cifs"; continue
        if line.startswith("Vserver~Administrative Status"):
            section = "iscsi"; continue
        if line.startswith("Node~Alert ID") or line.startswith("Node~Monitor"):
            section = "alerts"; continue
        if line.startswith(("node~", "vserver~")):
            section = None
            continue
        if "~" not in line or line.lower().startswith(("node~", "vserver~", "vserver name~")):
            continue
        p = line.rstrip("~").split("~")
        if len(p) == 6 and p[2] in ("thermal", "discrete", "voltage", "current", "fan", "battery-life", "counter", "minutes", "percent", "unknown"):
            n = nodes.setdefault(p[0], {"health": None, "uptime": "", "temps": {}, "bad": []})
            name = p[1].strip('"')
            if p[4] not in ("normal", "-", "") and p[4] != "ignored":
                n["bad"].append(f"{name}: {p[4]}")
            if p[2] == "thermal" and "margin" not in name.lower():
                try:
                    n["temps"][name] = int(p[5])
                except ValueError:
                    pass
        elif len(p) == 3 and p[1] in RING_UNITS:
            ring.setdefault(p[0], {})[p[1]] = p[2]
        elif len(p) == 3 and p[2] in ("true", "false") and re.match(r"\d", p[1].strip('"')):
            n = nodes.setdefault(p[0], {"health": None, "uptime": "", "temps": {}, "bad": []})
            n["health"], n["uptime"] = p[2] == "true", p[1].strip('"')
        elif len(p) == 3 and p[2] in ("running", "stopped", "starting", "stopping", "initializing", "deleting"):
            svm_state[p[0]] = p[2]
        elif len(p) == 7 and p[5] in ("up", "down") and p[6] in ("up", "down"):
            lifs.append({"vs": p[0], "lif": p[2], "proto": p[4].split(","), "oper": p[5], "admin": p[6]})
        elif len(p) == 2 and section in services:
            services[section][p[0]] = p[1]
        elif section == "alerts":
            alerts += 1

    running = {v for v, s in svm_state.items() if s == "running"}
    protos = {}
    for pr in PROTOCOLS:
        mine = [l for l in lifs if pr in l["proto"] and l["vs"] in running and l["admin"] == "up"]
        down = [f"{l['vs']}:{l['lif']}" for l in mine if l["oper"] != "up"]
        svc_bad = []
        if pr in services:
            ok_val = "true" if pr == "nfs" else "up"
            svc_bad = [v for v, s in services[pr].items() if v in running and s != ok_val and any(l["vs"] == v for l in mine)]
        if not mine:
            protos[pr] = {"state": "na", "text": "not in use"}
        else:
            bad = down or svc_bad
            protos[pr] = {
                "state": "bad" if bad else "ok",
                "text": f"{len(mine) - len(down)}/{len(mine)} LIFs up" + (f" - down: {', '.join(down[:4])}" if down else "") + (f" - service off: {', '.join(svc_bad)}" if svc_bad else ""),
            }

    ring_out = {}
    for node, units in ring.items():
        bad = [u for u, s in units.items() if s not in ("master", "secondary")]
        ring_out[node] = {"state": "bad" if bad or len(units) < len(RING_UNITS) else "ok",
                          "text": "all units online" if not bad else "offline: " + ", ".join(bad),
                          "masters": [u for u, s in units.items() if s == "master"]}
    for u in RING_UNITS:
        if ring and sum(1 for units in ring.values() if units.get(u) == "master") != 1:
            ring_out.setdefault("_cluster", {"state": "bad", "text": "", "masters": []})
            ring_out["_cluster"]["text"] += f"{u}: master count != 1; "

    node_out = {}
    for node, n in nodes.items():
        temps = n["temps"]
        hot = max(temps.values()) if temps else None
        inlet = next((v for k, v in temps.items() if "in flow" in k.lower() or "inlet" in k.lower() or "ambient" in k.lower()), None)
        outlet = next((v for k, v in temps.items() if "out flow" in k.lower() or "outlet" in k.lower()), None)
        state = "bad" if (n["health"] is False or n["bad"]) else ("ok" if n["health"] else "na")
        node_out[node] = {"state": state, "uptime": n["uptime"], "inlet": inlet, "outlet": outlet, "max": hot,
                          "bad": n["bad"][:6], "sensors": len(temps)}

    overall = "ok"
    if status not in (None, "ok") or alerts or any(v["state"] == "bad" for v in node_out.values()) \
            or any(v["state"] == "bad" for v in ring_out.values()) or any(v["state"] == "bad" for v in protos.values()):
        overall = "bad"
    return {"status": status or "?", "alerts": alerts, "nodes": node_out, "ring": ring_out,
            "protocols": protos, "overall": overall}


def pct(tok):
    try:
        return int(float(tok.rstrip("%")))
    except (ValueError, AttributeError):
        return None


def mb(tok, unit_kb=False):
    if unit_kb:
        try:
            return round(float(tok) / 1024, 1)
        except ValueError:
            return None
    m = re.match(r"([\d.]+)(B|KB|MB|GB|TB)?$", tok or "")
    if not m:
        return None
    f = {"B": 1 / 1048576, "KB": 1 / 1024, "MB": 1, "GB": 1024, "TB": 1048576}[m.group(2) or "B"]
    return round(float(m.group(1)) * f, 1)


def parse_util(txt, um):
    out = {}
    if txt and not txt.startswith("ERR:"):
        for line in txt.splitlines():
            t = line.split()
            if len(t) >= 17 and re.match(r"^\d+%$", t[0]) and "--" in t[14]:
                cpty = t[14].split("--")
                out.update(cpu=pct(t[0]), net_in=mb(t[5], True), net_out=mb(t[6], True),
                           disk_read=mb(t[7], True), disk_write=mb(t[8], True),
                           cache_age=t[11], cache_hit=pct(t[12]), cp_time=pct(t[13]),
                           cp_b2b=int(cpty[4]) if len(cpty) > 4 and cpty[4].isdigit() else 0,
                           disk_util=pct(t[16]))
            elif len(t) >= 19 and re.match(r"^\d+%$", t[0]) and re.match(r"^\d+%$", t[1]) and t[2].endswith("%"):
                out.update(cpu_avg=pct(t[0]), data_busy=pct(t[11]), data_recv=mb(t[12]), data_sent=mb(t[13]),
                           cluster_busy=pct(t[14]))
    if um:
        out.update(node_util=round(um["util"]) if um.get("util") is not None else None,
                   perf_cap=round(um["pcap"]) if um.get("pcap") is not None else None,
                   um_ts=(um.get("ts") or "")[11:16])
    return out


HEALTH = {"polled": None, "clusters": {}}


@app.get("/api/health")
def api_health():
    return jsonify(HEALTH)


def poller():
    while True:
        try:
            subprocess.run(
                ["pwsh", "-NoProfile", "-NonInteractive", "-File", str(HERE / "poll.ps1"),
                 "-WatcherConfig", str(RUN / "config.json"), "-WatcherOut", str(RAW)],
                timeout=600, capture_output=True,
            )
            data = json.loads(RAW.read_text(encoding="utf-8-sig"))
            GAUGES["clusters"] = {c: parse(c, data.get(f"{c}|upgrade", "ERR: no data")) for c in CLUSTERS}
            GAUGES["polled"] = data.get("polled")
            HEALTH["clusters"] = {c: parse_health(c, data.get(f"{c}|health", "ERR: no data")) for c in CLUSTERS}
            um = data.get("um") or {}
            for c, h in HEALTH["clusters"].items():
                for key, txt in data.items():
                    if key.startswith(f"{c}|util|"):
                        node = key.split("|", 2)[2]
                        h.setdefault("nodes", {}).setdefault(node, {"state": "na", "bad": []})["util"] = parse_util(txt, um.get(node))
            HEALTH["polled"] = data.get("polled")
        except Exception as e:  # keep polling
            GAUGES["error"] = str(e)[:200]
        time.sleep(POLL_SECONDS)


@app.get("/api/gauges")
def api_gauges():
    return jsonify(GAUGES)


def read_updates():
    if not LOG.exists():
        return []
    rows = []
    for line in LOG.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return rows


@app.get("/api/updates")
def api_updates():
    return jsonify(read_updates())


@app.post("/api/update")
def api_add():
    data = request.get_json(force=True)
    row = {
        "ts": data.get("ts") or datetime.now().strftime("%H:%M"),
        "source": data["source"],
        "text": data["text"],
    }
    with LOG.open("a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
    return jsonify(ok=True)


PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Upgrade Watch</title>
<style>
:root{--bg:#0f1419;--card:#1a2129;--line:#2a333d;--fg:#e6e9ec;--dim:#8b96a1;--ok:#3fb950;--warn:#d29922;--bad:#f85149;--acc:#58a6ff}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.45 system-ui,Segoe UI,sans-serif}
header{display:flex;justify-content:space-between;align-items:baseline;padding:14px 20px;border-bottom:1px solid var(--line)}
h1{font-size:18px;margin:0}
.sub{color:var(--dim);font-size:12px;margin-top:2px}
#clock{color:var(--dim);font-variant-numeric:tabular-nums}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:14px;padding:16px 20px}
.card{background:var(--card);border:1px solid var(--line);border-left:4px solid var(--acc);border-radius:6px;padding:12px 14px}
.card.warn{border-left-color:var(--bad)}
.card.done{border-left-color:var(--ok)}
.card h2{font-size:15px;margin:0 0 4px;display:flex;justify-content:space-between}
.card h2 span{color:var(--dim);font-weight:400;font-size:13px}
.head{font-weight:600;margin-bottom:6px}
.body{white-space:pre-wrap;color:var(--dim);font-size:13px}
.age{font-size:12px;color:var(--dim);margin-top:8px}
.age.stale{color:var(--warn)}
h3{padding:0 20px;margin:8px 0;font-size:14px;color:var(--dim);text-transform:uppercase;letter-spacing:.05em}
#feed{padding:0 20px 30px}
.row{display:grid;grid-template-columns:56px 90px 1fr;gap:10px;padding:7px 0;border-bottom:1px solid var(--line);font-size:13px}
.row .src{color:var(--acc)}
.row.warn .txt{color:var(--bad)}
.row .txt{white-space:pre-wrap}
@media (max-width:600px){.row{grid-template-columns:48px 1fr}.row .src{grid-column:2}.row .txt{grid-column:1/-1}}
.gauges{display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:14px;padding:16px 20px 4px}
.gauge{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:10px 12px 12px;text-align:center}
.gauge h2{margin:0 0 2px;font-size:15px}
.gauge .tgt{color:var(--dim);font-size:12px}
.gauge svg{width:100%;max-width:220px;display:block;margin:4px auto 0}
.gauge .lbl{font-size:13px;font-weight:600;min-height:18px}
.gauge .det{font-size:11px;color:var(--dim);margin-top:3px}
.gauge.bad{border-color:var(--bad)} .gauge.done{border-color:var(--ok)}
#polled{color:var(--dim);font-size:12px;padding:0 20px}
.tabs{display:flex;gap:4px;padding:10px 20px 0;border-bottom:1px solid var(--line)}
.tab{background:none;border:1px solid transparent;border-bottom:none;color:var(--dim);padding:8px 16px;border-radius:6px 6px 0 0;cursor:pointer;font:inherit}
.tab.on{background:var(--card);border-color:var(--line);color:var(--fg);font-weight:600}
.pane{display:none}.pane.on{display:block}
.hgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(340px,1fr));gap:14px;padding:16px 20px}
.hcard{background:var(--card);border:1px solid var(--line);border-top:4px solid var(--ok);border-radius:8px;padding:12px 14px}
.hcard.bad{border-top-color:var(--bad)} .hcard.err{border-top-color:var(--warn)}
.hcard h2{margin:0 0 8px;font-size:15px;display:flex;justify-content:space-between;align-items:center}
.sec{margin-top:10px;font-size:11px;text-transform:uppercase;letter-spacing:.05em;color:var(--dim)}
.hrow{display:flex;justify-content:space-between;gap:8px;padding:4px 0;border-bottom:1px solid var(--line);font-size:13px}
.hrow .v{color:var(--dim);text-align:right;font-size:12px}
.pill{display:inline-block;padding:2px 9px;border-radius:10px;font-size:12px;font-weight:600}
.pill.ok{background:rgba(63,185,80,.18);color:var(--ok)} .pill.bad{background:rgba(248,81,73,.2);color:var(--bad)}
.pill.na{background:rgba(139,150,161,.18);color:var(--dim)}
.protos{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;margin-top:6px}
.proto{border-radius:6px;padding:6px 4px;text-align:center;font-weight:700;font-size:13px}
.proto.ok{background:rgba(63,185,80,.18);color:var(--ok)} .proto.bad{background:rgba(248,81,73,.22);color:var(--bad)}
.proto.na{background:rgba(139,150,161,.12);color:var(--dim)}
.proto small{display:block;font-weight:400;font-size:11px;margin-top:2px}
.ub{display:grid;grid-template-columns:92px 1fr 64px;align-items:center;gap:6px;font-size:12px;margin:3px 0}
.ub .lb{color:var(--dim)} .ub .vv{text-align:right;font-variant-numeric:tabular-nums}
.bar{height:8px;background:var(--line);border-radius:4px;overflow:hidden}
.bar i{display:block;height:100%;border-radius:4px;transition:width .6s}
.utilbox{padding:4px 0 8px;border-bottom:1px solid var(--line)}
.kv{display:flex;justify-content:space-between;font-size:12px;color:var(--dim);margin:3px 0}
.kv b{color:var(--fg);font-weight:600}
.xp{background:var(--line);border:none;color:var(--fg);width:24px;height:24px;border-radius:6px;cursor:pointer;font:700 15px/1 system-ui;margin-left:6px}
.xp:hover{background:var(--acc);color:#fff}
.hint{font-size:11px;color:var(--dim);margin-top:8px;text-align:center}
</style></head><body>
<header><div><h1>%TITLE%</h1><div class="sub">Watch only: this page reads status with read-only commands. Every upgrade step is run manually by the storage admin.</div></div><div id="clock"></div></header>
<div class="tabs"><button class="tab on" data-p="up">Upgrade</button><button class="tab" data-p="hl">Health</button></div>
<div class="pane" id="p-hl"><div class="hgrid" id="health"></div><div id="hpolled" style="color:var(--dim);font-size:12px;padding:0 20px 20px"></div></div>
<div class="pane on" id="p-up">
<div class="gauges" id="gauges"></div>
<div id="polled"></div>
<div class="grid" id="cards"></div>
<h3>Timeline (newest first)</h3>
<div id="feed"></div>
</div>
<script>
const ORDER = %ORDER%;
const esc = s => s.replace(/[&<>]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;'}[c]));
let lastLen = -1, lastSeen = {};
function render(rows){
  const latest = {};
  rows.forEach((r,i) => { latest[r.source] = {...r, i}; });
  const srcs = [...ORDER.filter(s => latest[s]), ...Object.keys(latest).filter(s => !ORDER.includes(s))];
  document.getElementById('cards').innerHTML = srcs.map(s => {
    const r = latest[s]; const lines = r.text.split('\\n');
    const warn = r.text.includes('\\u26a0'); const done = /FINAL|complete[d]? on both|DONE/i.test(lines[0]);
    if (lastSeen[s] !== r.i) { lastSeen[s] = r.i; r._seenAt = Date.now(); latest[s]._seenAt = r._seenAt; }
    return `<div class="card ${warn?'warn':done?'done':''}"><h2>${esc(s)}<span>${esc(r.ts)}</span></h2>
      <div class="head">${esc(lines[0])}</div><div class="body">${esc(lines.slice(1).join('\\n'))}</div>
      <div class="age" data-ts="${esc(r.ts)}"></div></div>`;
  }).join('');
  document.getElementById('feed').innerHTML = rows.slice().reverse().map(r =>
    `<div class="row ${r.text.includes('\\u26a0')?'warn':''}"><div>${esc(r.ts)}</div><div class="src">${esc(r.source)}</div><div class="txt">${esc(r.text)}</div></div>`).join('');
  ages();
}
function ages(){
  const now = new Date();
  document.getElementById('clock').textContent = now.toLocaleTimeString([], {hour:'2-digit',minute:'2-digit',second:'2-digit'});
  document.querySelectorAll('.age').forEach(el => {
    const [h,m] = el.dataset.ts.split(':').map(Number); if (isNaN(h)) return;
    const t = new Date(now); t.setHours(h, m, 0, 0); if (t - now > 12*3600e3) t.setDate(t.getDate()-1);
    const min = Math.round((now - t)/60000);
    el.textContent = `last update ${min} min ago`; el.classList.toggle('stale', min >= 8);
  });
}
async function poll(){
  try { const rows = await (await fetch('/api/updates', {cache:'no-store'})).json();
        if (rows.length !== lastLen) { lastLen = rows.length; render(rows); } } catch(e) {}
}
const TARGET = %TARGETS%;
function arc(cx, cy, r, a0, a1){
  const p = a => [cx + r*Math.cos(Math.PI*(1 - a/100)), cy - r*Math.sin(Math.PI*(1 - a/100))];
  const [x0,y0] = p(a0), [x1,y1] = p(a1);
  return `M${x0.toFixed(1)} ${y0.toFixed(1)} A${r} ${r} 0 0 1 ${x1.toFixed(1)} ${y1.toFixed(1)}`;
}
function gaugeSvg(pct, state){
  const v = pct == null ? 0 : pct;
  const ang = Math.PI*(1 - v/100), nx = 110 + 72*Math.cos(ang), ny = 110 - 72*Math.sin(ang);
  const col = state === 'bad' ? 'var(--bad)' : state === 'done' ? 'var(--ok)' : state === 'idle' ? 'var(--dim)' : 'var(--acc)';
  let ticks = '';
  for (let t = 0; t <= 100; t += 10){
    const a = Math.PI*(1 - t/100), r1 = t % 50 ? 80 : 76;
    ticks += `<line x1="${110+r1*Math.cos(a)}" y1="${110-r1*Math.sin(a)}" x2="${110+88*Math.cos(a)}" y2="${110-88*Math.sin(a)}" stroke="var(--dim)" stroke-width="${t%50?1:2}"/>`;
    if (t % 25 === 0) ticks += `<text x="${110+64*Math.cos(a)}" y="${114-64*Math.sin(a)}" fill="var(--dim)" font-size="10" text-anchor="middle">${t}</text>`;
  }
  return `<svg viewBox="0 0 220 130">
    <path d="${arc(110,110,95,0,100)}" stroke="var(--line)" stroke-width="12" fill="none" stroke-linecap="round"/>
    ${v > 0 ? `<path d="${arc(110,110,95,0,Math.max(v,0.5))}" stroke="${col}" stroke-width="12" fill="none" stroke-linecap="round"/>` : ''}
    ${ticks}
    <line x1="110" y1="110" x2="${nx.toFixed(1)}" y2="${ny.toFixed(1)}" stroke="var(--fg)" stroke-width="3" stroke-linecap="round" style="transition:all .8s"/>
    <circle cx="110" cy="110" r="7" fill="var(--fg)"/>
    <text x="110" y="100" fill="var(--fg)" font-size="22" font-weight="700" text-anchor="middle">${pct == null ? '--' : pct + '%'}</text>
  </svg>`;
}
async function pollGauges(){
  try {
    const g = await (await fetch('/api/gauges', {cache:'no-store'})).json();
    const names = Object.keys(TARGET);
    document.getElementById('gauges').innerHTML = names.map(n => {
      const c = (g.clusters || {})[n] || {pct:null, label:'waiting for first poll', state:'idle', detail:''};
      return `<div class="gauge ${c.state}"><h2>${esc(n)}</h2><div class="tgt">&rarr; ${esc(TARGET[n])}</div>
        ${gaugeSvg(c.pct, c.state)}<div class="lbl">${esc(c.label||'')}</div><div class="det">${esc(c.detail||'')}</div></div>`;
    }).join('');
    document.getElementById('polled').textContent = g.polled ? `Gauges read from the clusters at ${g.polled} (read-only; one round takes ~1-2 min)` : 'First cluster poll running (~1-2 min)...';
  } catch(e) {}
}
const pill = (s, t) => `<span class="pill ${s}">${esc(t)}</span>`;
let OPEN = new Set();
try { OPEN = new Set(JSON.parse(localStorage.getItem('openCards') || '[]')); } catch(e) {}
let LASTH = null;
document.addEventListener('click', e => {
  const b = e.target.closest('.xp'); if (!b) return;
  const c = b.dataset.c;
  OPEN.has(c) ? OPEN.delete(c) : OPEN.add(c);
  try { localStorage.setItem('openCards', JSON.stringify([...OPEN])); } catch(e) {}
  if (LASTH) renderHealth(LASTH);
});
const lvl = v => v == null ? 'var(--dim)' : v >= 90 ? 'var(--bad)' : v >= 70 ? 'var(--warn)' : 'var(--ok)';
function ubar(label, v, extra){
  const w = v == null ? 0 : Math.min(100, Math.max(0, v));
  return `<div class="ub"><span class="lb">${label}</span><div class="bar"><i style="width:${w}%;background:${lvl(v)}"></i></div><span class="vv">${v == null ? '--' : v + '%'}${extra ? ' ' + extra : ''}</span></div>`;
}
function utilBlock(u){
  if (!u || !Object.keys(u).length) return '<div class="utilbox"><div class="kv">no utilisation data (node rebooting?)</div></div>';
  const fmt = x => x == null ? '--' : x >= 1024 ? (x/1024).toFixed(1) + ' GB/s' : x + ' MB/s';
  const cpWarn = u.cp_b2b ? ` <span style="color:var(--bad)">B2B ${u.cp_b2b}</span>` : '';
  return `<div class="utilbox">
    ${ubar('CPU', u.cpu)}
    ${ubar('Node util', u.node_util, u.um_ts ? '<span style="color:var(--dim);font-size:10px">UM ' + esc(u.um_ts) + '</span>' : '')}
    ${ubar('Perf capacity', u.perf_cap)}
    ${ubar('Disk util', u.disk_util)}
    ${ubar('Net (data)', u.data_busy)}
    ${ubar('Cluster IC', u.cluster_busy)}
    ${ubar('NVRAM / CP time', u.cp_time)}
    <div class="kv"><span>Network in / out</span><b>${fmt(u.net_in)} / ${fmt(u.net_out)}</b></div>
    <div class="kv"><span>Disk read / write</span><b>${fmt(u.disk_read)} / ${fmt(u.disk_write)}</b></div>
    <div class="kv"><span>Memory: cache age / hit</span><b>${esc(u.cache_age || '--')} / ${u.cache_hit == null ? '--' : u.cache_hit + '%'}</b></div>
    <div class="kv"><span>NVRAM: back-to-back CPs</span><b>${u.cp_b2b ? '<span style="color:var(--bad)">' + u.cp_b2b + '</span>' : '0'}</b></div>
  </div>`;
}
async function pollHealth(){
  try {
    LASTH = await (await fetch('/api/health', {cache:'no-store'})).json();
    renderHealth(LASTH);
  } catch(e) {}
}
function renderHealth(h){
  try {
    const names = Object.keys(TARGET);
    document.getElementById('health').innerHTML = names.map(n => {
      const c = (h.clusters || {})[n];
      if (!c) return `<div class="hcard err"><h2>${esc(n)} ${pill('na','waiting')}</h2></div>`;
      if (c.error) return `<div class="hcard err"><h2>${esc(n)} ${pill('na','poll failed')}</h2><div class="hrow"><span>${esc(c.error)}</span></div></div>`;
      const open = OPEN.has(n);
      const nodes = Object.entries(c.nodes || {}).map(([nn, v]) => {
        const t = [v.inlet != null ? `in ${v.inlet}&deg;C` : '', v.outlet != null ? `out ${v.outlet}&deg;C` : '', v.max != null ? `max ${v.max}&deg;C` : ''].filter(Boolean).join(' &middot; ');
        return `<div class="hrow"><span>${esc(nn)} ${pill(v.state, v.state==='ok'?'healthy':v.state==='bad'?'problem':'n/a')}</span><span class="v">${t}<br>up ${esc(v.uptime||'?')}</span></div>`
          + (v.bad && v.bad.length ? `<div class="hrow"><span style="color:var(--bad);font-size:12px">${esc(v.bad.join('; '))}</span></div>` : '')
          + (open ? utilBlock(v.util) : '');
      }).join('');
      const ring = Object.entries(c.ring || {}).map(([nn, v]) =>
        `<div class="hrow"><span>${esc(nn === '_cluster' ? 'cluster' : nn)} ${pill(v.state, v.state==='ok'?'online':'problem')}</span><span class="v">${esc(v.text)}${v.masters && v.masters.length ? ' &middot; master' : ''}</span></div>`).join('');
      const protos = ['nfs','cifs','iscsi','s3'].map(p => {
        const v = (c.protocols || {})[p] || {state:'na', text:''};
        return `<div class="proto ${v.state}" title="${esc(v.text)}">${p.toUpperCase()}<small>${esc(v.state==='na'?'not in use':v.text.split(' - ')[0])}</small></div>`;
      }).join('');
      const downs = ['nfs','cifs','iscsi','s3'].map(p => (c.protocols||{})[p]).filter(v => v && v.state === 'bad').map(v => esc(v.text)).join('<br>');
      return `<div class="hcard ${c.overall}"><h2>${esc(n)} <span>${pill(c.overall, c.overall==='ok'?'all green':'attention')}<button class="xp" data-c="${esc(n)}" title="${open?'Hide':'Show'} CPU, node, disk, network and NVRAM utilisation">${open?'&minus;':'+'}</button></span></h2>
        <div class="hrow"><span>System health</span><span>${pill(c.status==='ok'?'ok':'bad', c.status)} ${c.alerts ? pill('bad', c.alerts+' alerts') : ''}</span></div>
        <div class="sec">Nodes &middot; hardware &amp; temperature${open ? ' &middot; utilisation' : ''}</div>${nodes}
        <div class="sec">Cluster ring</div>${ring}
        <div class="sec">Protocols (running SVMs)</div><div class="protos">${protos}</div>
        ${downs ? `<div class="hrow"><span style="color:var(--bad);font-size:12px">${downs}</span></div>` : ''}
        ${open ? '' : '<div class="hint">+ for CPU, node, disk, network &amp; NVRAM utilisation</div>'}</div>`;
    }).join('');
    document.getElementById('hpolled').textContent = h.polled ? `Read from the clusters at ${h.polled} (about every 2 min, read-only). Protocols count only LIFs of running SVMs; stopped DR SVMs are skipped.` : 'First cluster poll running (~1-2 min)...';
  } catch(e) {}
}
document.querySelectorAll('.tab').forEach(b => b.onclick = () => {
  document.querySelectorAll('.tab').forEach(x => x.classList.toggle('on', x === b));
  document.querySelectorAll('.pane').forEach(p => p.classList.toggle('on', p.id === 'p-' + b.dataset.p));
  try { localStorage.setItem('tab', b.dataset.p); } catch(e) {}
});
try { const t = localStorage.getItem('tab'); if (t) document.querySelector(`.tab[data-p="${t}"]`)?.click(); } catch(e) {}
poll(); setInterval(poll, 3000); setInterval(ages, 1000);
pollGauges(); setInterval(pollGauges, 5000);
pollHealth(); setInterval(pollHealth, 10000);
</script></body></html>"""


@app.get("/")
def index():
    title = TITLE.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    return (PAGE.replace("%ORDER%", json.dumps(ORDER)).replace("%TARGETS%", json.dumps(CLUSTERS))
            .replace("%TITLE%", title))


if __name__ == "__main__":
    threading.Thread(target=poller, daemon=True).start()
    app.run(host="127.0.0.1", port=ARGS.port, debug=False)
