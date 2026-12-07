#!/usr/bin/env bash
# Self-check: a full_run dispatch of ios.yml (the nightly integration run, ios-nightly.yml)
# runs EVERY job, and the path-filter skips (the `ios`, `core` and #736 `app` outputs of the
# `changes` job) cannot hide any of them. Also pins that PR, plain-dispatch and docs-only
# behaviour is unchanged, and that the full run has its own non-cancelling concurrency group.
# Hand-evaluates each job's `if:` / `needs:` and the changes outputs from ios.yml itself (no
# YAML library: stdlib only), and fails closed on an `if:` it cannot evaluate. -Atlas
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
YML="$ROOT/.github/workflows/ios.yml"
[ -f "$YML" ] || { echo "FAIL: missing $YML" >&2; exit 1; }

python3 - "$YML" "${1:-}" <<'PY'
import re, sys

path, mode = sys.argv[1], sys.argv[2]
lines = open(path).read().split("\n")

def strip_expr(v):
    v = v.strip()
    m = re.fullmatch(r"\$\{\{\s*(.*?)\s*\}\}", v)
    return m.group(1) if m else v

# ---- parse jobs (2-space job keys under `jobs:`, 4-space properties, single-line `if:`) ----
start = lines.index("jobs:")
jobs, order, cur = {}, [], None
for ln in lines[start + 1:]:
    m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", ln)
    if m:
        cur = m.group(1); jobs[cur] = {"if": None, "needs": []}; order.append(cur); continue
    if cur is None:
        continue
    m = re.match(r"^    if:\s*(.+?)\s*$", ln)
    if m and jobs[cur]["if"] is None:
        jobs[cur]["if"] = strip_expr(m.group(1))
    m = re.match(r"^    needs:\s*(.+?)\s*$", ln)
    if m:
        jobs[cur]["needs"] = [x.strip() for x in m.group(1).strip("[]").split(",") if x.strip()]
    m = re.match(r"^    name:\s*(.+?)\s*$", ln)
    if m:
        jobs[cur]["name"] = m.group(1)

if "changes" not in jobs:
    sys.exit("FAIL: no `changes` job in ios.yml")

# ---- tiny GitHub-expression evaluator (|| && == != ! ( ) strings, contexts, format()) ----
class Ctx(dict):
    def get_path(self, p):
        return dict.get(self, p)

def to_py(expr):
    out, i = [], 0
    parts = re.split(r"('(?:[^']|'')*')", expr)
    for part in parts:
        if part.startswith("'") and part.endswith("'") and len(part) >= 2:
            out.append(repr(part[1:-1].replace("''", "'"))); continue
        part = part.replace("||", " or ").replace("&&", " and ")
        part = re.sub(r"!(?!=)", " not ", part)
        def ident(m):
            w = m.group(0)
            if w in ("true", "false", "null"):
                return {"true": "True", "false": "False", "null": "None"}[w]
            if w in ("format", "and", "or", "not"):
                return w
            return f"C({w!r})"
        part = re.sub(r"[A-Za-z_][A-Za-z0-9_.\-]*", ident, part)
        out.append(part)
    return "".join(out)

def ev(expr, ctx):
    def C(name):
        return ctx.get(name)
    def fmt(s, *a):
        for n, v in enumerate(a):
            s = s.replace("{%d}" % n, str(v))
        return s
    code = to_py(strip_expr(expr))
    try:
        return eval(code, {"__builtins__": {}}, {"C": C, "format": fmt})
    except Exception as e:  # fail closed on anything not understood
        sys.exit(f"FAIL: cannot evaluate `{expr}` -> `{code}`: {e}")

def truth(v):
    return bool(v) and v not in ("", "0", "false")

