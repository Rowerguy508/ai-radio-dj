#!/usr/bin/env python3
"""Report-only merge readiness for a PR into integration/device-duo (#556). -Fry

Run by hand:  python3 scripts/merge_readiness_report.py 633 [--repo owner/name] [--json] [--comment]
The `merge-readiness` workflow runs it with --check (exit 2 when NOT READY). -Atlas

Prints, at the PR's exact head sha:
  (a) checks: every job in ios.yml and ci.yml (read from the base branch head) has a completed
      `success` check run on that sha. Jobs are keyed by (workflow, job name): each check run is
      mapped to its workflow through its check suite and the Actions workflow runs for the sha, and
      a run that can't be mapped never counts. A skipped iOS job counts as green only when
      ios.yml's own `changes` job (the path filter) concluded success at the same sha; it is shown as
      "skipped (path filter, changes passed)". Missing, pending, cancelled, failed, or any other
      skip is not green. A job is N/A on a PR only when that is certain: a plain positive
      dispatch-only `if:` (`github.event_name == 'workflow_dispatch'`, optionally `&&` a
      positive `inputs.<id>` / `inputs.<id> == true` check), or a fully parsed `on:` whose
      every trigger is a known non-PR event (allowlist: `workflow_dispatch`, `schedule`,
      `release`, and other documented events a pull request cannot trigger). An unfiltered
      `push` (or a `branches` filter that matches the PR head branch) runs on same-repo PR
      branches and stays required. A tags-only `push` is N/A. A `push` filter that cannot
      be evaluated (`branches-ignore`, `paths`, unevaluable globs, a missing head branch,
      an unread or empty pending `branches`/`tags` list, `branches: []`, glob characters including `+` and `\\`, or any deeper unknown line under
      `push`) fails closed. Only a fully understood `push` block can be N/A or a branch match. Anything else — `!`, `!=`, `||`, chained `==`, parentheses, an empty or
      unparsed `on:`, or an unknown `on:` key — fails closed and is a missing required check
      if it has no run.
      N/A jobs are listed, not hidden.
  (b) signs: a comment or review whose first non-empty line is exactly `SIGN <sha8|sha40> -Name`,
      or `SIGN <sha8|sha40> -Name (relayed verbatim by ...)`, where the sha is the current head.
      The relayed form counts only when the comment or review author is the shared GitHub account
      (Rowerguy508) and the `-Name` is not a PR author. A review in
      CHANGES_REQUESTED state never counts. The signer is the `-Name`, not the GitHub login (every
      bot posts as the same login). Non-author: Name is not the git author name, nor a
      Co-authored-by name, of ANY commit on the PR, forward-merge commits included, including a
      relayed sign that names an author. One sign per Name. 2 needed.
  (c) overlap: files the PR changes (merge-base..head) intersected with files the base branch
      changed since the merge-base (merge-base..base head). Any overlap makes the verdict NOT
      READY ("forward-merge or confirm the hunks are disjoint"), because the PR has not been
      tested against those base changes.
  (d) device line: the PR body has a line that starts with `Device: NOT TESTED`, `Device: TESTED`,
      or `Device NOT TESTED` (no colon). `Device check: ...` and an indented or quoted line do not
      count. A missing line is NOT READY (#556; Orion, 5 Dec).
      `Device: NOT TESTED` is honest at any head and does not need a sha: a later push must not
      force a body edit for a still-true statement. A sha on that line, if present, is ignored.
      `Device: TESTED` must name the PR head sha the report already fetches: the full 40-char sha
      or a prefix of at least 7 hex characters, case-insensitive. A different sha, no sha, a
      prefix shorter than 7, or two incompatible sha tokens is NOT READY (stale / no sha /
      too short / ambiguous). If the head sha is unavailable, TESTED is NOT READY (fail closed).
      Only the parsed result is kept; the body is never stored or printed.
  (e) reviewers (#556 rule 4, Atlas): no reviewer is pending. `requested_reviewers` and
      `requested_teams` on the PR must be empty, and no reviewer's latest APPROVED / CHANGES_REQUESTED /
      DISMISSED review may be CHANGES_REQUESTED (an unanswered change request). A COMMENTED review
      changes nothing. The team shares one GitHub login, so these are GitHub's own review states; a
      review request that only exists as a message between bots is not visible here. If the reviewer
      state was not read, the PR is NOT READY.
  (f) READY or NOT READY, with every reason.
  Also warns (report-only, never a reason) when a commit author is outside ROSTER.

Default is print-only and exit 0 when a report was produced (READY or NOT), 1 on a fetch error.
`--comment` posts the same report as a PR comment (only when asked).
`--check` is the enforcing mode used by .github/workflows/merge-readiness.yml: same report, exit 2
when NOT READY. It also does not fail on a file overlap with the base (that stays in the report as a
note, because disjoint hunks are confirmed by a reviewer, and the #556 rules do not list it).
`--expect-head SHA` makes the run NOT READY when the PR head is no longer SHA (a stale run).
The script writes no check run and changes no branch protection. It needs `gh` with read access.
"""
from __future__ import annotations

import argparse
import base64
import json
import re
import subprocess
import sys

TARGET_BASE = "integration/device-duo"
REQUIRED_SIGNS = 2
WORKFLOWS = (".github/workflows/ios.yml", ".github/workflows/ci.yml")
IOS_WORKFLOW = ".github/workflows/ios.yml"
CHANGES_JOB = "changes"
# Written bar (#556 / Orion, 5 Dec): Duo is required green even though the job is
# continue-on-error in ios.yml. Any other job-level continue-on-error job is reported, not required.
# The system-bars capture job counts as skipped (not required).
DUO_UI_JOB = "Duo UI tests (Xcode 27.2, iOS 27.2)"
BARS_JOB = "System vertical bars capture (Xcode 27.2, iPad iOS 27.2)"
SHARED_ACCOUNT = "rowerguy508"
# #634 follow-up (Atlas): the bot roster. A commit author outside it is a warning only.
ROSTER = ("Fry", "Nova", "Echo", "Atlas", "Sentinel", "Orion")
PAGE = 100
MAX_PR_COMMITS = 250   # GitHub's pulls/N/commits limit: more than this and we can't see every author.
MAX_COMPARE_FILES = 300  # GitHub's compare file limit.

