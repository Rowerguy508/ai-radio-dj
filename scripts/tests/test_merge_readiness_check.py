"""Offline tests for the enforcing `merge-readiness` check (#556): rule 4, --check, --expect-head,
rule 1 against this repo's real ios.yml and ci.yml, and the workflow file's constraints.
No network: fetch and subprocess are never called for real.
Run: python3 -m unittest discover -s scripts/tests -v   -Atlas"""
import copy
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.dirname(HERE))
import merge_readiness_report as m  # noqa: E402

HEAD = "6d5a15054d340a344e47810e928e6ce617dc8ea6"
IOS, CI = ".github/workflows/ios.yml", ".github/workflows/ci.yml"
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "merge-readiness.yml")


def fixture():
    with open(os.path.join(HERE, "fixtures", "pr_ready.json")) as f:
        return json.load(f)


def read(path):
    with open(os.path.join(ROOT, path)) as f:
        return f.read()


class NoNetwork(unittest.TestCase):
    def setUp(self):
        p = mock.patch.object(m.subprocess, "run", side_effect=AssertionError("no network in tests"))
        p.start()
        self.addCleanup(p.stop)


class PendingReviewers(NoNetwork):
    """#556 rule 4. `pending_reviewers([users], [teams], [{login, state}])`."""

    def test_nobody_pending(self):
        self.assertEqual(m.pending_reviewers([], [], []), [])

    def test_requested_users_and_teams_are_pending(self):
        got = m.pending_reviewers(["Rowerguy508"], ["bots"], [])
        self.assertEqual(got, ["requested reviewer: Rowerguy508", "requested team: bots"])

    def test_unanswered_change_request_is_pending(self):
        got = m.pending_reviewers([], [], [{"login": "a", "state": "CHANGES_REQUESTED"}])
        self.assertEqual(got, ["changes requested by a, not answered"])

    def test_a_comment_review_does_not_answer_a_change_request(self):
        got = m.pending_reviewers([], [], [{"login": "a", "state": "CHANGES_REQUESTED"},
                                           {"login": "a", "state": "COMMENTED"},
                                           {"login": "a", "state": "PENDING"}])
        self.assertEqual(got, ["changes requested by a, not answered"])

    def test_approval_or_dismissal_answers_a_change_request(self):
        for state in ("APPROVED", "DISMISSED"):
            got = m.pending_reviewers([], [], [{"login": "a", "state": "CHANGES_REQUESTED"},
                                               {"login": "a", "state": state}])
            self.assertEqual(got, [], state)

    def test_a_later_change_request_after_approval_is_pending(self):
        got = m.pending_reviewers([], [], [{"login": "a", "state": "APPROVED"},
                                           {"login": "a", "state": "changes_requested"}])
        self.assertEqual(got, ["changes requested by a, not answered"])

    def test_each_login_is_tracked_separately(self):
        got = m.pending_reviewers([], [], [{"login": "a", "state": "CHANGES_REQUESTED"},
                                           {"login": "b", "state": "APPROVED"}])
        self.assertEqual(got, ["changes requested by a, not answered"])

    def test_fixture_with_no_pending_reviewers_is_ready(self):
        r = m.build_report(**fixture())
        self.assertTrue(r["ready"], r["reasons"])
        self.assertIn("Reviewers: none pending", m.render(r))

    def test_a_pending_reviewer_blocks_an_otherwise_ready_pr(self):
        f = fixture()
        f["pr"] = dict(f["pr"], pending_reviewers=["requested reviewer: Rowerguy508"])
        r = m.build_report(**f)
        self.assertFalse(r["ready"])
        self.assertEqual(r["reasons"], ["reviewer pending: requested reviewer: Rowerguy508"])
        self.assertIn("Reviewers: requested reviewer: Rowerguy508", m.render(r))

    def test_reviewer_state_not_read_fails_closed(self):
        f = fixture()
        f["pr"].pop("pending_reviewers")
        r = m.build_report(**f)
        self.assertEqual(r["reasons"], ["reviewer state was not read"])
        self.assertIn("Reviewers: state not read", m.render(r))

    def test_fetch_reads_requested_reviewers_teams_and_review_states(self):
        pr_json = {"head": {"sha": HEAD, "ref": "x"}, "base": {"ref": "integration/device-duo"}, "state": "open",
                   "merged_at": None, "changed_files": 0, "body": "Device: NOT TESTED",
                   "requested_reviewers": [{"login": "Rowerguy508"}], "requested_teams": [{"slug": "bots"}]}

        def api(path):
            if path.endswith("/pulls/9"):
                return pr_json
            if "/commits/integration" in path:
                return {"sha": "b" * 40}
            if "/compare/" in path:
                return {"merge_base_commit": {"sha": "b" * 40}, "files": []}
            return {"content": "bmFtZTogeAo="}

        def lst(path, key=None, limit_pages=30):
            if path.endswith("/pulls/9/reviews"):
                return [{"user": {"login": "Rowerguy508"}, "state": "CHANGES_REQUESTED", "body": "no"}]
            return []
        with mock.patch.object(m, "gh_api", side_effect=api), mock.patch.object(m, "gh_list", side_effect=lst):
            got = m.fetch("o/r", 9)
        self.assertEqual(got["pr"]["pending_reviewers"],
                         ["requested reviewer: Rowerguy508", "requested team: bots",
                          "changes requested by Rowerguy508, not answered"])


