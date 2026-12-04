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
        if worker_missing(root, issue):
            orphaned[issue] = True
    return orphaned


def worker_missing(root, issue):
    lock = root / "issue-locks" / f"issue-{issue}.lock"
    try:
        with lock.open("rb") as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    except FileNotFoundError:
        pass  # A worker creates the issue lock before it claims the issue.
    return True


def notify_thread(args):
    # One paginated snapshot also catches blocked issues with no new activity.log entry.
    snapshot = subprocess.check_output([
        "gh", "api", "--paginate", f"repos/{args.repo}/issues?state=open&per_page=100",
        "--jq", '.[] | {number, pr:has("pull_request"), labels:[.labels[].name]} | @json',
    ], text=True, timeout=90)
    active = False
    alerts = set()
    excluded = set(args.exclude_issues.split(","))
    for line in snapshot.splitlines():
        item = json.loads(line)
        number, labels = str(item["number"]), item["labels"]
        if not item["pr"] and number in excluded:
            continue
        if not any(label.startswith("agy:") or label == "ready-for-agent" for label in labels):
            continue
        active = True
        if "agy:blocked" in labels:
            kind = "PR" if item["pr"] else "Issue"
            alerts.add(f"{kind} #{number} agy:blocked")
        elif not item["pr"] and "agy:in-progress" in labels and worker_missing(args.log.parent, number):
            alerts.add(f"Issue #{number} agy:in-progress，无 Dev worker 持锁")

    previous = json.loads(args.cursor.read_text()) if args.cursor.exists() else {}
    previous_alerts = previous.get("alerts", []) if previous.get("thread") == args.codex_thread else []
    new = sorted(alerts.difference(previous_alerts))
    empty = not active and args.notify_empty
    if new or (empty and not (previous.get("empty") and previous.get("thread") == args.codex_thread)):
        message = (f"巡检提醒（{args.repo}）：" + "；".join(new) + "。请核对当前状态和阻塞原因，在本对话提示用户。"
                   if new else f"巡检结束（{args.repo}）：当前已无开放受管事项。")
        # --resume may warn and still succeed: zero means queued, not necessarily displayed.
        subprocess.run(["codex", "queue", "--thread", args.codex_thread, "--resume",
                        "--message", message], check=True)
        print(message + "（已入队）")
    else:
        print("无新增巡检告警")
    state = {"thread": args.codex_thread, "alerts": sorted(alerts), "empty": empty}
    if state != previous:
        pending = args.cursor.with_suffix(".tmp")
        pending.write_text(json.dumps(state))
        pending.replace(args.cursor)
    if empty:
        print("WATCH_QUEUE_EMPTY")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", help="check interrupted Dev attempts against this GitHub repository")
    parser.add_argument("--exclude-issues", default="", help="comma-separated issue numbers to ignore")
    parser.add_argument("--codex-thread", help="queue new alerts into this Codex thread")
    parser.add_argument("--notify-empty", action="store_true", help="signal completion for auto-cancel")
    parser.add_argument("log", type=Path)
    parser.add_argument("cursor", type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.codex_thread:
        if not args.repo or args.command:
            parser.error("--codex-thread requires --repo and no external command")
        with open(str(args.cursor) + ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            notify_thread(args)
        return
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