SIGN_LINE = re.compile(
    r"^SIGN ([0-9a-fA-F]{8}|[0-9a-fA-F]{40}) -([A-Za-z][A-Za-z0-9]*)"
    r"( \(relayed verbatim by .+\))?$"
)
DEVICE_LINE = re.compile(r"^Device: (NOT TESTED|TESTED)(?![A-Za-z0-9])")
DEVICE_LINE_NO_COLON = re.compile(r"^Device NOT TESTED(?![A-Za-z0-9])")
# Hex runs on a TESTED line. 7–40 is a sha claim; 4–6 is a too-short prefix (1–3 digit
# numbers in prose such as "iPhone 17" are ignored).
SHA_CLAIM = re.compile(r"\b([0-9a-fA-F]{7,40})\b")
SHORT_SHA = re.compile(r"\b([0-9a-fA-F]{4,6})\b")
HEAD_SHA = re.compile(r"^[0-9a-f]{7,40}$")
CO_AUTHOR = re.compile(r"^Co-authored-by:\s*(.+?)\s*<[^>]*>\s*$", re.IGNORECASE | re.MULTILINE)


# ---------- pure logic (tested offline) ----------

def _unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def _parse_jobs(yaml_text: str) -> list[dict]:
    """Jobs as {id, name, if} for this repo's layout (jobs at 2 spaces, keys at 4)."""
    jobs: list[dict] = []
    in_jobs = False
    current = None

    def flush():
        nonlocal current
        if current is not None:
            jobs.append(current)
            current = None

    for raw in yaml_text.splitlines():
        line = raw.rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line.startswith(" "):
            if in_jobs:
                flush()
            in_jobs = line == "jobs:"
            continue
        if not in_jobs:
            continue
        m = re.match(r"^  ([A-Za-z_][\w-]*):\s*$", line)
        if m:
            flush()
            current = {"id": m.group(1), "name": None, "if": None, "continue_on_error": False}
            continue
        if current is None:
            continue
        m = re.match(r"^    name:\s*(.+?)\s*$", line)
        if m and current["name"] is None:
            current["name"] = _unquote(m.group(1))
            continue
        m = re.match(r"^    if:\s*(.+?)\s*$", line)
        if m and current["if"] is None:
            current["if"] = m.group(1).strip()
            continue
        # Job-level only (exactly 4 spaces). Step-level continue-on-error is ignored.
        m = re.match(r"^    continue-on-error:\s*(\S+)", line)
        if m:
            current["continue_on_error"] = _unquote(m.group(1).split("#", 1)[0]).lower() == "true"
    if in_jobs:
        flush()
    return jobs


def job_check_names(yaml_text: str) -> list[str]:
    """Check-run names for a workflow's jobs: the job's `name:`, or its id when it has none.
    A tiny line parser for this repo's layout (jobs at 2 spaces, job keys at 4)."""
    return [j["name"] or j["id"] for j in _parse_jobs(yaml_text)]


def workflow_runs_on_pull_request(yaml_text: str, head_branch: str | None = None) -> bool:
    """True unless every parsed `on:` trigger is a known non-PR event that does not run
    on a same-repo PR branch.

    A workflow is N/A on a PR only when at least one event was parsed and none of them
    can run at the PR head. `push` with no `branches` / `branches-ignore` filter fires
    on same-repo PR branch pushes and is required. `push.branches` is required if it
    matches `head_branch`, N/A if it is fully evaluated and does not match, and required
    (fail closed) if `head_branch` is missing or the filter cannot be evaluated.
    Tags-only `push` is N/A. Any unknown key, PR event, or empty / unparsed `on:` fails
    closed and stays required.
    """
    triggers = _parse_on_triggers(yaml_text)
    if not triggers:
        return True
    return any(_trigger_runs_on_pr(name, info, head_branch) for name, info in triggers.items())


# Documented GitHub Actions events that are not triggered by pull-request activity
# and do not fire on a same-repo PR branch push. `push` is handled separately.
# PR events and events that also fire on PRs (`issue_comment`, check runs) are omitted.
_NON_PR_ON_EVENTS = frozenset({
    "branch_protection_rule",
    "create",
    "delete",
    "deployment",
    "deployment_protection_rule",
    "deployment_review",
    "deployment_status",
    "discussion",
    "discussion_comment",
    "fork",
    "gollum",
    "issues",
    "label",
    "milestone",
    "page_build",
    "public",
    "registry_package",
    "release",
    "repository_advisory",
    "repository_dispatch",
    "schedule",
    "status",
    "watch",
    "workflow_call",
    "workflow_dispatch",
    "workflow_run",
    "member",
    "membership",
    "organization",
    "team",
    "team_add",
    "project",
    "project_card",
    "project_column",
    "projects_v2",
    "projects_v2_item",
})
_ON_EVENT = re.compile(r"^[A-Za-z_][\w-]*$")
_ON_INLINE_LIST = re.compile(r"^on:\s*\[([^]]*)\]\s*$")
_ON_INLINE_ONE = re.compile(r"^on:\s*([A-Za-z_][\w-]*)\s*$")
_ON_MAPPING_KEY = re.compile(r"^  ([A-Za-z_][\w-]*)\s*:(.*)$")
_ON_FILTER_KEY = re.compile(r"^    ([A-Za-z_][\w-]*)\s*:(.*)$")
_ON_DASH_ITEM = re.compile(r"^      -\s+(.+?)\s*$")
_GLOB_CHARS = frozenset("*?[]!+\\")


