#!/usr/bin/env python3
"""Run a command with new complete activity.log lines on stdin."""
import argparse
import fcntl
import json
import os
import subprocess
from pathlib import Path


def orphaned_attempts(root, repo, excluded):
    numbers = subprocess.check_output([
        "gh", "api", "--paginate", f"repos/{repo}/issues?state=open&labels=agy%3Ain-progress&per_page=100",
        "--jq", ".[] | select(.pull_request == null) | .number",
    ], text=True, timeout=60).splitlines()
    orphaned = {}
    for issue in numbers:
        if issue in excluded:
            continue
        lock = root / "issue-locks" / f"issue-{issue}.lock"
        try:
            with lock.open("rb") as owner:
                fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            continue
        except FileNotFoundError:
            pass  # A worker creates the issue lock before it claims the issue.
        orphaned[issue] = True
    return orphaned


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", help="check interrupted Dev attempts against this GitHub repository")
    parser.add_argument("--exclude-issues", default="", help="comma-separated issue numbers to ignore")
    parser.add_argument("log", type=Path)
    parser.add_argument("cursor", type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.command:
        parser.error("expected a command")
    cursor = args.cursor
    with open(str(cursor) + ".lock", "a") as lock, args.log.open("rb") as log:
        fcntl.flock(lock, fcntl.LOCK_EX)
        stat = os.fstat(log.fileno())
        identity = [stat.st_dev, stat.st_ino]
        offset = 0
        previous = {}
        if cursor.exists():
            previous = json.loads(cursor.read_text())
            if previous["file"] == identity and previous["offset"] <= stat.st_size:
                offset = previous["offset"]
        log.seek(offset)
        data = log.read(stat.st_size - offset)
        events = data[:data.rfind(b"\n") + 1]
        offset += len(events)
        orphaned = orphaned_attempts(args.log.parent, args.repo, args.exclude_issues.split(",")) if args.repo else {}
        reported = previous.get("orphaned", {})
        for issue in orphaned:
            if reported.get(issue) is not True:
                events += f"[巡检] Issue #{issue} 仍为 agy:in-progress，无 Dev worker 持有该 Issue 锁。请复核并恢复工作流。\n".encode()
        if not events and orphaned == reported:
            print("无新增事件")
            return
        if events:
            subprocess.run(args.command, input=events, check=True)
        else:
            print("无新增事件")
        pending = cursor.with_name(cursor.name + ".tmp")
        pending.write_text(json.dumps({"file": identity, "offset": offset, "orphaned": orphaned}))
        pending.replace(cursor)


if __name__ == "__main__":
    main()