class CheckMode(NoNetwork):
    def test_overlap_blocks_the_report_but_not_the_check(self):
        f = fixture()
        f["base_files"] = ["README.md"]
        f["pr_files"] = ["README.md"]
        report = m.build_report(**f)
        self.assertFalse(report["ready"])
        self.assertIn("also changed on the base", report["reasons"][0])
        check = m.build_report(**f, overlap_blocks=False)
        self.assertTrue(check["ready"], check["reasons"])
        text = m.render(check)
        self.assertIn("(check)", text.splitlines()[0])
        self.assertIn("  README.md", text)  # still shown
        self.assertIn("note only in the check", text)

    def test_check_mode_still_fails_for_every_other_reason(self):
        f = fixture()
        f["postings"] = f["postings"][:1]
        f["base_files"] = f["pr_files"] = ["README.md"]
        r = m.build_report(**f, overlap_blocks=False)
        self.assertEqual(r["reasons"], ["1/2 non-author signs at this head"])

    def test_expect_head_matching_prefix_or_full_is_fine(self):
        for e in (HEAD, HEAD[:8], HEAD.upper()):
            r = m.build_report(**fixture(), expect_head=e)
            self.assertTrue(r["ready"], (e, r["reasons"]))

    def test_expect_head_mismatch_is_a_stale_run(self):
        r = m.build_report(**fixture(), expect_head="e40db68411f7f058da8cd3d435dee97d32d5ac4b")
        self.assertFalse(r["ready"])
        self.assertEqual(r["reasons"], ["stale run: it was started for e40db684, the PR head is now 6d5a1505"])

    def _main(self, report_fixture, argv):
        with mock.patch.object(m, "fetch", return_value=report_fixture), \
                mock.patch.object(m, "default_repo", return_value="o/r"), mock.patch("builtins.print"):
            return m.main(argv)

    def test_check_exit_codes(self):
        self.assertEqual(self._main(fixture(), ["900", "--check"]), 0)
        bad = fixture()
        bad["postings"] = []
        self.assertEqual(self._main(bad, ["900", "--check"]), 2)
        # without --check a NOT READY report is still exit 0 (report-only, unchanged)
        self.assertEqual(self._main(bad, ["900"]), 0)

    def test_check_mode_fetch_error_is_exit_1(self):
        with mock.patch.object(m, "fetch", side_effect=KeyError("x")), \
                mock.patch.object(m, "default_repo", return_value="o/r"), mock.patch("sys.stderr"):
            self.assertEqual(m.main(["900", "--check"]), 1)

    def test_check_passes_expect_head_through(self):
        self.assertEqual(self._main(fixture(), ["900", "--check", "--expect-head", "e40db684"]), 2)
        self.assertEqual(self._main(fixture(), ["900", "--check", "--expect-head", HEAD[:8]]), 0)