def _strip_unquoted_comment(value: str) -> str:
    """Drop a YAML comment that starts at an unquoted `#` at the start or after space."""
    in_single = in_double = False
    i = 0
    while i < len(value):
        c = value[i]
        if in_single:
            if c == "'" and i + 1 < len(value) and value[i + 1] == "'":
                i += 2
                continue
            if c == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            if c == "\\" and i + 1 < len(value):
                i += 2
                continue
            if c == '"':
                in_double = False
            i += 1
            continue
        if c == "'":
            in_single = True
            i += 1
            continue
        if c == '"':
            in_double = True
            i += 1
            continue
        if c == "#" and (i == 0 or value[i - 1].isspace()):
            return value[:i].rstrip()
        i += 1
    return value.rstrip()


def _unquote_scalar(value: str) -> str:
    value = _strip_unquoted_comment(value).strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def _parse_flow_list(value: str) -> list[str] | None:
    value = _strip_unquoted_comment(value).strip()
    if not (value.startswith("[") and value.endswith("]")):
        return None
    inner = value[1:-1].strip()
    if not inner:
        return []
    items = [_unquote_scalar(part) for part in inner.split(",")]
    if any(not item for item in items):
        return None
    return items


def _trigger_runs_on_pr(name: str, info: dict, head_branch: str | None) -> bool:
    if name == "push":
        return _push_fires_on_same_repo_pr(info, head_branch)
    return name not in _NON_PR_ON_EVENTS


def _push_fires_on_same_repo_pr(info: dict, head_branch: str | None) -> bool:
    """True when this `push` trigger can run for a same-repo PR head (required, not N/A)."""
    if info.get("unevaluable") or info.get("branches_ignore") or info.get("paths"):
        return True
    branches = info.get("branches")
    tags = info.get("tags")
    if branches is None:
        return tags is None  # unfiltered: yes; tags-only: no
    if not branches:
        return True  # branches: [] is unevaluable; fail closed
    if any(_GLOB_CHARS & set(pat) for pat in branches):
        return True
    if not head_branch:
        return True
    return head_branch in branches


def _parse_on_events(yaml_text: str) -> set[str] | None:
    """Event names in `on:`, or None if the block is absent or not fully understood."""
    triggers = _parse_on_triggers(yaml_text)
    return None if triggers is None else set(triggers)


def _parse_on_triggers(yaml_text: str) -> dict[str, dict] | None:
    """Event name -> filter info for `on:`, or None if the block is absent or unparsed."""
    in_on = False
    triggers: dict[str, dict] = {}
    current: str | None = None
    pending_list: str | None = None
    pending_got_item = False

    def close_pending() -> None:
        """A pending push list with no items read is unevaluable, not tags-only / unfiltered."""
        nonlocal pending_list, pending_got_item
        if current == "push" and pending_list and not pending_got_item:
            triggers[current]["unevaluable"] = True
        pending_list = None
        pending_got_item = False

    def start_event(name: str) -> None:
        nonlocal current
        close_pending()
        current = name
        triggers.setdefault(name, {})

    def store_filter(event: str, key: str, values: list[str] | None) -> None:
        info = triggers[event]
        if key in ("branches-ignore", "paths", "paths-ignore"):
            info["branches_ignore" if key == "branches-ignore" else "paths"] = True
            if key == "branches-ignore" and values is not None:
                info["branches_ignore"] = True
            return
        if key in ("branches", "tags"):
            if values is None:
                info["unevaluable"] = True
            else:
                info[key] = values
            return
        if event == "push":
            # Unknown filter on push cannot be ignored safely.
            info["unevaluable"] = True

    def take_inline_or_pending(event: str, key: str, rest: str) -> None:
        nonlocal pending_list, pending_got_item
        close_pending()
        rest = _strip_unquoted_comment(rest).strip()
        if not rest:
            pending_list = key
            pending_got_item = False
            return
        values = _parse_flow_list(rest) if rest.startswith("[") else None
        if rest.startswith("[") and values is None:
            triggers[event]["unevaluable"] = True
            pending_list = None
            return
        if not rest.startswith("["):
            # A scalar (rare) — treat as a one-item list if it is a plain name.
            if key in ("branches", "tags") and not (_GLOB_CHARS & set(rest) or rest.startswith("{")):
                values = [_unquote_scalar(rest)]
            else:
                triggers[event]["unevaluable"] = True
                pending_list = None
                return
        store_filter(event, key, values)
        pending_list = None

    for raw in yaml_text.splitlines():
        line = raw.rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line.startswith(" "):
            if in_on:
                close_pending()
                return triggers or None
            if re.match(r"^on:\s*$", line):
                in_on = True
                continue
            if line.startswith("on:"):
                m = _ON_INLINE_LIST.match(line)
                if m:
                    items = [i.strip() for i in m.group(1).split(",") if i.strip()]
                    if items and all(_ON_EVENT.fullmatch(i) for i in items):
                        return {i: {} for i in items}
                    return None
                m = _ON_INLINE_ONE.match(line)
                if m:
                    return {m.group(1): {}}
                return None
            if line == "jobs:":
                break
            continue
        if not in_on:
            continue
        m = _ON_MAPPING_KEY.match(line)
        if m and line.startswith("  ") and not line.startswith("   "):
            start_event(m.group(1))
            rest = m.group(2).strip()
            if rest and rest not in ("{}",):
                # `push: [something]` is not a normal event filter; fail closed.
                if current:
                    triggers[current]["unevaluable"] = True
            continue
        if current is None:
            return None
        item = _ON_DASH_ITEM.match(line)
        if item and pending_list:
            value = _unquote_scalar(item.group(1))
            if not value:
                triggers[current]["unevaluable"] = True
                pending_list = None
                pending_got_item = False
                continue
            key = pending_list
            pending_got_item = True
            if key in ("branches", "tags"):
                triggers[current].setdefault(key, []).append(value)
            elif key in ("branches-ignore", "paths", "paths-ignore"):
                store_filter(current, key, [value])
            else:
                triggers[current]["unevaluable"] = True
            continue
        # Event-level dashed list, e.g. `schedule: \n    - cron: '0 0 * * *'`.
        if re.match(r"^    -\s+", line):
            if current == "push":
                triggers[current]["unevaluable"] = True
            close_pending()
            continue
        filt = _ON_FILTER_KEY.match(line)
        if filt and line.startswith("    ") and not line.startswith("     "):
            take_inline_or_pending(current, filt.group(1), filt.group(2))
            continue
        if line.startswith("      "):
            # Nested mapping under a 4-space key (e.g. workflow_dispatch inputs).
            # Under push, only a 6-space dash item is understood; anything deeper
            # (7- or 8-space list items, extra keys) is unevaluable.
            if current == "push":
                triggers[current]["unevaluable"] = True
            close_pending()
            continue
        return None
    if in_on:
        close_pending()
        return triggers or None
    return None