# ---- the changes job's outputs under an event ----
def changes_steps(ctx):
    # (step id -> condition) from the `changes` block
    blk, inside = [], False
    for ln in lines[start + 1:]:
        if re.match(r"^  changes:\s*$", ln): inside = True; continue
        if inside and re.match(r"^  [A-Za-z0-9_-]+:\s*$", ln): break
        if inside: blk.append(ln)
    steps, cur_s = {}, None
    in_steps = False
    for ln in blk:
        if re.match(r"^    steps:\s*$", ln): in_steps = True; continue
        if not in_steps: continue
        if re.match(r"^      - ", ln):
            cur_s = {"id": None, "if": None, "writes": set()}
            steps[len(steps)] = cur_s
        if cur_s is None: continue
        m = re.match(r"^\s+(?:- )?id:\s*(\S+)", ln)
        if m: cur_s["id"] = m.group(1)
        m = re.match(r"^\s+if:\s*(.+?)\s*$", ln)
        if m: cur_s["if"] = strip_expr(m.group(1))
        for w in re.findall(r"echo \"([a-z]+)=true\"", ln):
            cur_s["writes"].add(w)
    return [s for s in steps.values() if s["id"]]

def output_exprs():
    exprs, inside, in_out = {}, False, False
    for ln in lines[start + 1:]:
        if re.match(r"^  changes:\s*$", ln): inside = True; continue
        if inside and re.match(r"^  [A-Za-z0-9_-]+:\s*$", ln): break
        if not inside: continue
        if re.match(r"^    outputs:\s*$", ln): in_out = True; continue
        if in_out:
            m = re.match(r"^      ([a-z]+):\s*(.+?)\s*$", ln)
            if m: exprs[m.group(1)] = m.group(2)
            else: in_out = False
    return exprs

OUT_EXPRS = output_exprs()
STEPS = changes_steps({})

def run_event(event, inputs=None, filt=None):
    """Return {job: 'run'|'skipped'}; `filt` = paths-filter outputs for PR/push events."""
    inputs = inputs or {}
    base = {"github.event_name": event, "github.ref": "refs/heads/integration/device-duo",
            "github.workflow": "iOS", "github.event.pull_request.number": 58 if event == "pull_request" else None}
    for k, v in inputs.items():
        base["inputs." + k] = v
    res = {}
    # changes job
    if truth(ev(jobs["changes"]["if"], base)):
        sctx = dict(base)
        for st in STEPS:
            runs = True if st["if"] is None else truth(ev(st["if"], base))
            if not runs: continue
            if st["id"] == "force":
                for w in st["writes"]: sctx[f"steps.force.outputs.{w}"] = "true"
            if st["id"] == "filter" and filt is not None:
                for k, v in filt.items(): sctx[f"steps.filter.outputs.{k}"] = "true" if v else ""
        outs = {k: ev(e, sctx) for k, e in OUT_EXPRS.items()}
        res["changes"] = "run"
    else:
        outs = {k: "" for k in OUT_EXPRS}
        res["changes"] = "skipped"
    for name in order:
        if name == "changes": continue
        j = jobs[name]
        ctx = dict(base)
        for k, v in outs.items(): ctx[f"needs.changes.outputs.{k}"] = v
        if any(res.get(n) != "run" for n in j["needs"]):
            res[name] = "skipped"; continue
        res[name] = "run" if (j["if"] is None or truth(ev(j["if"], ctx))) else "skipped"
    return res, outs

fail = []
def check(label, ok, detail=""):
    if not ok: fail.append(f"{label} {detail}".strip())

CAPTURE = "system-bars-capture"
need_outputs = sorted(set(re.findall(r"needs\.changes\.outputs\.([a-z]+)", "\n".join(j["if"] or "" for j in jobs.values()))))

# 1. full_run dispatch: every job runs (the capture job only with its own input)
res, outs = run_event("workflow_dispatch", {"full_run": True})
for n in order:
    if n == CAPTURE: check("full_run: capture job stays opt-in", res[n] == "skipped", f"got {res[n]}")
    else: check(f"full_run: job `{n}` runs", res[n] == "run", f"got {res[n]}")
for o in need_outputs:
    check(f"full_run: changes.outputs.{o} forced true", outs.get(o) == "true", f"got {outs.get(o)!r}")
res2, _ = run_event("workflow_dispatch", {"full_run": True, "capture_system_bars": True})
check("full_run + capture: capture job runs too", res2[CAPTURE] == "run")