# ---- rule 1 against this repo's real workflows ----

WRUNS = [{"check_suite_id": 1, "path": IOS, "name": "iOS"}, {"check_suite_id": 2, "path": CI, "name": "CI"}]


def check_run(id, name, suite, conclusion="success", status="completed"):
    return {"id": id, "name": name, "status": status, "conclusion": conclusion, "started_at": "1",
            "head_sha": HEAD, "check_suite": {"id": suite}}


class RepoJobs(NoNetwork):
    """Every job of the real ios.yml and ci.yml, at HEAD. Path-skipped jobs count as success."""
    NA = "System vertical bars capture (Xcode 27.2, iPad iOS 27.2)"  # skipped, not required

    def setUp(self):
        super().setUp()
        self.workflows = [{"path": IOS, "text": read(IOS)}, {"path": CI, "text": read(CI)}]
        self.required = m.required_jobs(self.workflows)
        self.runs = []
        i = 0
        for wf, name in self.required:
            if name == self.NA:
                continue
            i += 1
            self.runs.append(check_run(i, name, 1 if wf == IOS else 2))

    def report(self, runs=None, **kw):
        f = fixture()
        f.update(workflows=self.workflows, check_runs=self.runs if runs is None else runs, workflow_runs=WRUNS)
        return m.build_report(**f, **kw)

    def swap(self, name, **changes):
        out = []
        for r in self.runs:
            out.append(dict(r, **changes) if r["name"] == name else r)
        return out

    def test_all_green_is_ready_and_names_duo_and_mini_route(self):
        r = self.report()
        self.assertTrue(r["ready"], r["reasons"])
        text = m.render(r)
        for name in ("Duo UI tests (Xcode 27.2, iOS 27.2)", "Mini route", "Mini route script tests",
                     "Release archive (Xcode 27.2, unsigned)"):
            self.assertIn(f"  ok  iOS / {name}: success", text)
        self.assertIn("  ok  iOS / " + self.NA + ": skipped (not required)", text)
        self.assertRegex(m.render(r).splitlines()[4], r"Checks \(\d+/\d+ green, 1 not required\)")

    def test_duo_job_missing_failed_or_cancelled_is_not_ready(self):
        duo = "Duo UI tests (Xcode 27.2, iOS 27.2)"
        for runs in ([r for r in self.runs if r["name"] != duo],
                     self.swap(duo, conclusion="failure"),
                     self.swap(duo, conclusion="cancelled"),
                     self.swap(duo, status="in_progress", conclusion=None)):
            r = self.report(runs)
            self.assertFalse(r["ready"])
            self.assertEqual(r["reasons"], ["1 required check(s) not green"])
            self.assertIn("iOS / " + duo, r["checks"]["bad"][0])

    def test_mini_route_jobs_missing_or_red_are_not_ready(self):
        for name in ("Mini route", "Mini route script tests"):
            for runs in ([r for r in self.runs if r["name"] != name], self.swap(name, conclusion="failure")):
                r = self.report(runs)
                self.assertFalse(r["ready"], name)
                self.assertIn(name, r["checks"]["bad"][0])

    def test_path_skipped_jobs_count_as_success_when_changes_passed(self):
        runs = self.runs
        for name in ("Duo UI tests (Xcode 27.2, iOS 27.2)", "Mini route", "Mini route script tests",
                     "iOS simulator build", "Release archive (Xcode 27.2, unsigned)"):
            runs = [dict(r, conclusion="skipped") if r["name"] == name else r for r in runs]
        r = self.report(runs)
        self.assertTrue(r["ready"], r["reasons"])
        self.assertIn("  ok  iOS / Duo UI tests (Xcode 27.2, iOS 27.2): " + m.SKIP_GREEN, m.render(r))

    def test_skips_do_not_count_when_changes_did_not_pass(self):
        runs = [dict(r, conclusion="skipped") if r["name"] == "Duo UI tests (Xcode 27.2, iOS 27.2)" else r
                for r in self.runs]
        runs = [dict(r, conclusion="failure") if r["name"] == "changes" and r["check_suite"]["id"] == 1 else r
                for r in runs]
        r = self.report(runs)
        self.assertFalse(r["ready"])
        self.assertTrue(any("Duo UI tests" in b for b in r["checks"]["bad"]))

    def test_a_green_run_at_another_sha_does_not_count(self):
        runs = [dict(r, head_sha="a" * 40) if r["name"] == "Mini route" else r for r in self.runs]
        r = self.report(runs)
        self.assertFalse(r["ready"])
        self.assertIn("Mini route: missing", r["checks"]["bad"][0])

    def test_this_workflows_own_jobs_are_not_required(self):
        names = [n for _, n in self.required]
        self.assertNotIn("merge-readiness", names)
        self.assertNotIn("Merge readiness script tests", names)



    def test_bars_job_is_never_a_reason_even_when_red(self):
        runs = self.runs + [check_run(99, self.NA, 1, conclusion="failure")]
        r = self.report(runs)
        self.assertTrue(r["ready"], r["reasons"])
        self.assertFalse(any(self.NA in b for b in r["checks"]["bad"]))
        # Still listed as skipped (not required), not as a failure that blocks.
        self.assertTrue(any(self.NA in n and s == "skipped (not required)" for n, s in r["checks"]["rows"]))

    def test_mini_route_jobs_are_required_when_present_and_not_skipped(self):
        # Already covered by test_mini_route_jobs_missing_or_red_are_not_ready; pin the skip case too.
        for name in ("Mini route", "Mini route script tests"):
            runs = [dict(r, conclusion="skipped") if r["name"] == name else r for r in self.runs]
            r = self.report(runs)
            self.assertTrue(r["ready"], (name, r["reasons"]))
            self.assertIn(m.SKIP_GREEN, dict(r["checks"]["rows"])["iOS / " + name])