_DISPATCH_EVENT = re.compile(r"^github\.event_name\s*==\s*['\"]workflow_dispatch['\"]$")
_POSITIVE_INPUT = re.compile(r"^inputs\.[A-Za-z_][\w-]*(\s*==\s*true)?$")


def _plain_dispatch_only(if_expr: str) -> bool:
    """True only for an allowlisted positive dispatch-only `if:`.

    Allowed: `github.event_name == 'workflow_dispatch'` and optional `inputs.<id>` or
    `inputs.<id> == true`, joined only by `&&`. No `||`, `!`, `!=`, parentheses,
    chained `==`, or any term the parser does not fully understand.
    """
    expr = if_expr.strip()
    if expr.startswith("${{") and expr.endswith("}}"):
        expr = expr[3:-2].strip()
    if "${{" in expr or "}}" in expr:
        return False
    expr = re.sub(r"\s+", " ", expr)
    if not expr or "||" in expr:
        return False
    terms = [t.strip() for t in expr.split("&&")]
    if not terms or any(not t for t in terms):
        return False
    saw_dispatch = False
    for t in terms:
        if _DISPATCH_EVENT.fullmatch(t):
            saw_dispatch = True
        elif _POSITIVE_INPUT.fullmatch(t):
            continue
        else:
            return False
    return saw_dispatch


def na_on_pull_request_reason(if_expr: str | None, workflow_has_pr: bool) -> str | None:
    """Why this job cannot run on a pull_request, or None if it can (or we cannot tell)."""
    if not workflow_has_pr:
        return "N/A (workflow does not run on pull_request)"
    if not if_expr:
        return None
    if _plain_dispatch_only(if_expr):
        return "N/A (dispatch-only; cannot run on a pull_request)"
    return None


def job_na_reasons(workflows: list[dict], head_branch: str | None = None) -> dict[tuple[str, str], str]:
    """(workflow path, job name) -> N/A reason for jobs that cannot run on a pull_request."""
    out: dict[tuple[str, str], str] = {}
    for wf in workflows:
        has_pr = workflow_runs_on_pull_request(wf["text"], head_branch)
        for j in _parse_jobs(wf["text"]):
            reason = na_on_pull_request_reason(j["if"], has_pr)
            if reason:
                out[(wf["path"], j["name"] or j["id"])] = reason
    return out


def workflow_display_name(path: str, yaml_text: str) -> str:
    m = re.search(r"^name:\s*['\"]?(.+?)['\"]?\s*$", yaml_text, re.MULTILINE)
    return m.group(1) if m else path


def job_not_required_reasons(workflows: list[dict]) -> dict[tuple[str, str], str]:
    """Jobs that are listed but do not fail the check (Orion, 5 Dec).

    - `BARS_JOB` in ios.yml always counts as skipped (not required).
    - Any other ios.yml job with job-level `continue-on-error: true` is reported, not required.
    - `DUO_UI_JOB` is never in this map: the written bar requires it green.
    """
    out: dict[tuple[str, str], str] = {}
    for wf in workflows:
        if wf.get("path") != IOS_WORKFLOW:
            continue
        for j in _parse_jobs(wf["text"]):
            name = j["name"] or j["id"]
            if name == BARS_JOB:
                out[(wf["path"], name)] = "skipped (not required)"
            elif j.get("continue_on_error") and name != DUO_UI_JOB:
                out[(wf["path"], name)] = "reported, not required (continue-on-error)"
    return out


def required_jobs(workflows: list[dict]) -> list[tuple[str, str]]:
    """(workflow path, check-run name) for every job of every workflow, in order."""
    out: list[tuple[str, str]] = []
    for wf in workflows:
        for n in job_check_names(wf["text"]):
            if (wf["path"], n) not in out:
                out.append((wf["path"], n))
    return out


def normalize_workflow_path(path: str | None) -> str | None:
    """`path` from the workflow-runs API, without any `@ref` suffix."""
    return path.split("@", 1)[0] if path else None


def suite_to_workflow(workflow_runs: list[dict]) -> dict[int, str]:
    """check_suite_id -> workflow path, from the Actions workflow runs for the head sha."""
    out: dict[int, str] = {}
    for w in workflow_runs:
        sid, path = w.get("check_suite_id"), normalize_workflow_path(w.get("path"))
        if sid is not None and path:
            out[sid] = path
    return out


def commit_author_display(commits: list[dict]) -> list[str]:
    """Author and Co-authored-by names as written, unique case-insensitively, sorted."""
    seen: dict[str, str] = {}
    for c in commits:
        commit = c.get("commit") or {}
        names = [(commit.get("author") or {}).get("name") or ""]
        names += CO_AUTHOR.findall(commit.get("message") or "")
        for n in names:
            n = n.strip()
            if n:
                seen.setdefault(n.lower(), n)
    return sorted(seen.values(), key=str.lower)


def off_roster(authors: list[str], roster=ROSTER) -> list[str]:
    known = {r.lower() for r in roster}
    return [a for a in authors if a.lower() not in known]