# 2. plain dispatch (system bars capture only): changes skips, so every gated job skips
res, _ = run_event("workflow_dispatch", {"capture_system_bars": True})
check("capture dispatch: changes skipped", res["changes"] == "skipped")
for n in order:
    if n in ("changes", CAPTURE): continue
    check(f"capture dispatch: job `{n}` skipped", res[n] == "skipped", f"got {res[n]}")
check("capture dispatch: capture runs", res[CAPTURE] == "run")
res, _ = run_event("workflow_dispatch", {})
check("empty dispatch: nothing runs", all(v == "skipped" for v in res.values()))

# 3. PR / push: path-filter skips still apply (#736 behaviour unchanged by full_run)
res, _ = run_event("pull_request", filt={"ios": True, "core": True, "app": False})
for n in ("device-build", "studio-screenshots"):
    if n in res: check(f"core-only PR: `{n}` skipped", res[n] == "skipped", f"got {res[n]}")
for n in ("simulator-build", "release-archive", "duo-ui-xcode-27", "runtime-mode", "core-tests",
          "linux-core-tests", "mini-route", "mini-route-selftest"):
    if n in res: check(f"core-only PR: `{n}` runs", res[n] == "run", f"got {res[n]}")
res, _ = run_event("pull_request", filt={"ios": True, "core": True, "app": True})
for n in order:
    if n != CAPTURE: check(f"app PR: job `{n}` runs", res[n] == "run", f"got {res[n]}")
res, _ = run_event("pull_request", filt={"ios": False, "core": False, "app": False})
for n in order:
    if n not in ("changes", CAPTURE): check(f"docs-only PR: job `{n}` skipped", res[n] == "skipped", f"got {res[n]}")

# 4. concurrency: the full run has its own group, never cancelled; PR runs keep theirs
cg = cc = None
for k, ln in enumerate(lines):
    if ln.startswith("concurrency:"):
        for l2 in lines[k + 1:k + 4]:
            m = re.match(r"^  group:\s*(.+)$", l2);  cg = m.group(1) if m else cg
            m = re.match(r"^  cancel-in-progress:\s*(.+)$", l2); cc = m.group(1) if m else cc
check("concurrency block present", cg is not None and cc is not None)
def grp(event, inputs):
    c = {"github.event_name": event, "github.ref": "refs/heads/integration/device-duo",
         "github.workflow": "iOS", "github.event.pull_request.number": 58 if event == "pull_request" else None}
    for k, v in inputs.items(): c["inputs." + k] = v
    tpl = re.sub(r"\$\{\{\s*(.*?)\s*\}\}", lambda m: str(ev(m.group(1), c)), cg)
    return tpl, truth(ev(cc, c))
g_full, cancel_full = grp("workflow_dispatch", {"full_run": True})
g_pr, cancel_pr = grp("pull_request", {})
g_cap, cancel_cap = grp("workflow_dispatch", {"capture_system_bars": True})
check("full_run group is not cancelled", cancel_full is False)
check("full_run group differs from PR group", g_full != g_pr, f"{g_full} vs {g_pr}")
check("full_run group differs from capture dispatch group", g_full != g_cap, f"{g_full} vs {g_cap}")
check("PR runs still cancel their stale run", cancel_pr is True)

if mode == "--table":
    res, outs = run_event("workflow_dispatch", {"full_run": True})
    print("| job | condition | result under full_run=true |\n|---|---|---|")
    for n in order:
        j = jobs[n]; cond = j["if"] or "(none)"
        if n == CAPTURE: r = "skipped (opt-in: capture_system_bars)"
        else: r = res[n]
        print(f"| `{n}` | `{cond}`" + (f"; needs {', '.join(j['needs'])}" if j["needs"] else "") + f" | {r} |")
    print(f"\nchanges outputs: {outs}; concurrency group: {g_full}; cancel-in-progress: {cancel_full}")

if fail:
    print("FAIL:", file=sys.stderr)
    for f in fail: print("  - " + f, file=sys.stderr)
    sys.exit(1)
print(f"OK: ios.yml full_run overrides every path-filter skip ({len(order)} jobs traced, outputs {need_outputs})")
PY