class ContinueOnError(NoNetwork):
    """Job-level continue-on-error in ios.yml is reported, not required, except Duo."""

    def test_real_ios_yml_only_duo_is_job_level_continue_on_error_and_duo_stays_required(self):
        ios = read(IOS)
        jobs = {j["name"] or j["id"]: j for j in m._parse_jobs(ios)}
        self.assertTrue(jobs[m.DUO_UI_JOB]["continue_on_error"])
        coe = [n for n, j in jobs.items() if j.get("continue_on_error")]
        self.assertEqual(coe, [m.DUO_UI_JOB], coe)
        nr = m.job_not_required_reasons([{"path": IOS, "text": ios}])
        self.assertNotIn((IOS, m.DUO_UI_JOB), nr)
        self.assertEqual(nr[(IOS, m.BARS_JOB)], "skipped (not required)")

    def test_step_level_continue_on_error_is_ignored(self):
        text = """
name: iOS
on:
  pull_request:
jobs:
  core:
    name: Core
    steps:
      - name: x
        continue-on-error: true
        run: true
"""
        jobs = m._parse_jobs(text)
        self.assertEqual(jobs[0]["name"], "Core")
        self.assertFalse(jobs[0]["continue_on_error"])
        self.assertEqual(m.job_not_required_reasons([{"path": IOS, "text": text}]), {})

    def test_a_non_duo_continue_on_error_job_can_be_red_and_the_pr_stays_ready(self):
        text = """
name: iOS
on:
  pull_request:
jobs:
  changes:
    runs-on: ubuntu-latest
  flaky:
    name: Flaky hosted
    continue-on-error: true
  duo-ui-xcode-27:
    name: Duo UI tests (Xcode 27.2, iOS 27.2)
    continue-on-error: true
"""
        wf = [{"path": IOS, "text": text}]
        required = m.required_jobs(wf)
        runs = [check_run(1, "changes", 1),
                check_run(2, "Flaky hosted", 1, conclusion="failure"),
                check_run(3, m.DUO_UI_JOB, 1)]
        checks = m.assess_checks(runs, required, HEAD, WRUNS, {IOS: "iOS"},
                                 m.job_na_reasons(wf), m.job_not_required_reasons(wf))
        self.assertEqual(checks["bad"], [])
        self.assertIn(("iOS / Flaky hosted", "failure (reported, not required (continue-on-error))"), checks["rows"])
        self.assertIn(("iOS / " + m.DUO_UI_JOB, "success"), checks["rows"])

        # Duo red is still a reason, even with continue-on-error.
        runs[2] = check_run(3, m.DUO_UI_JOB, 1, conclusion="failure")
        checks = m.assess_checks(runs, required, HEAD, WRUNS, {IOS: "iOS"},
                                 m.job_na_reasons(wf), m.job_not_required_reasons(wf))
        self.assertTrue(any(m.DUO_UI_JOB in b and "failure" in b for b in checks["bad"]), checks["bad"])
        self.assertFalse(any("Flaky" in b for b in checks["bad"]), checks["bad"])