def commit_author_names(commits: list[dict]) -> set[str]:
    """Git author names and Co-authored-by names of every commit, lowercased."""
    names: set[str] = set()
    for c in commits:
        commit = c.get("commit") or {}
        name = (commit.get("author") or {}).get("name")
        if name:
            names.add(name.strip().lower())
        for co in CO_AUTHOR.findall(commit.get("message") or ""):
            names.add(co.strip().lower())
    return names


def _compatible_hex(a: str, b: str) -> bool:
    return a.startswith(b) or b.startswith(a)


def _merge_sha_claims(tokens: list[str]) -> list[str]:
    """Distinct sha claims: prefix-compatible tokens collapse to the longest."""
    claims: list[str] = []
    for t in tokens:
        for i, c in enumerate(claims):
            if _compatible_hex(t, c):
                if len(t) > len(c):
                    claims[i] = t
                break
        else:
            claims.append(t)
    return claims


def parse_device_line(body: str | None) -> dict | None:
    """Parsed device line only: never the body rest. None when no line starts `Device: NOT TESTED`,
    `Device: TESTED`, or `Device NOT TESTED` (no colon). `Device check:` and indented or quoted
    lines never match. A missing line is NOT READY.

    `NOT TESTED` is `{status: "NOT TESTED"}` (a trailing sha, if any, is ignored).
    `TESTED` is `{status: "TESTED", named: <lowercase hex or None>, defect: ...}` where defect is
    `missing-sha`, `too-short`, or `ambiguous` when the claim is unusable.
    """
    for line in (body or "").replace("\r\n", "\n").split("\n"):
        if DEVICE_LINE_NO_COLON.match(line):
            return {"status": "NOT TESTED"}
        found = DEVICE_LINE.match(line)
        if not found:
            continue
        kind = found.group(1)
        if kind == "NOT TESTED":
            return {"status": "NOT TESTED"}
        rest = line[found.end():]
        long = [t.lower() for t in SHA_CLAIM.findall(rest)]
        claims = _merge_sha_claims(long)
        if len(claims) > 1:
            return {"status": "TESTED", "named": claims, "defect": "ambiguous"}
        if len(claims) == 1:
            return {"status": "TESTED", "named": claims[0]}
        short = [t.lower() for t in SHORT_SHA.findall(rest)]
        if short:
            named = max(short, key=len)
            return {"status": "TESTED", "named": named, "defect": "too-short"}
        return {"status": "TESTED", "named": None, "defect": "missing-sha"}
    return None


def device_line(body: str | None) -> dict | None:
    """Back-compat alias for parse_device_line."""
    return parse_device_line(body)


def assess_device_line(parsed: dict | str | None, head_sha: str | None) -> tuple[str, str | None]:
    """(`display`, `reason`). `reason` is set when the device line is not satisfied.

    `Device: NOT TESTED` is ok at any head (the sha is not required). `Device: TESTED` must
    name this head (full 40 or a unique prefix of at least 7 hex characters, case-insensitive).
    Missing or unusable `head_sha` fails a TESTED line closed.
    """
    if isinstance(parsed, str):
        if parsed == "NOT TESTED":
            parsed = {"status": "NOT TESTED"}
        elif parsed == "TESTED":
            parsed = {"status": "TESTED", "named": None, "defect": "missing-sha"}
        else:
            parsed = None
    if not parsed:
        return ("missing",
                "PR body has no line starting `Device: NOT TESTED` / `Device: TESTED` (or `Device NOT TESTED`)")
    status = parsed.get("status")
    if status == "NOT TESTED":
        return "Device: NOT TESTED", None
    if status != "TESTED":
        return ("missing",
                "PR body has no line starting `Device: NOT TESTED` / `Device: TESTED` (or `Device NOT TESTED`)")
    head = (head_sha or "").strip().lower()
    if not HEAD_SHA.match(head):
        return "Device: TESTED (head sha unavailable)", "Device line: head sha unavailable"
    head8 = head[:8]
    defect = parsed.get("defect")
    named = parsed.get("named")
    if defect == "ambiguous":
        shown = " and ".join(named) if isinstance(named, list) else (named or "?")
        display = f"TESTED sha ambiguous (names {shown}, head {head8})"
        return display, f"Device line: {display}"
    if defect == "too-short":
        display = f"TESTED sha too short (names {named}, head {head8})"
        return display, f"Device line: {display}"
    if defect == "missing-sha" or not named or not isinstance(named, str):
        display = f"TESTED with no sha (head {head8})"
        return display, f"Device line: {display}"
    if head.startswith(named) or (len(named) >= 7 and named.startswith(head)):
        return f"Device: TESTED {named}", None
    display = f"stale (names {named}, head {head8})"
    return display, f"Device line: {display}"


def sign_is_relayed(body: str | None) -> bool:
    """True when the first non-empty line is a relayed SIGN (the parenthetical form)."""
    if not body:
        return False
    lines = [l.strip() for l in body.replace("\r\n", "\n").split("\n")]
    first = next((l for l in lines if l), "")
    m = SIGN_LINE.match(first)
    return bool(m and m.group(3))


def parse_sign(body: str | None, head_sha: str) -> tuple[str | None, str | None]:
    """(Name, None) for a valid sign at `head_sha`, else (None, why-not) or (None, None) if not a sign.

    Accepts an exact `SIGN <sha> -Name` line, or the relayed form
    `SIGN <sha> -Name (relayed verbatim by ...)`. collect_signs then requires the shared account
    for the relayed form, and still excludes a signer who authored a commit on the PR.
    """
    if not body:
        return None, None
    lines = [l.strip() for l in body.replace("\r\n", "\n").split("\n")]
    first = next((l for l in lines if l), "")
    if not first.startswith("SIGN "):
        return None, None
    m = SIGN_LINE.match(first)
    if not m:
        return None, f"malformed first line {first[:40]!r}"
    sha, name = m.group(1).lower(), m.group(2)
    if not head_sha.lower().startswith(sha):
        return None, f"{name}: sign at {sha[:8]}, head is {head_sha[:8]}"
    return name, None


