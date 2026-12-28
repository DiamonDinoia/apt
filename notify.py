#!/usr/bin/env python3
"""Report the result of a workflow run on main to the repository owner.

A failed scheduled run is dispatched once more before a person hears of it,
because most network failures are gone by then. Any other failure opens one
issue per workflow, with the failed steps and the lines that say why. A failure
that the open issue shows already adds nothing, and a green run closes it.

Usage: notify.py [selftest]   (.github/workflows/notify.yml sets the environment)
"""

import json
import os
import re
import subprocess
import sys

BAD = ("failure", "cancelled", "timed_out")


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, stdout=subprocess.PIPE,
                          text=True).stdout


def cause(gh, run: str) -> str:
    """The failed steps of a run, each job with its FAIL lines, or with the
    last lines before the error when it has none."""
    api = "repos/{owner}/{repo}/actions"      # gh fills these in from GH_REPO
    out = []
    for job in json.loads(gh("api", f"{api}/runs/{run}/jobs?per_page=100"))["jobs"]:
        if job["conclusion"] not in BAD:
            continue
        steps = [s["name"] for s in job["steps"] if s["conclusion"] in BAD]
        out.append(f"{job['name']}: {', '.join(steps) or job['conclusion']}")
        try:
            # gh refuses text with color codes without the flag, and each log has them.
            log = gh("api", "--allow-escape-sequences", f"{api}/jobs/{job['id']}/logs")
        except subprocess.CalledProcessError:
            out.append("    no log")          # for example, a job that never started
            continue
        log = re.sub(r"\x1b\[[0-9;]*m", "", log)
        lines = [line.partition(" ")[2] for line in log.splitlines()]
        end = next((i for i, line in enumerate(lines)
                    if line.startswith("##[error]")), len(lines))
        why = [line for line in lines if line.startswith("FAIL")] \
            or lines[max(0, end - 10):end]
        out += [f"    {line[:200]}" for line in why[:20]]
    return "\n".join(out)


def report(gh, env: dict) -> None:
    workflow = env["WORKFLOW_REF"].partition("@")[0].rpartition("/")[2]
    label = workflow.removesuffix(".yml") + "-failure"
    url = env["RUN_URL"]
    issues = json.loads(gh("issue", "list", "--label", label, "--state", "open",
                           "--json", "number,body,comments"))
    if not set(BAD) & set(env["RESULTS"].split(",")):
        for issue in issues:
            gh("issue", "close", str(issue["number"]), "--comment",
               f"The run is green again: {url}")
        return
    why = cause(gh, env["RUN_ID"])
    # Dates, sizes and versions move each day; the cause is the text around them.
    bare = lambda text: re.sub(r"\d+", "", text.replace("\r", ""))
    if any(bare(why) in bare(text) for issue in issues
           for text in (issue["body"], *(c["body"] for c in issue["comments"]))):
        print("the open issue shows this failure already")
        return
    if env["EVENT"] == "schedule":
        print("a scheduled run failed; one more run decides")
        gh("workflow", "run", workflow, "--ref", "main")
        return
    body = (f"@{env['OWNER']} `{workflow}` failed ({env['EVENT']}): {url}\n\n"
            f"```\n{why}\n```\n")
    if issues:
        gh("issue", "comment", str(issues[0]["number"]), "--body", body)
    else:
        gh("label", "create", label, "--color", "B60205", "--force")
        gh("issue", "create", "--title", f"{workflow} failed", "--label", label,
           "--assignee", env["OWNER"], "--body", body)


def selftest() -> int:
    jobs = {"jobs": [
        {"id": 1, "name": "build", "conclusion": "failure", "steps": [
            {"name": "Build", "conclusion": "success"},
            {"name": "Install", "conclusion": "failure"}]},
        {"id": 2, "name": "plan", "conclusion": "failure", "steps": [
            {"name": "Plan", "conclusion": "failure"}]},
        {"id": 3, "name": "matrix", "conclusion": "cancelled", "steps": []},
        {"id": 4, "name": "notify", "conclusion": None, "steps": []}]}
    logs = {1: "T ok    zed\nT \x1b[31mFAIL  zoom 7.1 opens no window\x1b[0m\n"
               "T ##[error]exit 1\n",
            2: "T first\n" + "T x\n" * 9 + "T last\nT ##[error]exit 1\nT cleanup\n"}
    why = ("build: Install\n    FAIL  zoom 7.1 opens no window\n"
           "plan: Plan\n" + "    x\n" * 9 + "    last\nmatrix: cancelled\n    no log")
    rc = 0
    for label, event, results, issues, want in (
            ("a scheduled failure runs once more", "schedule", "failure,skipped", [],
             ["workflow run nightly.yml --ref main"]),
            ("a cancelled scheduled run counts as a failure", "schedule",
             "cancelled", [], ["workflow run nightly.yml --ref main"]),
            ("the second failure opens an issue", "workflow_dispatch", "failure", [],
             ["label create nightly-failure", "issue create --title nightly.yml failed"]),
            ("a push failure opens an issue", "push", "success,failure", [],
             ["label create nightly-failure", "issue create --title nightly.yml failed"]),
            ("the same failure at another version adds nothing", "schedule", "failure",
             [("old", [why.replace("7.1", "7.2").replace("\n", "\r\n")])], []),
            ("another failure adds a comment", "push", "failure",
             [("FAIL  zed opens no window", [])], ["issue comment 5 --body @o"]),
            ("a green run closes the issue", "schedule", "success,skipped",
             [(why, [])], ["issue close 5 --comment The run is green again: U"]),
            ("a green run without an issue does nothing", "push", "success", [], [])):
        calls = []

        def fake(*args: str) -> str:
            if args[:2] == ("issue", "list"):
                assert args[3] == "nightly-failure", args
                return json.dumps([{"number": 5, "body": body, "comments":
                                    [{"body": c} for c in comments]}
                                   for body, comments in issues])
            if args[0] == "api" and args[1].endswith("runs/9/jobs?per_page=100"):
                return json.dumps(jobs)
            if args[0] == "api":
                job = int(args[-1].split("/")[-2])
                if job not in logs or "--allow-escape-sequences" not in args:
                    raise subprocess.CalledProcessError(1, args)
                return logs[job]
            calls.append(" ".join(args))
            return ""

        report(fake, {"WORKFLOW_REF": "o/r/.github/workflows/nightly.yml@refs/heads/main",
                      "RUN_ID": "9", "RUN_URL": "U", "OWNER": "o", "EVENT": event,
                      "RESULTS": results})
        ok = len(calls) == len(want) and all(map(str.startswith, calls, want)) \
            and all(why in c for c in calls if "--body" in c)
        print(f"selftest{'' if ok else ' FAIL'}: {label}" + ("" if ok else f": {calls}"))
        rc |= not ok
    return rc


if __name__ == "__main__":
    sys.exit(selftest() if sys.argv[1:] == ["selftest"] else report(gh, dict(os.environ)))