class SignsUseTheName(NoNetwork):
    """#556 rule 3: the signer is the -Name. Every posting here is the same GitHub login."""

    def test_two_names_from_one_login_count_two(self):
        f = fixture()
        f["postings"] = [{"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo\n\nok", "url": "1", "login": "Rowerguy508"},
                         {"kind": "review", "state": "COMMENTED", "body": f"SIGN {HEAD[:8]} -Sentinel", "url": "2",
                          "login": "Rowerguy508"}]
        r = m.build_report(**f)
        self.assertEqual(sorted(r["signs"]["valid"]), ["Echo", "Sentinel"])
        self.assertTrue(r["ready"], r["reasons"])

    def test_one_name_twice_counts_once(self):
        f = fixture()
        f["postings"] = [{"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "1"},
                         {"kind": "comment", "body": f"SIGN {HEAD} -Echo", "url": "2"}]
        r = m.build_report(**f)
        self.assertEqual(r["reasons"], ["1/2 non-author signs at this head"])

    def test_a_signer_who_authored_a_commit_is_excluded(self):
        f = fixture()
        f["commits"] = f["commits"] + [{"commit": {"author": {"name": "Atlas"}, "message": "x -Atlas"}}]
        f["postings"] = [{"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "1"},
                         {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Atlas", "url": "2"}]
        r = m.build_report(**f)
        self.assertEqual(sorted(r["signs"]["valid"]), ["Echo"])
        self.assertIn("Atlas: is a commit author on this PR", r["signs"]["rejected"])
        self.assertFalse(r["ready"])

    def test_a_co_author_is_excluded_too(self):
        f = fixture()
        f["commits"] = f["commits"] + [{"commit": {"author": {"name": "Fry"},
                                                    "message": "x\n\nCo-authored-by: Sentinel <s@x>"}}]
        f["postings"] = [{"kind": "comment", "body": f"SIGN {HEAD[:8]} -Sentinel", "url": "1"},
                         {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "2"}]
        self.assertFalse(m.build_report(**f)["ready"])

    def test_a_sign_at_an_older_head_does_not_count(self):
        f = fixture()
        f["postings"] = [{"kind": "comment", "body": "SIGN 1111111a -Echo", "url": "1"},
                         {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Sentinel", "url": "2"}]
        r = m.build_report(**f)
        self.assertEqual(r["reasons"], ["1/2 non-author signs at this head"])



class RelayedSigns(NoNetwork):
    """Orion, 5 Dec: a relayed SIGN from the shared account counts; naming the author still fails."""

    RELAY = f"SIGN {HEAD[:8]} -Nova (relayed verbatim by Orion; review: /workspace/patches/740-review.md)"

    def _postings(self, body, name_login="Rowerguy508", extra=None):
        posts = [{"kind": "comment", "body": body, "url": "u/relay", "login": name_login},
                 {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "u/echo", "login": "Rowerguy508"}]
        if extra:
            posts.extend(extra)
        return posts

    def test_parse_accepts_the_relayed_form_from_740(self):
        self.assertEqual(m.parse_sign(self.RELAY, HEAD), ("Nova", None))
        self.assertTrue(m.sign_is_relayed(self.RELAY))
        self.assertFalse(m.sign_is_relayed(f"SIGN {HEAD[:8]} -Echo"))
        # Other trailing text is still malformed.
        self.assertIsNone(m.parse_sign(f"SIGN {HEAD[:8]} -Nova (please take a look)", HEAD)[0])

    def test_relayed_sign_from_the_shared_account_counts_when_the_name_is_not_an_author(self):
        f = fixture()
        # Fixture authors are Fry, Nova, Atlas. Use Sentinel as the relayed name.
        body = f"SIGN {HEAD[:8]} -Sentinel (relayed verbatim by Orion; review: /workspace/patches/x.md)"
        f["postings"] = [{"kind": "comment", "body": body, "url": "u/rel", "login": "Rowerguy508"},
                         {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "u/echo", "login": "Rowerguy508"}]
        r = m.build_report(**f)
        self.assertEqual(sorted(r["signs"]["valid"]), ["Echo", "Sentinel"])
        self.assertTrue(r["ready"], r["reasons"])

    def test_relayed_sign_naming_the_author_still_fails(self):
        f = fixture()
        # Nova is a commit author on the fixture PR.
        f["postings"] = self._postings(self.RELAY)
        r = m.build_report(**f)
        self.assertNotIn("Nova", r["signs"]["valid"])
        self.assertIn("Nova: is a commit author on this PR", r["signs"]["rejected"])
        self.assertEqual(r["reasons"], ["1/2 non-author signs at this head"])

    def test_relayed_sign_from_another_login_does_not_count(self):
        f = fixture()
        body = f"SIGN {HEAD[:8]} -Sentinel (relayed verbatim by Orion)"
        f["postings"] = [{"kind": "comment", "body": body, "url": "u/rel", "login": "someone-else"},
                         {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "u/echo", "login": "Rowerguy508"}]
        r = m.build_report(**f)
        self.assertNotIn("Sentinel", r["signs"]["valid"])
        self.assertIn("Sentinel: relayed sign is only counted from the shared GitHub account",
                      r["signs"]["rejected"])
        self.assertFalse(r["ready"])

    def test_relayed_sign_without_a_login_fails_closed(self):
        f = fixture()
        body = f"SIGN {HEAD[:8]} -Sentinel (relayed verbatim by Orion)"
        f["postings"] = [{"kind": "comment", "body": body, "url": "u/rel"},
                         {"kind": "comment", "body": f"SIGN {HEAD[:8]} -Echo", "url": "u/echo"}]
        r = m.build_report(**f)
        self.assertNotIn("Sentinel", r["signs"]["valid"])
        self.assertFalse(r["ready"])

    def test_fetch_passes_the_comment_login_through(self):
        def api(path):
            if path.endswith("/pulls/9"):
                return {"head": {"sha": HEAD, "ref": "x"}, "base": {"ref": "integration/device-duo"},
                        "state": "open", "merged_at": None, "changed_files": 0,
                        "body": "Device: NOT TESTED", "requested_reviewers": [], "requested_teams": []}
            if "/commits/integration" in path:
                return {"sha": "b" * 40}
            if "/compare/" in path:
                return {"merge_base_commit": {"sha": "b" * 40}, "files": []}
            return {"content": "bmFtZTogeAo="}

        def lst(path, key=None, limit_pages=30):
            if path.endswith("/issues/9/comments"):
                return [{"body": f"SIGN {HEAD[:8]} -Sentinel (relayed verbatim by Orion)",
                         "html_url": "u", "user": {"login": "Rowerguy508"}}]
            return []
        with mock.patch.object(m, "gh_api", side_effect=api), mock.patch.object(m, "gh_list", side_effect=lst):
            got = m.fetch("o/r", 9)
        self.assertEqual(got["postings"][0]["login"], "Rowerguy508")
        self.assertTrue(m.sign_is_relayed(got["postings"][0]["body"]))


# ---- the workflow file: the constraints from the ask are pinned here ----

def run_blocks(text):
    """The text of each `run:` block (the `run: |` form and one-line `run: cmd`)."""
    blocks, lines, i = [], text.splitlines(), 0
    while i < len(lines):
        mo = re.match(r"^(\s*)(?:- )?run:\s*(.*)$", lines[i])
        if not mo:
            i += 1
            continue
        indent, rest = len(mo.group(1)), mo.group(2)
        if rest.strip() not in ("|", ">", "|-"):
            blocks.append(rest)
            i += 1
            continue
        body, i = [], i + 1
        while i < len(lines) and (not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > indent):
            body.append(lines[i])
            i += 1
        blocks.append("\n".join(l[indent + 2:] if l.strip() else "" for l in body) + "\n")
    return blocks


def job_blocks(text):
    """Map job id -> the job's YAML body (comment lines kept). jobs at 2 spaces."""
    code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
    lines = code.splitlines()
    try:
        start = lines.index("jobs:") + 1
    except ValueError:
        return {}
    out, current, buf = {}, None, []
    def flush():
        if current is not None:
            out[current] = "\n".join(buf) + "\n"
    for line in lines[start:]:
        m = re.match(r"^  ([A-Za-z_][\w-]*):\s*$", line)
        if m:
            flush()
            current, buf = m.group(1), [line]
        else:
            buf.append(line)
    flush()
    return out


class WorkflowFile(unittest.TestCase):
    def setUp(self):
        with open(WORKFLOW) as f:
            self.text = f.read()
        self.code = "\n".join(l for l in self.text.splitlines() if not l.lstrip().startswith("#"))

    def test_linux_only(self):
        runs_on = re.findall(r"^\s*runs-on:\s*(.+)$", self.code, re.M)
        self.assertEqual(runs_on, ["ubuntu-latest", "ubuntu-latest"])
        for bad in ("macos", "self-hosted", "xcode", "windows"):
            self.assertNotIn(bad, self.code.lower())

    def test_triggers_are_the_ones_the_ask_allows(self):
        on = self.code.split("\npermissions:")[0]
        self.assertIn("pull_request:", on)
        self.assertIn("branches: [integration/device-duo]", on)
        self.assertIn("pull_request_review:", on)
        for forbidden in ("schedule", "workflow_run", "pull_request_target", "workflow_dispatch", "issue_comment", "push:"):
            self.assertNotIn(forbidden, on)

    def test_read_only_permissions_and_token_only(self):
        self.assertNotRegex(self.code, r":\s*write\b")
        self.assertNotIn("write-all", self.code)
        self.assertRegex(self.code, r"(?m)^permissions:\n  contents: read\n")
        self.assertNotIn("secrets.", self.code)
        self.assertNotIn("vars.", self.code)
        self.assertNotIn("AERODJ", self.code)
        self.assertIn("GH_TOKEN: ${{ github.token }}", self.code)

    def test_check_is_named_merge_readiness_and_never_posts(self):
        self.assertRegex(self.code, r"(?m)^  merge-readiness:\n    name: merge-readiness\n")
        for forbidden in ("--comment", "gh pr comment", "gh pr review", "gh pr merge", "gh api -X", "--method"):
            self.assertNotIn(forbidden, self.code)

    def test_only_checkout_is_used_and_script_runs_in_check_mode(self):
        uses = re.findall(r"uses:\s*(\S+)", self.code)
        self.assertEqual(uses, ["actions/checkout@v4", "actions/checkout@v4"])
        self.assertIn("--check", self.code)
        self.assertIn('--expect-head "$EXPECT_HEAD"', self.code)

    def test_gate_job_checks_out_the_pr_base_sha(self):
        """Orion option A: only the gate job checks out the base; it never runs head code."""
        jobs = job_blocks(self.text)
        self.assertIn("merge-readiness", jobs)
        gate = jobs["merge-readiness"]
        self.assertIn("uses: actions/checkout@v4", gate)
        self.assertIn("ref: ${{ github.event.pull_request.base.sha }}", gate)
        self.assertIn("persist-credentials: false", gate)
        self.assertIn('got="$(git rev-parse HEAD)"', gate)
        self.assertIn('[ "$got" != "$BASE_SHA" ]', gate)
        self.assertIn("Base script has no --check", gate)
        self.assertIn('if [ "$enforce" -eq 0 ]; then', gate)
        # The gate has the token, but its checkout is the base, not the head.
        self.assertIn("GH_TOKEN: ${{ github.token }}", gate)
        self.assertNotIn("github.event.pull_request.head.sha }}", gate.split("EXPECT_HEAD:", 1)[0])
        self.assertNotIn("ref: ${{ github.sha }}", gate)
        self.assertNotIn("ref: ${{ github.event.pull_request.head.sha }}", gate)

    def test_tests_job_runs_pr_code_without_a_token(self):
        """Orion option A: tests use the default pull_request checkout, no token, no secrets."""
        jobs = job_blocks(self.text)
        self.assertIn("merge-readiness-tests", jobs)
        tests = jobs["merge-readiness-tests"]
        self.assertIn("uses: actions/checkout@v4", tests)
        self.assertIn("persist-credentials: false", tests)
        self.assertNotIn("ref:", tests)
        self.assertNotIn("github.event.pull_request.base.sha", tests)
        self.assertRegex(tests, r"(?m)^    permissions:\s*\{\}\s*$")
        for forbidden in ("secrets.", "vars.", "GH_TOKEN", "github.token", "GITHUB_TOKEN"):
            self.assertNotIn(forbidden, tests, forbidden)
        self.assertIn("python3 -m unittest discover -s scripts/tests", tests)

    def test_no_other_job_runs_head_code_with_a_token(self):
        jobs = job_blocks(self.text)
        self.assertEqual(set(jobs), {"merge-readiness", "merge-readiness-tests"})
        for name, body in jobs.items():
            has_token = any(s in body for s in ("GH_TOKEN", "github.token", "GITHUB_TOKEN", "secrets."))
            checks_out_base = "ref: ${{ github.event.pull_request.base.sha }}" in body
            checks_out_default = "uses: actions/checkout@v4" in body and "ref:" not in body
            if has_token:
                self.assertTrue(checks_out_base, f"{name} has a token but does not check out the base")
                self.assertFalse("ref:" not in body, f"{name} has a token and a default (PR) checkout")
            if checks_out_default:
                self.assertFalse(has_token, f"{name} runs head code with a token")

    def test_not_ready_exit_is_captured_under_bash_e(self):
        # The runner uses `bash -e`. A bare `python3 ...; rc=$?` never assigns rc when
        # the script exits 2, so the report never prints (run 47513390208).
        blocks = "\n".join(run_blocks(self.text))
        self.assertIn("|| rc=$?", blocks)

    def test_no_expression_is_expanded_inside_a_run_block(self):
        blocks = run_blocks(self.text)
        self.assertEqual(len(blocks), 2)
        for b in blocks:
            self.assertNotIn("${{", b)

    def test_run_blocks_parse_with_bash_n(self):
        for b in run_blocks(self.text):
            with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as f:
                f.write(b)
            try:
                r = subprocess.run(["bash", "-n", f.name], capture_output=True, text=True)
            finally:
                os.unlink(f.name)
            self.assertEqual(r.returncode, 0, r.stderr)

    def test_ios_yml_is_not_edited_by_this_workflow(self):
        self.assertNotIn("ios.yml", "\n".join(run_blocks(self.text)))


if __name__ == "__main__":
    unittest.main()