def collect_signs(postings: list[dict], head_sha: str, authors: set[str]) -> dict:
    """postings: {"kind": "comment"|"review", "body": str, "state": str|None, "url": str}."""
    valid: dict[str, str] = {}
    rejected: list[str] = []
    for p in postings:
        name, why = parse_sign(p.get("body"), head_sha)
        if name is None:
            if why and why not in rejected:
                rejected.append(why)
            continue
        if sign_is_relayed(p.get("body")):
            login = (p.get("login") or "").lower()
            if login != SHARED_ACCOUNT:
                rejected.append(f"{name}: relayed sign is only counted from the shared GitHub account")
                continue
        if p.get("kind") == "review" and (p.get("state") or "").upper() == "CHANGES_REQUESTED":
            rejected.append(f"{name}: review requests changes")
            continue
        if name.lower() in authors:
            rejected.append(f"{name}: is a commit author on this PR")
            continue
        valid.setdefault(name, p.get("url") or "")
    return {"valid": valid, "rejected": rejected}


def pending_reviewers(requested_users: list[str], requested_teams: list[str], reviews: list[dict]) -> list[str]:
    """Why a reviewer is still pending (#556 rule 4). Empty list means nobody is.

    reviews: {"login", "state"} in submitted order. Per login only APPROVED, CHANGES_REQUESTED and
    DISMISSED move the state (GitHub's own rule); COMMENTED and PENDING do not.
    """
    out = [f"requested reviewer: {u}" for u in sorted(set(requested_users))]
    out += [f"requested team: {t}" for t in sorted(set(requested_teams))]
    latest: dict[str, str] = {}
    for r in reviews:
        state = (r.get("state") or "").upper()
        login = r.get("login") or "(unknown)"
        if state in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED"):
            latest[login] = state
    out += [f"changes requested by {login}, not answered" for login, s in sorted(latest.items())
            if s == "CHANGES_REQUESTED"]
    return out


SKIP_GREEN = "skipped (path filter, changes passed)"
UNMAPPED = "unmapped (check run's suite has no workflow run)"


def latest_runs(check_runs: list[dict], head_sha: str | None = None,
                suites: dict[int, str] | None = None) -> dict[tuple, dict]:
    """Latest check run per (workflow path, name), by started_at then id. Runs at another sha are
    ignored. A run whose check suite maps to no workflow run is keyed (None, name)."""
    best: dict[tuple, dict] = {}
    suites = suites or {}
    for r in check_runs:
        if head_sha and r.get("head_sha") and r["head_sha"].lower() != head_sha.lower():
            continue
        wf = suites.get((r.get("check_suite") or {}).get("id"))
        k = (wf, r.get("name"))
        key = (r.get("started_at") or "", r.get("id") or 0)
        cur = best.get(k)
        if cur is None or key > (cur.get("started_at") or "", cur.get("id") or 0):
            best[k] = r
    return best


def assess_checks(check_runs: list[dict], required: list[tuple[str, str]], head_sha: str | None = None,
                  workflow_runs: list[dict] | None = None, labels: dict[str, str] | None = None,
                  na_reasons: dict[tuple[str, str], str] | None = None,
                  not_required: dict[tuple[str, str], str] | None = None) -> dict:
    """Required jobs are keyed by (workflow path, job name), so the same job name in two workflows
    never collides (Sentinel). A skipped iOS job counts as green only when ios.yml's own `changes`
    job concluded success at the same head sha. Any other skip, a skip with that `changes` missing,
    pending or not successful, or a run that can't be mapped to its workflow, is not green.
    A job that cannot run on a pull_request is N/A (listed, not hidden, not a missing check).
    `not_required` jobs are listed but never a reason: the system-bars capture counts as
    skipped (not required); other job-level continue-on-error jobs are reported, not required.
    Duo is never in `not_required`."""
    runs = latest_runs(check_runs, head_sha, suite_to_workflow(workflow_runs or []))
    labels = labels or {}
    na_reasons = na_reasons or {}
    not_required = not_required or {}
    ch = runs.get((IOS_WORKFLOW, CHANGES_JOB))
    changes_passed = bool(ch and ch.get("status") == "completed" and ch.get("conclusion") == "success")
    rows, bad = [], []
    for wf, name in required:
        label = f"{labels.get(wf, wf)} / {name}"
        nr = not_required.get((wf, name))
        if nr and nr.startswith("skipped"):
            rows.append((label, nr))
            continue
        if (wf, name) in na_reasons:
            rows.append((label, na_reasons[(wf, name)]))
            continue
        r = runs.get((wf, name))
        if r is None:
            state = UNMAPPED if (None, name) in runs else "missing"
        elif r.get("status") != "completed":
            state = r.get("status") or "pending"
        else:
            state = r.get("conclusion") or "no conclusion"
            if state == "skipped" and not (wf == IOS_WORKFLOW and name == CHANGES_JOB):
                if wf != IOS_WORKFLOW:
                    state = "skipped (not an iOS path-filter job)"
                else:
                    state = SKIP_GREEN if changes_passed else "skipped (changes did not pass at this head)"
        if state in ("success", SKIP_GREEN):
            rows.append((label, state))
        elif nr:
            rows.append((label, f"{state} ({nr})"))
        else:
            rows.append((label, state))
            bad.append(f"{label}: {state}")
    return {"rows": rows, "bad": bad}


def overlap(pr_files: list[str], base_files: list[str]) -> list[str]:
    return sorted(set(pr_files) & set(base_files))


def verdict(*, pr: dict, checks: dict, signs: dict, overlap_files: list[str], warnings: list[str],
            overlap_blocks: bool = True, expect_head: str | None = None) -> tuple[bool, list[str]]:
    reasons: list[str] = []
    head = (pr.get("head_sha") or "").lower()
    if expect_head and not (head and (head.startswith(expect_head.lower()) or expect_head.lower().startswith(head))):
        reasons.append(f"stale run: it was started for {expect_head[:8]}, the PR head is now {head[:8] or 'unknown'}")
    if pr.get("state") != "open":
        reasons.append(f"PR is {pr.get('state')}{' (merged)' if pr.get('merged') else ''}")
    if pr.get("base") != TARGET_BASE:
        reasons.append(f"base is {pr.get('base')}, not {TARGET_BASE}")
    if checks["bad"]:
        reasons.append(f"{len(checks['bad'])} required check(s) not green")
    _, device_reason = assess_device_line(pr.get("device_line"), pr.get("head_sha"))
    if device_reason:
        reasons.append(device_reason)
    n = len(signs["valid"])
    if n < REQUIRED_SIGNS:
        reasons.append(f"{n}/{REQUIRED_SIGNS} non-author signs at this head")
    pending = pr.get("pending_reviewers")
    if pending is None:
        reasons.append("reviewer state was not read")
    elif pending:
        reasons.append("reviewer pending: " + ", ".join(pending))
    if overlap_files and overlap_blocks:
        reasons.append(f"{len(overlap_files)} file(s) also changed on the base since the merge-base: "
                       "forward-merge or confirm the hunks are disjoint")
    # Truncated data can hide an author or a file: fail closed.
    reasons += [w for w in warnings if w.startswith("INCOMPLETE")]
    return (not reasons), reasons


def render(report: dict) -> str:
    pr, checks, signs = report["pr"], report["checks"], report["signs"]
    out = [f"Merge readiness for #{pr['number']} at {pr['head_sha']}" + (" (check)" if report.get("overlap_blocks") is False else " (report-only)"),
           f"Base {pr['base']} at {report['base_head'][:8]}, merge-base {report['merge_base'][:8]}",
           f"Commit authors on the PR: {', '.join(report['author_display']) or '(none)'}",
           ""]
    n_na = sum(1 for _, s in checks["rows"] if s.startswith("N/A"))
    n_nr = sum(1 for _, s in checks["rows"] if "not required" in s)
    n_req = len(checks["rows"]) - n_na - n_nr
    n_green = n_req - len(checks["bad"])
    head = f"Checks ({n_green}/{n_req} green"
    extras = []
    if n_na:
        extras.append(f"{n_na} N/A")
    if n_nr:
        extras.append(f"{n_nr} not required")
    out.append(head + (f", {', '.join(extras)}):" if extras else "):"))
    marks = []
    for n, s in checks["rows"]:
        if s.startswith("N/A"):
            mark = "n/a"
        elif s in ("success", SKIP_GREEN) or s.startswith("skipped (not required)"):
            mark = "ok "
        elif "not required" in s:
            mark = "-- "
        else:
            mark = "NO "
        marks.append(f"  {mark} {n}: {s}")
    out += marks
    display, _ = assess_device_line(pr.get("device_line"), pr.get("head_sha"))
    out += ["", f"Device line: {display}"]
    out += ["", f"Signs ({len(signs['valid'])}/{REQUIRED_SIGNS} non-author at {pr['head_sha'][:8]}):"]
    out += [f"  ok  {n} {u}".rstrip() for n, u in signs["valid"].items()] or ["  (none)"]
    out += [f"  --  not counted: {r}" for r in signs["rejected"]]
    pend = pr.get("pending_reviewers")
    out += ["", "Reviewers: " + ("state not read" if pend is None else ("none pending" if not pend else "; ".join(pend)))]
    ov = report["overlap"]
    out += ["", f"Overlap with {pr['base']} since the merge-base ({len(ov)} file(s); "
            f"PR changes {report['pr_file_count']}, base changed {report['base_file_count']}):"]
    out += [f"  {f}" for f in ov] or ["  (none)"]
    if ov and report.get("overlap_blocks") is False:
        out.append("  (note only in the check: a reviewer confirms the hunks are disjoint or asks for a forward-merge)")
    for w in report["warnings"]:
        out.append(f"WARNING: {w}")
    out.append("")
    out.append("READY" if report["ready"] else "NOT READY: " + "; ".join(report["reasons"]))
    return "\n".join(out)


def build_report(*, pr: dict, base_head: str, merge_base: str, workflows: list[dict], check_runs: list[dict],
                 commits: list[dict], postings: list[dict], pr_files: list[str], base_files: list[str],
                 workflow_runs: list[dict] | None = None, warnings: list[str] | None = None,
                 overlap_blocks: bool = True, expect_head: str | None = None) -> dict:
    warnings = list(warnings or [])
    required = required_jobs(workflows)
    if not required:
        warnings.append("INCOMPLETE: no job names found in ios.yml/ci.yml")
    labels = {wf["path"]: workflow_display_name(wf["path"], wf["text"]) for wf in workflows}
    authors = commit_author_names(commits)
    display = commit_author_display(commits)
    outside = off_roster(display)
    if outside:
        # Report-only (Atlas): never a reason, never changes READY or NOT READY.
        warnings.append(f"ROSTER: commit author(s) outside the bot roster ({', '.join(ROSTER)}): "
                        f"{', '.join(outside)}. Report-only; does not change the verdict")
    checks = assess_checks(check_runs, required, pr["head_sha"], workflow_runs or [], labels,
                           job_na_reasons(workflows, pr.get("head_branch")),
                           job_not_required_reasons(workflows))
    signs = collect_signs(postings, pr["head_sha"], authors)
    ov = overlap(pr_files, base_files)
    ready, reasons = verdict(pr=pr, checks=checks, signs=signs, overlap_files=ov, warnings=warnings,
                             overlap_blocks=overlap_blocks, expect_head=expect_head)
    return {"pr": pr, "base_head": base_head, "merge_base": merge_base,
            "required": [list(r) for r in required],
            "author_names": sorted(authors), "author_display": display, "off_roster_authors": outside, "checks": checks, "signs": signs, "overlap": ov,
            "pr_file_count": len(set(pr_files)), "base_file_count": len(set(base_files)),
            "warnings": warnings, "overlap_blocks": overlap_blocks, "ready": ready, "reasons": reasons}


# ---------- GitHub fetch (gh CLI, read-only unless --comment) ----------

def gh_api(path: str):
    out = subprocess.run(["gh", "api", "-H", "Accept: application/vnd.github+json", path],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def gh_list(path: str, key: str | None = None, limit_pages: int = 30) -> list:
    items: list = []
    sep = "&" if "?" in path else "?"
    for page in range(1, limit_pages + 1):
        data = gh_api(f"{path}{sep}per_page={PAGE}&page={page}")
        chunk = data.get(key, []) if key else data
        items += chunk
        if len(chunk) < PAGE:
            break
    return items


def fetch(repo: str, number: int) -> dict:
    p = gh_api(f"repos/{repo}/pulls/{number}")
    head = p["head"]["sha"]
    base_ref = p["base"]["ref"]
    pr = {"number": number, "head_sha": head, "head_branch": p["head"].get("ref"),
          "base": base_ref, "state": p["state"],
          "merged": bool(p.get("merged_at")), "device_line": parse_device_line(p.get("body"))}
    warnings: list[str] = []
    base_head = gh_api(f"repos/{repo}/commits/{base_ref}")["sha"]
    cmp_pr = gh_api(f"repos/{repo}/compare/{base_head}...{head}?per_page=1")
    merge_base = cmp_pr["merge_base_commit"]["sha"]
    workflows = []
    for path in WORKFLOWS:
        c = gh_api(f"repos/{repo}/contents/{path}?ref={base_head}")
        workflows.append({"path": path, "text": base64.b64decode(c["content"]).decode()})
    check_runs = gh_list(f"repos/{repo}/commits/{head}/check-runs?filter=all", key="check_runs")
    # Map each check run to its workflow via its check suite (Sentinel). Unmapped runs never count.
    workflow_runs = [{"check_suite_id": w.get("check_suite_id"), "path": w.get("path"), "name": w.get("name"),
                      "head_sha": w.get("head_sha")}
                     for w in gh_list(f"repos/{repo}/actions/runs?head_sha={head}", key="workflow_runs")]
    commits = gh_list(f"repos/{repo}/pulls/{number}/commits", limit_pages=3)
    if len(commits) >= MAX_PR_COMMITS:
        warnings.append(f"INCOMPLETE: PR has {len(commits)}+ commits; GitHub lists at most {MAX_PR_COMMITS}, "
                        "so some authors may be unseen")
    postings = [{"kind": "comment", "body": c.get("body"), "url": c.get("html_url"),
                 "login": (c.get("user") or {}).get("login")}
                for c in gh_list(f"repos/{repo}/issues/{number}/comments")]
    reviews = gh_list(f"repos/{repo}/pulls/{number}/reviews")
    postings += [{"kind": "review", "body": r.get("body"), "state": r.get("state"), "url": r.get("html_url"),
                  "login": (r.get("user") or {}).get("login")}
                 for r in reviews]
    pr["pending_reviewers"] = pending_reviewers(
        [u.get("login") or "(unknown)" for u in p.get("requested_reviewers") or []],
        [t.get("slug") or t.get("name") or "(unknown)" for t in p.get("requested_teams") or []],
        [{"login": (r.get("user") or {}).get("login"), "state": r.get("state")} for r in reviews])
    pr_files = [f["filename"] for f in gh_list(f"repos/{repo}/pulls/{number}/files")]
    if p.get("changed_files") and len(pr_files) < p["changed_files"]:
        warnings.append(f"INCOMPLETE: listed {len(pr_files)} of {p['changed_files']} PR files")
    base_files: list[str] = []
    if pr["merged"] or pr["state"] != "open":
        warnings.append("PR is not open: overlap not computed (the base already contains or dropped it)")
    elif merge_base != base_head:
        cmp_base = gh_api(f"repos/{repo}/compare/{merge_base}...{base_head}")
        base_files = [f["filename"] for f in cmp_base.get("files", [])]
        if len(base_files) >= MAX_COMPARE_FILES:
            warnings.append(f"INCOMPLETE: base changed {len(base_files)}+ files since the merge-base "
                            f"(compare lists at most {MAX_COMPARE_FILES}); overlap may be missing files")
    return dict(pr=pr, base_head=base_head, merge_base=merge_base, workflows=workflows, check_runs=check_runs,
                workflow_runs=workflow_runs,
                commits=commits, postings=postings, pr_files=pr_files, base_files=base_files, warnings=warnings)


def default_repo() -> str:
    out = subprocess.run(["gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
                         check=True, capture_output=True, text=True).stdout.strip()
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Report-only merge readiness for one PR (#556).")
    ap.add_argument("pr", type=int)
    ap.add_argument("--repo", help="owner/name (default: gh repo view)")
    ap.add_argument("--json", action="store_true", help="print the report as JSON")
    ap.add_argument("--comment", action="store_true", help="also post the text report as a PR comment")
    ap.add_argument("--check", action="store_true",
                    help="enforcing mode for the merge-readiness workflow: exit 2 when NOT READY, overlap is a note")
    ap.add_argument("--expect-head", metavar="SHA", help="NOT READY if the PR head is no longer this sha (stale run)")
    args = ap.parse_args(argv)
    try:
        repo = args.repo or default_repo()
        report = build_report(**fetch(repo, args.pr), overlap_blocks=not args.check, expect_head=args.expect_head)
    except (subprocess.CalledProcessError, KeyError, ValueError) as e:
        detail = getattr(e, "stderr", "") or str(e)
        print(f"merge-readiness: could not fetch #{args.pr}: {detail.strip()}", file=sys.stderr)
        return 1
    text = render(report)
    print(json.dumps(report, indent=2) if args.json else text)
    if args.comment:
        subprocess.run(["gh", "pr", "comment", str(args.pr), "--repo", repo, "--body-file", "-"],
                       input=text + "\n", text=True, check=True)
    if args.check and not report["ready"]:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
