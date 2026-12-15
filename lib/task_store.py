#!/usr/bin/env python3
"""Local-first unified Task Store for gongcao (SQLite WAL + filesystem artifacts).

Agents and workflow loops interact exclusively through this store (via task.sh)
without caring whether a task originated locally or from an external tracker
such as GitHub.
"""

from __future__ import annotations

import argparse
import hashlib
import html
import json
import os
import random
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

SCHEMA_VERSION = "1"

VALID_STATES = (
    "backlog",
    "todo",
    "in-progress",
    "in-review",
    "changes-requested",
    "defect-confirmed",
    "ready-for-e2e",
    "approved",
    "e2e-passed",
    "e2e-skipped",
    "release-pending",
    "ready-to-merge",
    "blocked",
    "done",
    "cancelled",
)

VALID_SOURCES = ("local", "github", "external")
VALID_DELIVERY_MODES = ("local-merge", "local-branch", "github-pr")
VALID_DECISION_ACTIONS = ("approve", "request_changes", "note")

PRIVILEGED_ROLES = {"host", "human", "sync", "sync-github"}

PROTECTED_ANCHOR_KEYS = {
    "base_sha",
    "head_sha",
    "reviewed_sha",
    "e2e_passed_sha",
    "owner_approved_sha",
    "merged_sha",
    "pr_number",
    "pr_url",
    "pr_title",
    "pr_body",
    "pr_ready",
    "e2e_checks_hash",
    "e2e_evidence_dir",
    "worktree_path",
    "visual_baseline_sha",
}

IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".webp"}
PRIORITY_IMAGE_KEYWORDS = (
    "compare",
    "before-after",
    "before_after",
    "beforeafter",
    "sheet",
    "visual",
    "final",
    "grid",
    "diff",
    "side-by-side",
    "side_by_side",
)

EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_FORBIDDEN = 3
EXIT_NOT_FOUND = 4
EXIT_CONFLICT = 5


class StoreError(Exception):
    def __init__(self, message: str, exit_code: int = EXIT_ERROR) -> None:
        super().__init__(message)
        self.exit_code = exit_code


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def iso_utc(dt: datetime | None = None) -> str:
    return (dt or utc_now()).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_text(text: str) -> str:
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    return hashlib.sha256(normalized.encode("utf-8")).hexdigest()


def sha256_file(path: Path) -> tuple[str, int]:
    h = hashlib.sha256()
    size = 0
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
            size += len(chunk)
    return h.hexdigest(), size


def sanitize_segment(raw: str, fallback: str = "item") -> str:
    cleaned = re.sub(r"[^a-zA-Z0-9._-]+", "_", raw.strip())
    cleaned = cleaned.strip("._")
    return cleaned or fallback


def current_role(explicit: str | None = None) -> str:
    role = (explicit or os.environ.get("TASK_ROLE") or "human").strip()
    return role or "human"


def is_privileged_role(role: str) -> bool:
    return role in PRIVILEGED_ROLES or role.startswith("sync-")


def require_privileged(role: str, operation: str) -> None:
    if not is_privileged_role(role):
        raise StoreError(
            f"Permission denied: role '{role}' cannot execute '{operation}' "
            f"(requires host/human/sync role).",
            EXIT_FORBIDDEN,
        )


def is_protected_anchor(key: str) -> bool:
    return key in PROTECTED_ANCHOR_KEYS or key.startswith(("gate.", "signed."))


def _git_out(repo_dir: Path, *args: str) -> str:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo_dir), *args],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return proc.stdout.strip() if proc.returncode == 0 else ""


def resolve_git_creation_anchors(
    *,
    repo_dir: str | None,
    explicit_base_branch: str,
    default_base_branch: str,
    explicit_base_sha: str,
    explicit_branch: str,
    no_git_anchor: bool,
) -> tuple[str, str, str]:
    """Return (base_branch, base_sha, head_sha) resolved from explicit args + git repo."""
    base_branch = explicit_base_branch.strip()
    base_sha = explicit_base_sha.strip()
    branch = explicit_branch.strip()
    head_sha = ""

    if not base_branch and default_base_branch.strip():
        base_branch = default_base_branch.strip()

    if no_git_anchor or not repo_dir:
        return base_branch, base_sha, head_sha

    rp = Path(repo_dir)
    if not rp.is_dir():
        return base_branch, base_sha, head_sha
    top = _git_out(rp, "rev-parse", "--show-toplevel")
    if not top:
        return base_branch, base_sha, head_sha
    git_root = Path(top)

    if not base_branch:
        cur = _git_out(git_root, "symbolic-ref", "--quiet", "--short", "HEAD")
        if cur:
            base_branch = cur
        else:
            origin_head = _git_out(
                git_root, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"
            )
            if origin_head:
                base_branch = origin_head.removeprefix("origin/")

    if base_sha:
        expanded = _git_out(git_root, "rev-parse", "--verify", f"{base_sha}^{{commit}}")
        if expanded:
            base_sha = expanded
    else:
        candidates: list[str] = []
        if base_branch:
            candidates.extend(
                [
                    f"refs/heads/{base_branch}^{{commit}}",
                    f"refs/remotes/origin/{base_branch}^{{commit}}",
                    f"{base_branch}^{{commit}}",
                ]
            )
        candidates.append("HEAD^{commit}")
        for ref in candidates:
            resolved = _git_out(git_root, "rev-parse", "--verify", ref)
            if resolved:
                base_sha = resolved
                break

    if branch:
        for ref in (
            f"refs/heads/{branch}^{{commit}}",
            f"refs/remotes/origin/{branch}^{{commit}}",
        ):
            resolved = _git_out(git_root, "rev-parse", "--verify", ref)
            if resolved:
                head_sha = resolved
                break

    return base_branch, base_sha, head_sha


def read_text_arg(value: str | None, file_path: str | None) -> str | None:
    if file_path is not None:
        if file_path == "-":
            return sys.stdin.read()
        p = Path(file_path)
        if not p.is_file():
            raise StoreError(f"Input file not found: {file_path}", EXIT_USAGE)
        return p.read_text(encoding="utf-8")
    if value == "-":
        return sys.stdin.read()
    return value


def infer_artifact_kind(filename: str, explicit_kind: str | None = None) -> str:
    if explicit_kind:
        return explicit_kind
    lower = filename.lower()
    ext = Path(lower).suffix
    if ext in IMAGE_EXTS:
        if any(k in lower for k in PRIORITY_IMAGE_KEYWORDS):
            return "compare_image"
        return "image"
    if ext in {".html", ".htm"}:
        return "html"
    if ext in {".json", ".jsonl"}:
        return "report"
    if ext in {".log", ".txt"}:
        return "log"
    if ext in {".diff", ".patch"}:
        return "diff"
    return "file"


SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS tasks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    source TEXT NOT NULL DEFAULT 'local'
        CHECK (source IN ('local', 'github', 'external')),
    external_ref TEXT,
    title TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    description_sha TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'todo'
        CHECK (state IN (
            'backlog', 'todo', 'in-progress', 'in-review', 'changes-requested',
            'defect-confirmed', 'ready-for-e2e', 'approved',
            'e2e-passed', 'e2e-skipped', 'release-pending',
            'ready-to-merge', 'blocked', 'done', 'cancelled'
        )),
    delivery_mode TEXT NOT NULL DEFAULT 'local-branch'
        CHECK (delivery_mode IN ('local-merge', 'local-branch', 'github-pr')),
    priority INTEGER NOT NULL DEFAULT 0,
    labels_json TEXT NOT NULL DEFAULT '[]',
    branch TEXT NOT NULL DEFAULT '',
    base_branch TEXT NOT NULL DEFAULT '',
    claimed_by TEXT,
    claim_stage TEXT,
    claim_pid INTEGER,
    lease_expires_at TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_tasks_source_external_ref
    ON tasks (source, external_ref)
    WHERE external_ref IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_tasks_state_priority
    ON tasks (state, priority DESC, id ASC);

CREATE TABLE IF NOT EXISTS anchors (
    task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    set_by_role TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (task_id, key)
);

CREATE TABLE IF NOT EXISTS timeline (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    role TEXT NOT NULL,
    stage TEXT NOT NULL DEFAULT '',
    action TEXT NOT NULL,
    verdict TEXT NOT NULL DEFAULT '',
    head_sha TEXT NOT NULL DEFAULT '',
    summary TEXT NOT NULL DEFAULT '',
    payload_json TEXT NOT NULL DEFAULT '{}',
    duration_sec INTEGER,
    model TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_timeline_task_id
    ON timeline (task_id, id);

CREATE TABLE IF NOT EXISTS decisions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    source TEXT NOT NULL DEFAULT 'local'
        CHECK (source IN ('local', 'github', 'external')),
    author TEXT NOT NULL,
    action TEXT NOT NULL CHECK (action IN ('approve', 'request_changes', 'note')),
    target_sha TEXT NOT NULL DEFAULT '',
    body TEXT NOT NULL DEFAULT '',
    dedup_key TEXT,
    consumed_at TEXT,
    created_at TEXT NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_decisions_task_dedup
    ON decisions (task_id, dedup_key)
    WHERE dedup_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_decisions_task_id
    ON decisions (task_id, id);

CREATE TABLE IF NOT EXISTS artifacts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    stage TEXT NOT NULL DEFAULT '',
    round INTEGER NOT NULL DEFAULT 0,
    head_sha TEXT NOT NULL DEFAULT '',
    kind TEXT NOT NULL DEFAULT 'file',
    name TEXT NOT NULL,
    rel_path TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    created_by_role TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_artifacts_task_id
    ON artifacts (task_id, id);

CREATE TABLE IF NOT EXISTS comments (
    task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    kind TEXT NOT NULL DEFAULT 'pr' CHECK (kind IN ('issue', 'pr')),
    marker TEXT NOT NULL,
    body TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (task_id, kind, marker)
);
"""


class TaskStore:
    def __init__(self, db_path: Path, artifacts_dir: Path) -> None:
        self.db_path = db_path
        self.artifacts_dir = artifacts_dir
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.artifacts_dir.mkdir(parents=True, exist_ok=True)
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(
            str(self.db_path),
            timeout=10.0,
            isolation_level=None,  # Explicit transaction control (BEGIN IMMEDIATE)
        )
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL;")
        conn.execute("PRAGMA synchronous=NORMAL;")
        conn.execute("PRAGMA busy_timeout=10000;")
        conn.execute("PRAGMA foreign_keys=ON;")
        return conn

    def _run_write(self, fn: Any) -> Any:
        last_exc: Exception | None = None
        for attempt in range(6):
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                result = fn(conn)
                conn.execute("COMMIT")
                return result
            except sqlite3.OperationalError as exc:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                msg = str(exc).lower()
                if ("locked" in msg or "busy" in msg) and attempt < 5:
                    last_exc = exc
                    time.sleep(0.05 * (attempt + 1) + random.uniform(0.0, 0.05))
                    continue
                raise
            except Exception:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                raise
            finally:
                conn.close()
        raise StoreError(f"SQLite write failed after retries: {last_exc}")

    def _run_read(self, fn: Any) -> Any:
        conn = self._connect()
        try:
            return fn(conn)
        finally:
            conn.close()

    def _init_db(self) -> None:
        def _setup(conn: sqlite3.Connection) -> None:
            for stmt in SCHEMA_SQL.strip().split(";"):
                s = stmt.strip()
                if s:
                    conn.execute(s)
            conn.execute(
                "INSERT OR IGNORE INTO meta (key, value) VALUES ('schema_version', ?)",
                (SCHEMA_VERSION,),
            )

        self._run_write(_setup)

    @staticmethod
    def _row_to_task(row: sqlite3.Row) -> dict[str, Any]:
        d = dict(row)
        try:
            d["labels"] = json.loads(d.pop("labels_json") or "[]")
        except json.JSONDecodeError:
            d["labels"] = []
        return d

    @staticmethod
    def _ensure_task_exists(conn: sqlite3.Connection, task_id: int) -> sqlite3.Row:
        row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
        if row is None:
            raise StoreError(f"Task #{task_id} not found.", EXIT_NOT_FOUND)
        return row

    @staticmethod
    def _append_timeline_tx(
        conn: sqlite3.Connection,
        task_id: int,
        role: str,
        action: str,
        *,
        stage: str = "",
        verdict: str = "",
        head_sha: str = "",
        summary: str = "",
        payload: dict[str, Any] | None = None,
        duration_sec: int | None = None,
        model: str = "",
        created_at: str | None = None,
    ) -> int:
        ts = created_at or iso_utc()
        cur = conn.execute(
            """
            INSERT INTO timeline (
                task_id, role, stage, action, verdict, head_sha,
                summary, payload_json, duration_sec, model, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                task_id,
                role,
                stage,
                action,
                verdict,
                head_sha,
                summary,
                json.dumps(payload or {}, ensure_ascii=False),
                duration_sec,
                model,
                ts,
            ),
        )
        return int(cur.lastrowid)

    # ---------- Task CRUD ----------

    def create_task(
        self,
        *,
        title: str,
        description: str = "",
        source: str = "local",
        external_ref: str | None = None,
        state: str = "todo",
        delivery_mode: str | None = None,
        priority: int = 0,
        labels: list[str] | None = None,
        branch: str = "",
        base_branch: str = "",
        base_sha: str = "",
        head_sha: str = "",
        role: str = "human",
    ) -> dict[str, Any]:
        require_privileged(role, "create")
        if not title.strip():
            raise StoreError("Task title cannot be empty.", EXIT_USAGE)
        if source not in VALID_SOURCES:
            raise StoreError(f"Invalid source: {source}", EXIT_USAGE)
        if state not in VALID_STATES:
            raise StoreError(f"Invalid state: {state}", EXIT_USAGE)
        eff_delivery = delivery_mode or (
            "github-pr" if source == "github" else "local-branch"
        )
        if eff_delivery not in VALID_DELIVERY_MODES:
            raise StoreError(f"Invalid delivery_mode: {eff_delivery}", EXIT_USAGE)

        ext_ref = external_ref.strip() if external_ref else None
        norm_labels = sorted({x.strip() for x in (labels or []) if x.strip()})
        desc_sha = sha256_text(description)[:16]
        clean_base_branch = base_branch.strip()
        clean_base_sha = base_sha.strip()
        clean_head_sha = head_sha.strip()
        now = iso_utc()

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            if ext_ref is not None:
                existing = conn.execute(
                    "SELECT * FROM tasks WHERE source = ? AND external_ref = ?",
                    (source, ext_ref),
                ).fetchone()
                if existing is not None:
                    res = self._row_to_task(existing)
                    res["created"] = False
                    return res
            cur = conn.execute(
                """
                INSERT INTO tasks (
                    source, external_ref, title, description, description_sha,
                    state, delivery_mode, priority, labels_json,
                    branch, base_branch, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    source,
                    ext_ref,
                    title.strip(),
                    description,
                    desc_sha,
                    state,
                    eff_delivery,
                    priority,
                    json.dumps(norm_labels, ensure_ascii=False),
                    branch.strip(),
                    clean_base_branch,
                    now,
                    now,
                ),
            )
            task_id = int(cur.lastrowid)
            initial_anchors: dict[str, str] = {}
            if clean_base_sha:
                conn.execute(
                    """
                    INSERT INTO anchors (task_id, key, value, set_by_role, updated_at)
                    VALUES (?, 'base_sha', ?, ?, ?)
                    """,
                    (task_id, clean_base_sha, role, now),
                )
                initial_anchors["base_sha"] = clean_base_sha
            if clean_head_sha:
                conn.execute(
                    """
                    INSERT INTO anchors (task_id, key, value, set_by_role, updated_at)
                    VALUES (?, 'head_sha', ?, ?, ?)
                    """,
                    (task_id, clean_head_sha, role, now),
                )
                initial_anchors["head_sha"] = clean_head_sha
            anchor_note = ""
            if clean_base_branch or clean_base_sha:
                anchor_note = f", base={clean_base_branch or '(detached)'}@{clean_base_sha[:10] or '?'}"
            self._append_timeline_tx(
                conn,
                task_id,
                role,
                "created",
                head_sha=clean_head_sha or clean_base_sha,
                summary=f"Created task ({source}, state={state}, delivery={eff_delivery}{anchor_note})",
                payload={
                    "source": source,
                    "external_ref": ext_ref,
                    "state": state,
                    "base_branch": clean_base_branch,
                    "base_sha": clean_base_sha,
                },
                created_at=now,
            )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            res = self._row_to_task(row)
            res["created"] = True
            if initial_anchors:
                res["anchors"] = initial_anchors
            return res

        return self._run_write(_tx)

    def update_task(
        self,
        task_id: int,
        *,
        title: str | None = None,
        description: str | None = None,
        priority: int | None = None,
        delivery_mode: str | None = None,
        branch: str | None = None,
        base_branch: str | None = None,
        add_labels: list[str] | None = None,
        remove_labels: list[str] | None = None,
        role: str = "human",
    ) -> dict[str, Any]:
        require_privileged(role, "update")
        if delivery_mode is not None and delivery_mode not in VALID_DELIVERY_MODES:
            raise StoreError(f"Invalid delivery_mode: {delivery_mode}", EXIT_USAGE)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = self._ensure_task_exists(conn, task_id)
            cur = self._row_to_task(row)
            new_title = title.strip() if title is not None else cur["title"]
            if not new_title:
                raise StoreError("Task title cannot be empty.", EXIT_USAGE)
            new_desc = description if description is not None else cur["description"]
            new_desc_sha = sha256_text(new_desc)[:16]
            new_prio = priority if priority is not None else cur["priority"]
            new_delivery = delivery_mode if delivery_mode is not None else cur["delivery_mode"]
            new_branch = branch.strip() if branch is not None else cur["branch"]
            new_base = base_branch.strip() if base_branch is not None else cur["base_branch"]

            label_set = set(cur["labels"])
            for lbl in add_labels or []:
                if lbl.strip():
                    label_set.add(lbl.strip())
            for lbl in remove_labels or []:
                label_set.discard(lbl.strip())
            new_labels = sorted(label_set)

            now = iso_utc()
            conn.execute(
                """
                UPDATE tasks
                SET title = ?, description = ?, description_sha = ?, priority = ?,
                    delivery_mode = ?, branch = ?, base_branch = ?,
                    labels_json = ?, updated_at = ?
                WHERE id = ?
                """,
                (
                    new_title,
                    new_desc,
                    new_desc_sha,
                    new_prio,
                    new_delivery,
                    new_branch,
                    new_base,
                    json.dumps(new_labels, ensure_ascii=False),
                    now,
                    task_id,
                ),
            )
            changed = {}
            if new_title != cur["title"]:
                changed["title"] = new_title
            if new_desc_sha != cur["description_sha"]:
                changed["description_sha"] = f"{cur['description_sha']}->{new_desc_sha}"
            if new_branch != cur["branch"]:
                changed["branch"] = new_branch
            if new_labels != cur["labels"]:
                changed["labels"] = new_labels
            if changed:
                self._append_timeline_tx(
                    conn,
                    task_id,
                    role,
                    "updated",
                    summary="Updated task fields: " + ", ".join(sorted(changed.keys())),
                    payload=changed,
                    created_at=now,
                )
            updated = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return self._row_to_task(updated)

        return self._run_write(_tx)

    def get_task(self, task_id: int) -> dict[str, Any]:
        def _rx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = self._ensure_task_exists(conn, task_id)
            return self._row_to_task(row)

        return self._run_read(_rx)

    def list_tasks(
        self,
        *,
        states: list[str] | None = None,
        source: str | None = None,
        label: str | None = None,
        limit: int = 50,
    ) -> list[dict[str, Any]]:
        def _rx(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            clauses: list[str] = []
            params: list[Any] = []
            if states:
                for st in states:
                    if st not in VALID_STATES:
                        raise StoreError(f"Invalid state filter: {st}", EXIT_USAGE)
                placeholders = ",".join("?" for _ in states)
                clauses.append(f"state IN ({placeholders})")
                params.extend(states)
            if source:
                clauses.append("source = ?")
                params.append(source)
            sql = "SELECT * FROM tasks"
            if clauses:
                sql += " WHERE " + " AND ".join(clauses)
            sql += " ORDER BY priority DESC, id ASC"
            rows = [self._row_to_task(r) for r in conn.execute(sql, params).fetchall()]
            if label:
                rows = [r for r in rows if label in r["labels"]]
            return rows[:limit]

        return self._run_read(_rx)

    # ---------- State Machine & Atomic Leases ----------

    def set_state(
        self,
        task_id: int,
        new_state: str,
        *,
        reason: str = "",
        stage: str = "",
        head_sha: str = "",
        release_claim: bool = False,
        role: str = "human",
    ) -> dict[str, Any]:
        require_privileged(role, "set-state")
        if new_state not in VALID_STATES:
            raise StoreError(f"Invalid state: {new_state}", EXIT_USAGE)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = self._ensure_task_exists(conn, task_id)
            old_state = row["state"]
            now = iso_utc()
            if release_claim:
                conn.execute(
                    """
                    UPDATE tasks
                    SET state = ?, claimed_by = NULL, claim_stage = NULL,
                        claim_pid = NULL, lease_expires_at = NULL, updated_at = ?
                    WHERE id = ?
                    """,
                    (new_state, now, task_id),
                )
            else:
                conn.execute(
                    "UPDATE tasks SET state = ?, updated_at = ? WHERE id = ?",
                    (new_state, now, task_id),
                )
            summary = f"{old_state} -> {new_state}"
            if reason:
                summary += f" ({reason})"
            self._append_timeline_tx(
                conn,
                task_id,
                role,
                "state_changed",
                stage=stage,
                head_sha=head_sha,
                summary=summary,
                payload={"from": old_state, "to": new_state, "reason": reason},
                created_at=now,
            )
            updated = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return self._row_to_task(updated)

        return self._run_write(_tx)

    def claim_task(
        self,
        *,
        worker: str,
        stage: str,
        states: list[str],
        to_state: str | None = None,
        task_id: int | None = None,
        lease_sec: int = 1800,
        pid: int | None = None,
        role: str = "host",
    ) -> dict[str, Any] | None:
        require_privileged(role, "claim")
        if not worker.strip():
            raise StoreError("--worker is required.", EXIT_USAGE)
        if not states:
            raise StoreError("--states is required.", EXIT_USAGE)
        for st in states:
            if st not in VALID_STATES:
                raise StoreError(f"Invalid state: {st}", EXIT_USAGE)
        if to_state is not None and to_state not in VALID_STATES:
            raise StoreError(f"Invalid to_state: {to_state}", EXIT_USAGE)
        if lease_sec <= 0:
            raise StoreError("--lease-sec must be positive.", EXIT_USAGE)

        now_dt = utc_now()
        now_iso = iso_utc(now_dt)
        expires_iso = iso_utc(now_dt + timedelta(seconds=lease_sec))
        eff_pid = pid if pid is not None else os.getpid()

        def _tx(conn: sqlite3.Connection) -> dict[str, Any] | None:
            placeholders = ",".join("?" for _ in states)
            # Respect caller state ordering (e.g., changes-requested before todo)
            order_cases = " ".join(
                f"WHEN ? THEN {idx}" for idx in range(len(states))
            )
            params: list[Any] = list(states) + [worker, now_iso]
            where = (
                f"state IN ({placeholders}) "
                "AND (claimed_by IS NULL OR claimed_by = ? OR lease_expires_at IS NULL OR lease_expires_at <= ?)"
            )
            if task_id is not None:
                where += " AND id = ?"
                params.append(task_id)

            order_params = list(states)
            row = conn.execute(
                f"""
                SELECT * FROM tasks
                WHERE {where}
                ORDER BY CASE state {order_cases} ELSE 999 END ASC,
                         priority DESC, id ASC
                LIMIT 1
                """,
                params + order_params,
            ).fetchone()
            if row is None:
                return None

            chosen_id = int(row["id"])
            old_state = row["state"]
            final_state = to_state or old_state
            conn.execute(
                """
                UPDATE tasks
                SET state = ?, claimed_by = ?, claim_stage = ?, claim_pid = ?,
                    lease_expires_at = ?, updated_at = ?
                WHERE id = ?
                """,
                (
                    final_state,
                    worker,
                    stage,
                    eff_pid,
                    expires_iso,
                    now_iso,
                    chosen_id,
                ),
            )
            self._append_timeline_tx(
                conn,
                chosen_id,
                role,
                "claimed",
                stage=stage,
                summary=f"Claimed by {worker} ({old_state} -> {final_state}, lease={lease_sec}s)",
                payload={
                    "worker": worker,
                    "from": old_state,
                    "to": final_state,
                    "lease_expires_at": expires_iso,
                },
                created_at=now_iso,
            )
            updated = conn.execute("SELECT * FROM tasks WHERE id = ?", (chosen_id,)).fetchone()
            return self._row_to_task(updated)

        return self._run_write(_tx)

    def heartbeat_claim(
        self,
        task_id: int,
        *,
        worker: str,
        lease_sec: int = 1800,
        role: str = "host",
    ) -> dict[str, Any]:
        require_privileged(role, "heartbeat")
        now_dt = utc_now()
        now_iso = iso_utc(now_dt)
        expires_iso = iso_utc(now_dt + timedelta(seconds=lease_sec))

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = self._ensure_task_exists(conn, task_id)
            if row["claimed_by"] != worker:
                raise StoreError(
                    f"Lease conflict on task #{task_id}: owned by '{row['claimed_by']}', not '{worker}'.",
                    EXIT_CONFLICT,
                )
            conn.execute(
                "UPDATE tasks SET lease_expires_at = ?, updated_at = ? WHERE id = ?",
                (expires_iso, now_iso, task_id),
            )
            updated = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return self._row_to_task(updated)

        return self._run_write(_tx)

    def release_claim(
        self,
        task_id: int,
        *,
        worker: str | None = None,
        to_state: str | None = None,
        reason: str = "",
        force: bool = False,
        role: str = "host",
    ) -> dict[str, Any]:
        require_privileged(role, "release")
        if to_state is not None and to_state not in VALID_STATES:
            raise StoreError(f"Invalid to_state: {to_state}", EXIT_USAGE)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = self._ensure_task_exists(conn, task_id)
            if not force and worker and row["claimed_by"] not in (None, worker):
                raise StoreError(
                    f"Lease conflict on task #{task_id}: owned by '{row['claimed_by']}', not '{worker}'.",
                    EXIT_CONFLICT,
                )
            old_state = row["state"]
            final_state = to_state or old_state
            now = iso_utc()
            conn.execute(
                """
                UPDATE tasks
                SET state = ?, claimed_by = NULL, claim_stage = NULL,
                    claim_pid = NULL, lease_expires_at = NULL, updated_at = ?
                WHERE id = ?
                """,
                (final_state, now, task_id),
            )
            self._append_timeline_tx(
                conn,
                task_id,
                role,
                "released",
                summary=f"Released lease ({old_state} -> {final_state})"
                + (f": {reason}" if reason else ""),
                payload={"worker": worker, "from": old_state, "to": final_state},
                created_at=now,
            )
            updated = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return self._row_to_task(updated)

        return self._run_write(_tx)

    # ---------- Anchors ----------

    def set_anchor(
        self,
        task_id: int,
        key: str,
        value: str,
        *,
        role: str = "human",
    ) -> dict[str, Any]:
        clean_key = key.strip()
        if not clean_key or not re.match(r"^[a-zA-Z0-9._-]+$", clean_key):
            raise StoreError(f"Invalid anchor key: {key!r}", EXIT_USAGE)
        if is_protected_anchor(clean_key):
            require_privileged(role, f"anchor set {clean_key}")

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            self._ensure_task_exists(conn, task_id)
            now = iso_utc()
            conn.execute(
                """
                INSERT INTO anchors (task_id, key, value, set_by_role, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(task_id, key) DO UPDATE SET
                    value = excluded.value,
                    set_by_role = excluded.set_by_role,
                    updated_at = excluded.updated_at
                """,
                (task_id, clean_key, value, role, now),
            )
            conn.execute("UPDATE tasks SET updated_at = ? WHERE id = ?", (now, task_id))
            self._append_timeline_tx(
                conn,
                task_id,
                role,
                "anchor_set",
                summary=f"Anchor {clean_key} = {value}",
                payload={"key": clean_key, "value": value},
                created_at=now,
            )
            return {
                "task_id": task_id,
                "key": clean_key,
                "value": value,
                "set_by_role": role,
                "updated_at": now,
            }

        return self._run_write(_tx)

    def delete_anchor(self, task_id: int, key: str, *, role: str = "human") -> bool:
        require_privileged(role, f"anchor del {key}")

        def _tx(conn: sqlite3.Connection) -> bool:
            self._ensure_task_exists(conn, task_id)
            cur = conn.execute(
                "DELETE FROM anchors WHERE task_id = ? AND key = ?",
                (task_id, key),
            )
            return cur.rowcount > 0

        return self._run_write(_tx)

    def get_anchors(self, task_id: int) -> dict[str, dict[str, Any]]:
        def _rx(conn: sqlite3.Connection) -> dict[str, dict[str, Any]]:
            self._ensure_task_exists(conn, task_id)
            rows = conn.execute(
                "SELECT key, value, set_by_role, updated_at FROM anchors WHERE task_id = ? ORDER BY key",
                (task_id,),
            ).fetchall()
            return {r["key"]: dict(r) for r in rows}

        return self._run_read(_rx)

    def find_by_branch(self, branch: str) -> dict[str, Any] | None:
        def _rx(conn: sqlite3.Connection) -> dict[str, Any] | None:
            row = conn.execute(
                "SELECT * FROM tasks WHERE branch = ? ORDER BY id DESC LIMIT 1",
                (branch.strip(),),
            ).fetchone()
            return self._row_to_task(row) if row is not None else None

        return self._run_read(_rx)

    def get_by_ref(self, source: str, external_ref: str) -> dict[str, Any] | None:
        def _rx(conn: sqlite3.Connection) -> dict[str, Any] | None:
            row = conn.execute(
                "SELECT * FROM tasks WHERE source = ? AND external_ref = ?",
                (source, external_ref.strip()),
            ).fetchone()
            return self._row_to_task(row) if row is not None else None

        return self._run_read(_rx)

    # ---------- Pinned Comments (for unified loop/adapter handoff) ----------

    def set_comment(
        self,
        task_id: int,
        *,
        kind: str,
        marker: str,
        body: str,
        role: str = "host",
    ) -> dict[str, Any]:
        require_privileged(role, "comment set")
        if kind not in ("issue", "pr"):
            raise StoreError(f"Invalid comment kind: {kind}", EXIT_USAGE)
        clean_marker = marker.strip() or "default"

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            self._ensure_task_exists(conn, task_id)
            now = iso_utc()
            conn.execute(
                """
                INSERT INTO comments (task_id, kind, marker, body, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(task_id, kind, marker) DO UPDATE SET
                    body = excluded.body,
                    updated_at = excluded.updated_at
                """,
                (task_id, kind, clean_marker, body, now),
            )
            conn.execute("UPDATE tasks SET updated_at = ? WHERE id = ?", (now, task_id))
            return {
                "task_id": task_id,
                "kind": kind,
                "marker": clean_marker,
                "updated_at": now,
            }

        return self._run_write(_tx)

    def get_comment(self, task_id: int, *, kind: str, marker: str) -> str:
        clean_marker = marker.strip() or "default"

        def _rx(conn: sqlite3.Connection) -> str:
            self._ensure_task_exists(conn, task_id)
            row = conn.execute(
                "SELECT body FROM comments WHERE task_id = ? AND kind = ? AND marker = ?",
                (task_id, kind, clean_marker),
            ).fetchone()
            return row["body"] if row is not None else ""

        return self._run_read(_rx)

    def list_comments(self, task_id: int, *, kind: str | None = None) -> list[dict[str, Any]]:
        def _rx(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            self._ensure_task_exists(conn, task_id)
            if kind:
                rows = conn.execute(
                    "SELECT task_id, kind, marker, body, updated_at FROM comments WHERE task_id = ? AND kind = ? ORDER BY updated_at ASC",
                    (task_id, kind),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT task_id, kind, marker, body, updated_at FROM comments WHERE task_id = ? ORDER BY updated_at ASC",
                    (task_id,),
                ).fetchall()
            return [dict(r) for r in rows]

        return self._run_read(_rx)

    # ---------- Progress / Timeline ----------

    def add_progress(
        self,
        task_id: int,
        *,
        summary: str,
        action: str = "progress",
        stage: str = "",
        verdict: str = "",
        head_sha: str = "",
        payload: dict[str, Any] | None = None,
        duration_sec: int | None = None,
        model: str = "",
        role: str = "human",
    ) -> dict[str, Any]:
        if not summary.strip():
            raise StoreError("Progress summary cannot be empty.", EXIT_USAGE)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            self._ensure_task_exists(conn, task_id)
            now = iso_utc()
            entry_id = self._append_timeline_tx(
                conn,
                task_id,
                role,
                action,
                stage=stage,
                verdict=verdict,
                head_sha=head_sha,
                summary=summary.strip(),
                payload=payload,
                duration_sec=duration_sec,
                model=model,
                created_at=now,
            )
            conn.execute("UPDATE tasks SET updated_at = ? WHERE id = ?", (now, task_id))
            row = conn.execute("SELECT * FROM timeline WHERE id = ?", (entry_id,)).fetchone()
            out = dict(row)
            out["payload"] = json.loads(out.pop("payload_json") or "{}")
            return out

        return self._run_write(_tx)

    def list_timeline(self, task_id: int, *, limit: int = 50) -> list[dict[str, Any]]:
        def _rx(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            self._ensure_task_exists(conn, task_id)
            rows = conn.execute(
                """
                SELECT * FROM (
                    SELECT * FROM timeline WHERE task_id = ? ORDER BY id DESC LIMIT ?
                ) ORDER BY id ASC
                """,
                (task_id, limit),
            ).fetchall()
            result = []
            for r in rows:
                d = dict(r)
                d["payload"] = json.loads(d.pop("payload_json") or "{}")
                result.append(d)
            return result

        return self._run_read(_rx)

    # ---------- Decisions (Human Visual Review & External Feedback) ----------

    def record_decision(
        self,
        task_id: int,
        *,
        action: str,
        author: str,
        body: str = "",
        target_sha: str = "",
        source: str = "local",
        dedup_key: str | None = None,
        auto_transition: bool = False,
        approve_state: str = "e2e-passed",
        role: str = "human",
    ) -> dict[str, Any]:
        require_privileged(role, "decide")
        if action not in VALID_DECISION_ACTIONS:
            raise StoreError(f"Invalid decision action: {action}", EXIT_USAGE)
        if source not in VALID_SOURCES:
            raise StoreError(f"Invalid source: {source}", EXIT_USAGE)
        if approve_state not in VALID_STATES:
            raise StoreError(f"Invalid approve_state: {approve_state}", EXIT_USAGE)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            task_row = self._ensure_task_exists(conn, task_id)
            if dedup_key:
                existing = conn.execute(
                    "SELECT * FROM decisions WHERE task_id = ? AND dedup_key = ?",
                    (task_id, dedup_key),
                ).fetchone()
                if existing is not None:
                    out = dict(existing)
                    out["duplicate"] = True
                    return out

            eff_sha = target_sha.strip()
            if not eff_sha:
                anc = conn.execute(
                    "SELECT value FROM anchors WHERE task_id = ? AND key = 'head_sha'",
                    (task_id,),
                ).fetchone()
                if anc is not None:
                    eff_sha = anc["value"]

            now = iso_utc()
            cur = conn.execute(
                """
                INSERT INTO decisions (
                    task_id, source, author, action, target_sha, body, dedup_key, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (task_id, source, author.strip() or "owner", action, eff_sha, body, dedup_key, now),
            )
            dec_id = int(cur.lastrowid)
            self._append_timeline_tx(
                conn,
                task_id,
                role,
                "decision_recorded",
                stage="human",
                verdict=action,
                head_sha=eff_sha,
                summary=f"@{author} {action}" + (f" ({eff_sha[:10]})" if eff_sha else "")
                + (f": {body[:160]}" if body else ""),
                payload={"decision_id": dec_id, "source": source, "author": author},
                created_at=now,
            )

            transitioned_to: str | None = None
            if auto_transition:
                cur_state = task_row["state"]
                if action == "approve":
                    if eff_sha:
                        conn.execute(
                            """
                            INSERT INTO anchors (task_id, key, value, set_by_role, updated_at)
                            VALUES (?, 'owner_approved_sha', ?, ?, ?)
                            ON CONFLICT(task_id, key) DO UPDATE SET
                                value = excluded.value,
                                set_by_role = excluded.set_by_role,
                                updated_at = excluded.updated_at
                            """,
                            (task_id, eff_sha, role, now),
                        )
                    if cur_state in ("ready-to-merge", "blocked"):
                        transitioned_to = approve_state
                elif action == "request_changes":
                    if cur_state not in ("done", "cancelled"):
                        transitioned_to = "changes-requested"

                if transitioned_to is not None:
                    conn.execute(
                        """
                        UPDATE tasks
                        SET state = ?, claimed_by = NULL, claim_stage = NULL,
                            claim_pid = NULL, lease_expires_at = NULL, updated_at = ?
                        WHERE id = ?
                        """,
                        (transitioned_to, now, task_id),
                    )
                    self._append_timeline_tx(
                        conn,
                        task_id,
                        role,
                        "state_changed",
                        stage="human",
                        head_sha=eff_sha,
                        summary=f"{cur_state} -> {transitioned_to} (auto-transition by {action})",
                        payload={"from": cur_state, "to": transitioned_to, "decision_id": dec_id},
                        created_at=now,
                    )
            else:
                conn.execute("UPDATE tasks SET updated_at = ? WHERE id = ?", (now, task_id))

            row = conn.execute("SELECT * FROM decisions WHERE id = ?", (dec_id,)).fetchone()
            out = dict(row)
            out["duplicate"] = False
            out["transitioned_to"] = transitioned_to
            return out

        return self._run_write(_tx)

    def list_decisions(
        self, task_id: int, *, unconsumed_only: bool = False
    ) -> list[dict[str, Any]]:
        def _rx(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            self._ensure_task_exists(conn, task_id)
            sql = "SELECT * FROM decisions WHERE task_id = ?"
            if unconsumed_only:
                sql += " AND consumed_at IS NULL"
            sql += " ORDER BY id ASC"
            return [dict(r) for r in conn.execute(sql, (task_id,)).fetchall()]

        return self._run_read(_rx)

    def consume_decision(self, decision_id: int, *, role: str = "host") -> dict[str, Any]:
        require_privileged(role, "consume-decision")

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = conn.execute("SELECT * FROM decisions WHERE id = ?", (decision_id,)).fetchone()
            if row is None:
                raise StoreError(f"Decision #{decision_id} not found.", EXIT_NOT_FOUND)
            now = iso_utc()
            conn.execute(
                "UPDATE decisions SET consumed_at = COALESCE(consumed_at, ?) WHERE id = ?",
                (now, decision_id),
            )
            updated = conn.execute("SELECT * FROM decisions WHERE id = ?", (decision_id,)).fetchone()
            return dict(updated)

        return self._run_write(_tx)

    # ---------- Artifacts & Visual Review Gallery ----------

    def attach_artifact(
        self,
        task_id: int,
        src_path: Path,
        *,
        stage: str = "e2e",
        round_num: int = 0,
        head_sha: str = "",
        kind: str | None = None,
        name: str | None = None,
        copy: bool = True,
        role: str = "human",
    ) -> dict[str, Any]:
        if not src_path.is_file():
            raise StoreError(f"Artifact source file not found: {src_path}", EXIT_NOT_FOUND)
        self.get_task(task_id)  # Validate task existence before touching filesystem

        orig_name = name or src_path.name
        safe_stage = sanitize_segment(stage or "misc", "misc")
        safe_name = sanitize_segment(orig_name, "artifact")
        sha_tag = sanitize_segment(head_sha[:10], "no-sha") if head_sha else "no-sha"
        subdir = f"r{round_num}-{sha_tag}" if round_num > 0 else sha_tag

        dest_dir = self.artifacts_dir / f"task-{task_id}" / safe_stage / subdir
        dest_dir.mkdir(parents=True, exist_ok=True)
        dest_path = dest_dir / safe_name

        if copy:
            if src_path.resolve() != dest_path.resolve():
                shutil.copy2(src_path, dest_path)
        else:
            if src_path.resolve() != dest_path.resolve():
                shutil.move(str(src_path), str(dest_path))

        digest, size_bytes = sha256_file(dest_path)
        rel_path = dest_path.relative_to(self.artifacts_dir).as_posix()
        eff_kind = infer_artifact_kind(orig_name, kind)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            self._ensure_task_exists(conn, task_id)
            now = iso_utc()
            cur = conn.execute(
                """
                INSERT INTO artifacts (
                    task_id, stage, round, head_sha, kind, name,
                    rel_path, sha256, size_bytes, created_by_role, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    task_id,
                    stage,
                    round_num,
                    head_sha,
                    eff_kind,
                    orig_name,
                    rel_path,
                    digest,
                    size_bytes,
                    role,
                    now,
                ),
            )
            art_id = int(cur.lastrowid)
            conn.execute("UPDATE tasks SET updated_at = ? WHERE id = ?", (now, task_id))
            self._append_timeline_tx(
                conn,
                task_id,
                role,
                "artifact_attached",
                stage=stage,
                head_sha=head_sha,
                summary=f"Attached {eff_kind}: {orig_name} ({size_bytes}B)",
                payload={"artifact_id": art_id, "rel_path": rel_path, "kind": eff_kind},
                created_at=now,
            )
            row = conn.execute("SELECT * FROM artifacts WHERE id = ?", (art_id,)).fetchone()
            out = dict(row)
            out["abs_path"] = str((self.artifacts_dir / rel_path).resolve())
            return out

        return self._run_write(_tx)

    def list_artifacts(
        self, task_id: int, *, stage: str | None = None, kind: str | None = None
    ) -> list[dict[str, Any]]:
        def _rx(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            self._ensure_task_exists(conn, task_id)
            clauses = ["task_id = ?"]
            params: list[Any] = [task_id]
            if stage:
                clauses.append("stage = ?")
                params.append(stage)
            if kind:
                clauses.append("kind = ?")
                params.append(kind)
            rows = conn.execute(
                f"SELECT * FROM artifacts WHERE {' AND '.join(clauses)} ORDER BY id ASC",
                params,
            ).fetchall()
            out = []
            for r in rows:
                d = dict(r)
                d["abs_path"] = str((self.artifacts_dir / d["rel_path"]).resolve())
                out.append(d)
            return out

        return self._run_read(_rx)

    def build_visual_gallery(
        self, task_id: int, *, role: str = "human"
    ) -> dict[str, Any]:
        task = self.get_task(task_id)
        anchors = self.get_anchors(task_id)
        artifacts = self.list_artifacts(task_id)
        images = [
            a
            for a in artifacts
            if Path(a["rel_path"]).suffix.lower() in IMAGE_EXTS
            and (self.artifacts_dir / a["rel_path"]).is_file()
        ]
        if not images:
            raise StoreError(f"Task #{task_id} has no image artifacts to render.", EXIT_NOT_FOUND)

        pri = [a for a in images if a["kind"] == "compare_image"]
        other = [a for a in images if a["kind"] != "compare_image"]
        ordered = pri + other

        task_art_root = self.artifacts_dir / f"task-{task_id}"
        task_art_root.mkdir(parents=True, exist_ok=True)
        html_path = task_art_root / "visual-review.html"

        head_sha = anchors.get("head_sha", {}).get("value", "") or ordered[-1]["head_sha"]
        cards_html: list[str] = []
        for img in ordered:
            abs_img = (self.artifacts_dir / img["rel_path"]).resolve()
            rel_from_html = os.path.relpath(abs_img, task_art_root.resolve()).replace("\\", "/")
            esc_src = html.escape(rel_from_html, quote=True)
            esc_title = html.escape(f"[{img['kind']}] {img['name']} (stage={img['stage']}, r{img['round']})")
            cards_html.append(
                f'<div class="card"><h2>{esc_title}</h2>'
                f'<img src="{esc_src}" alt="{esc_title}" onclick="openZoom(this.src)" /></div>'
            )

        sha_display = html.escape(head_sha[:10] if head_sha else "N/A")
        sha_cmd = html.escape(head_sha) if head_sha else "<sha>"
        doc = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<title>Visual Review - Task #{task_id} ({sha_display})</title>
<style>
  body {{ font-family: system-ui, -apple-system, sans-serif; margin: 20px; background: #111418; color: #e8ecf1; }}
  h1 {{ font-size: 18px; margin: 0 0 8px; }}
  .meta {{ color: #9aa4b2; font-size: 13px; margin-bottom: 14px; line-height: 1.6; }}
  code {{ background: #1e293b; padding: 2px 6px; border-radius: 4px; color: #e2e8f0; }}
  .grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 16px; }}
  .card {{ background: #1b2028; border: 1px solid #2d3542; border-radius: 8px; padding: 12px; }}
  .card h2 {{ font-size: 13px; margin: 0 0 8px; word-break: break-all; color: #cbd5e1; }}
  .card img {{ width: 100%; height: auto; border-radius: 4px; background: #0b0d10; cursor: zoom-in; }}
  dialog {{ background: #0b0d10; border: 1px solid #334155; border-radius: 8px; max-width: 95vw; max-height: 95vh; padding: 8px; }}
  dialog img {{ max-width: 92vw; max-height: 88vh; display: block; }}
  dialog::backdrop {{ background: rgba(0,0,0,0.8); }}
</style>
</head>
<body>
<h1>Visual Review — Task #{task_id}: {html.escape(task['title'])} (<code>{sha_display}</code>)</h1>
<div class="meta">
  状态：<code>{html.escape(task['state'])}</code> | 共 {len(ordered)} 张产物图片（优先展示对比图）。点击图片可放大。<br/>
  放行命令：<code>./task.sh decide {task_id} approve --sha {sha_cmd} --auto-transition</code><br/>
  退回命令：<code>./task.sh decide {task_id} request_changes --sha {sha_cmd} --body "具体视觉问题" --auto-transition</code>
</div>
<div class="grid">
{''.join(cards_html)}
</div>
<dialog id="zoom" onclick="this.close()"><img id="zoom-img" src="" alt="zoom" /></dialog>
<script>
function openZoom(src) {{
  const d = document.getElementById('zoom');
  document.getElementById('zoom-img').src = src;
  d.showModal();
}}
</script>
</body>
</html>
"""
        html_path.write_text(doc, encoding="utf-8")
        digest, size_bytes = sha256_file(html_path)
        rel_path = html_path.relative_to(self.artifacts_dir).as_posix()

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            now = iso_utc()
            existing = conn.execute(
                "SELECT id FROM artifacts WHERE task_id = ? AND rel_path = ?",
                (task_id, rel_path),
            ).fetchone()
            if existing is not None:
                conn.execute(
                    """
                    UPDATE artifacts
                    SET head_sha = ?, sha256 = ?, size_bytes = ?, created_by_role = ?, created_at = ?
                    WHERE id = ?
                    """,
                    (head_sha, digest, size_bytes, role, now, int(existing["id"])),
                )
                art_id = int(existing["id"])
            else:
                cur = conn.execute(
                    """
                    INSERT INTO artifacts (
                        task_id, stage, round, head_sha, kind, name,
                        rel_path, sha256, size_bytes, created_by_role, created_at
                    ) VALUES (?, 'e2e', 0, ?, 'html', 'visual-review.html', ?, ?, ?, ?, ?)
                    """,
                    (task_id, head_sha, rel_path, digest, size_bytes, role, now),
                )
                art_id = int(cur.lastrowid)
            return {
                "artifact_id": art_id,
                "task_id": task_id,
                "image_count": len(ordered),
                "rel_path": rel_path,
                "abs_path": str(html_path.resolve()),
                "sha256": digest,
            }

        return self._run_write(_tx)

    # ---------- Unified Context Snapshot ----------

    def get_context(self, task_id: int, *, timeline_limit: int = 20) -> dict[str, Any]:
        task = self.get_task(task_id)
        anchors = self.get_anchors(task_id)
        timeline = self.list_timeline(task_id, limit=timeline_limit)
        decisions = self.list_decisions(task_id)
        artifacts = self.list_artifacts(task_id)
        return {
            "task": task,
            "anchors": {k: v["value"] for k, v in anchors.items()},
            "anchors_detail": anchors,
            "decisions": decisions,
            "artifacts": artifacts,
            "timeline": timeline,
        }


def render_context_markdown(ctx: dict[str, Any]) -> str:
    t = ctx["task"]
    lines = [
        f"# Task #{t['id']}: {t['title']}",
        "",
        f"- **State**: `{t['state']}` | **Source**: `{t['source']}`"
        + (f" (`{t['external_ref']}`)" if t.get("external_ref") else "")
        + f" | **Delivery**: `{t['delivery_mode']}`",
        f"- **Branch**: `{t['branch'] or '(unset)'}` -> `{t['base_branch'] or '(default)'}` | **Labels**: `{', '.join(t['labels']) or '(none)'}`",
        f"- **Description SHA**: `{t['description_sha']}`",
        "",
        "## Description",
        t["description"] or "(empty)",
        "",
        "## Anchors",
    ]
    if ctx["anchors"]:
        for k, v in ctx["anchors"].items():
            lines.append(f"- `{k}` = `{v}`")
    else:
        lines.append("- (none)")

    lines.append("")
    lines.append("## Decisions & Human Feedback")
    if ctx["decisions"]:
        for d in ctx["decisions"]:
            sha_s = f" [{d['target_sha'][:10]}]" if d["target_sha"] else ""
            consumed = " (consumed)" if d["consumed_at"] else ""
            lines.append(
                f"- #{d['id']} `{d['action']}` by `@{d['author']}`{sha_s}{consumed}: {d['body'] or '(no comment)'}"
            )
    else:
        lines.append("- (none)")

    lines.append("")
    lines.append("## Artifacts")
    if ctx["artifacts"]:
        for a in ctx["artifacts"]:
            lines.append(
                f"- #{a['id']} [{a['kind']}] `{a['name']}` (stage=`{a['stage']}`, r{a['round']}, {a['size_bytes']}B) -> `{a['abs_path']}`"
            )
    else:
        lines.append("- (none)")

    lines.append("")
    lines.append("## Recent Timeline")
    if ctx["timeline"]:
        for ev in ctx["timeline"]:
            v_str = f" verdict=`{ev['verdict']}`" if ev["verdict"] else ""
            lines.append(
                f"- [{ev['created_at']}] ({ev['role']}) `{ev['action']}`{v_str}: {ev['summary']}"
            )
    else:
        lines.append("- (none)")
    return "\n".join(lines)


def emit_json(data: Any) -> None:
    print(json.dumps(data, ensure_ascii=False, indent=2))


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="task.sh",
        description="Unified local-first task store CLI for gongcao (SQLite WAL + artifacts).",
    )
    p.add_argument("--db", required=True, help="Path to SQLite tasks.db")
    p.add_argument("--artifacts-dir", required=True, help="Root directory for task artifacts")
    p.add_argument("--role", default=None, help="Caller role (overrides TASK_ROLE)")

    sub = p.add_subparsers(dest="cmd", required=True)

    # init
    sub.add_parser("init", help="Initialize SQLite database and schema")

    # create
    c = sub.add_parser("create", help="Create a new task")
    c.add_argument("--title", required=True)
    c.add_argument("--description", default="")
    c.add_argument("--description-file", default=None)
    c.add_argument("--source", default="local", choices=VALID_SOURCES)
    c.add_argument("--external-ref", default=None)
    c.add_argument("--state", default="todo", choices=VALID_STATES)
    c.add_argument("--delivery-mode", default=None, choices=VALID_DELIVERY_MODES)
    c.add_argument("--priority", type=int, default=0)
    c.add_argument("--labels", default="", help="Comma-separated labels")
    c.add_argument("--branch", default="")
    c.add_argument("--base-branch", default="")
    c.add_argument("--base-sha", default="")
    c.add_argument("--repo-dir", default=None)
    c.add_argument("--no-git-anchor", action="store_true")

    # update
    u = sub.add_parser("update", help="Update task metadata/description")
    u.add_argument("task_id", type=int)
    u.add_argument("--title", default=None)
    u.add_argument("--description", default=None)
    u.add_argument("--description-file", default=None)
    u.add_argument("--priority", type=int, default=None)
    u.add_argument("--delivery-mode", default=None, choices=VALID_DELIVERY_MODES)
    u.add_argument("--branch", default=None)
    u.add_argument("--base-branch", default=None)
    u.add_argument("--add-labels", default="")
    u.add_argument("--remove-labels", default="")

    # get
    g = sub.add_parser("get", help="Get task details as JSON")
    g.add_argument("task_id", type=int)

    # list
    ls = sub.add_parser("list", help="List tasks")
    ls.add_argument("--states", default="", help="Comma-separated states")
    ls.add_argument("--source", default=None, choices=VALID_SOURCES)
    ls.add_argument("--label", default=None)
    ls.add_argument("--limit", type=int, default=50)
    ls.add_argument("--format", default="json", choices=("json", "table"))

    # context
    ctx = sub.add_parser("context", help="Unified task snapshot (desc+anchors+decisions+artifacts+timeline)")
    ctx.add_argument("task_id", type=int)
    ctx.add_argument("--timeline-limit", type=int, default=20)
    ctx.add_argument("--format", default="json", choices=("json", "md"))

    # set-state
    ss = sub.add_parser("set-state", help="Transition task state (privileged)")
    ss.add_argument("task_id", type=int)
    ss.add_argument("state", choices=VALID_STATES)
    ss.add_argument("--reason", default="")
    ss.add_argument("--stage", default="")
    ss.add_argument("--head-sha", default="")
    ss.add_argument("--release-claim", action="store_true")

    # claim
    cl = sub.add_parser("claim", help="Atomically claim next eligible task (privileged)")
    cl.add_argument("--worker", required=True)
    cl.add_argument("--stage", required=True)
    cl.add_argument("--states", default="changes-requested,todo")
    cl.add_argument("--to-state", default=None, choices=VALID_STATES)
    cl.add_argument("--id", type=int, default=None, dest="task_id")
    cl.add_argument("--lease-sec", type=int, default=1800)
    cl.add_argument("--pid", type=int, default=None)

    # heartbeat
    hb = sub.add_parser("heartbeat", help="Extend active task lease (privileged)")
    hb.add_argument("task_id", type=int)
    hb.add_argument("--worker", required=True)
    hb.add_argument("--lease-sec", type=int, default=1800)

    # release
    rl = sub.add_parser("release", help="Release task lease (privileged)")
    rl.add_argument("task_id", type=int)
    rl.add_argument("--worker", default=None)
    rl.add_argument("--to-state", default=None, choices=VALID_STATES)
    rl.add_argument("--reason", default="")
    rl.add_argument("--force", action="store_true")

    # anchor
    anc = sub.add_parser("anchor", help="Manage task anchors")
    anc_sub = anc.add_subparsers(dest="anchor_cmd", required=True)
    anc_set = anc_sub.add_parser("set")
    anc_set.add_argument("task_id", type=int)
    anc_set.add_argument("key")
    anc_set.add_argument("value")
    anc_get = anc_sub.add_parser("get")
    anc_get.add_argument("task_id", type=int)
    anc_get.add_argument("key")
    anc_ls = anc_sub.add_parser("list")
    anc_ls.add_argument("task_id", type=int)
    anc_del = anc_sub.add_parser("del")
    anc_del.add_argument("task_id", type=int)
    anc_del.add_argument("key")

    # progress
    pr = sub.add_parser("progress", help="Append or read task progress timeline")
    pr_sub = pr.add_subparsers(dest="progress_cmd", required=True)
    pr_add = pr_sub.add_parser("add")
    pr_add.add_argument("task_id", type=int)
    pr_add.add_argument("--summary", required=True)
    pr_add.add_argument("--action", default="progress")
    pr_add.add_argument("--stage", default="")
    pr_add.add_argument("--verdict", default="")
    pr_add.add_argument("--head-sha", default="")
    pr_add.add_argument("--payload-json", default="{}")
    pr_add.add_argument("--duration-sec", type=int, default=None)
    pr_add.add_argument("--model", default="")
    pr_ls = pr_sub.add_parser("list")
    pr_ls.add_argument("task_id", type=int)
    pr_ls.add_argument("--limit", type=int, default=50)

    # artifact
    art = sub.add_parser("artifact", help="Attach or list task artifacts")
    art_sub = art.add_subparsers(dest="artifact_cmd", required=True)
    art_add = art_sub.add_parser("add")
    art_add.add_argument("task_id", type=int)
    art_add.add_argument("src_path")
    art_add.add_argument("--stage", default="e2e")
    art_add.add_argument("--round", type=int, default=0, dest="round_num")
    art_add.add_argument("--head-sha", default="")
    art_add.add_argument("--kind", default=None)
    art_add.add_argument("--name", default=None)
    art_add.add_argument("--move", action="store_true")
    art_ls = art_sub.add_parser("list")
    art_ls.add_argument("task_id", type=int)
    art_ls.add_argument("--stage", default=None)
    art_ls.add_argument("--kind", default=None)

    # gallery
    gal = sub.add_parser("gallery", help="Generate visual-review.html for task image artifacts")
    gal.add_argument("task_id", type=int)

    # decide
    dec = sub.add_parser("decide", help="Record human decision/feedback (privileged)")
    dec.add_argument("task_id", type=int)
    dec.add_argument("action", choices=VALID_DECISION_ACTIONS)
    dec.add_argument("--author", default=os.environ.get("USER", "owner"))
    dec.add_argument("--sha", default="", dest="target_sha")
    dec.add_argument("--body", default="")
    dec.add_argument("--body-file", default=None)
    dec.add_argument("--source", default="local", choices=VALID_SOURCES)
    dec.add_argument("--dedup-key", default=None)
    dec.add_argument("--auto-transition", action="store_true")
    dec.add_argument("--approve-state", default="e2e-passed", choices=VALID_STATES)

    # decisions list / consume
    dls = sub.add_parser("decisions", help="List decisions for a task")
    dls.add_argument("task_id", type=int)
    dls.add_argument("--unconsumed", action="store_true")

    dcon = sub.add_parser("consume-decision", help="Mark a decision as consumed (privileged)")
    dcon.add_argument("decision_id", type=int)

    # find-branch / get-by-ref
    fb = sub.add_parser("find-branch", help="Find task associated with a git branch")
    fb.add_argument("branch")

    gbr = sub.add_parser("get-by-ref", help="Find task by source and external_ref")
    gbr.add_argument("source", choices=VALID_SOURCES)
    gbr.add_argument("external_ref")

    # comment (pinned stage comments keyed by marker)
    cm = sub.add_parser("comment", help="Read or write pinned stage comments")
    cm_sub = cm.add_subparsers(dest="comment_cmd", required=True)
    cm_set = cm_sub.add_parser("set")
    cm_set.add_argument("kind", choices=("issue", "pr"))
    cm_set.add_argument("task_id", type=int)
    cm_set.add_argument("--marker", required=True)
    cm_set.add_argument("--body", default=None)
    cm_set.add_argument("--body-file", default=None)
    cm_get = cm_sub.add_parser("get")
    cm_get.add_argument("kind", choices=("issue", "pr"))
    cm_get.add_argument("task_id", type=int)
    cm_get.add_argument("--marker", required=True)
    cm_ls = cm_sub.add_parser("list")
    cm_ls.add_argument("task_id", type=int)
    cm_ls.add_argument("--kind", default=None, choices=("issue", "pr"))

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    role = current_role(args.role)
    store = TaskStore(Path(args.db), Path(args.artifacts_dir))

    try:
        if args.cmd == "init":
            emit_json({"db": str(store.db_path), "artifacts_dir": str(store.artifacts_dir), "schema_version": SCHEMA_VERSION})
            return 0

        if args.cmd == "create":
            desc = read_text_arg(args.description, args.description_file) or ""
            labels = [x for x in args.labels.split(",") if x.strip()] if args.labels else []
            eff_repo_dir = args.repo_dir or os.environ.get("TASK_REPO_DIR") or None
            default_base = os.environ.get("TASK_DEFAULT_BASE_BRANCH", "")
            # 仅对本地任务（或显式指定 --repo-dir/--base-sha/--base-branch）执行自动 Git 基线锚定
            skip_git = args.no_git_anchor or (
                args.source != "local"
                and not args.repo_dir
                and not args.base_branch
                and not args.base_sha
            )
            res_base_branch, res_base_sha, res_head_sha = resolve_git_creation_anchors(
                repo_dir=eff_repo_dir,
                explicit_base_branch=args.base_branch,
                default_base_branch=default_base if args.source == "local" else "",
                explicit_base_sha=args.base_sha,
                explicit_branch=args.branch,
                no_git_anchor=skip_git,
            )
            emit_json(
                store.create_task(
                    title=args.title,
                    description=desc,
                    source=args.source,
                    external_ref=args.external_ref,
                    state=args.state,
                    delivery_mode=args.delivery_mode,
                    priority=args.priority,
                    labels=labels,
                    branch=args.branch,
                    base_branch=res_base_branch,
                    base_sha=res_base_sha,
                    head_sha=res_head_sha,
                    role=role,
                )
            )
            return 0

        if args.cmd == "update":
            desc = read_text_arg(args.description, args.description_file)
            add_lbls = [x for x in args.add_labels.split(",") if x.strip()] if args.add_labels else None
            rem_lbls = [x for x in args.remove_labels.split(",") if x.strip()] if args.remove_labels else None
            emit_json(
                store.update_task(
                    args.task_id,
                    title=args.title,
                    description=desc,
                    priority=args.priority,
                    delivery_mode=args.delivery_mode,
                    branch=args.branch,
                    base_branch=args.base_branch,
                    add_labels=add_lbls,
                    remove_labels=rem_lbls,
                    role=role,
                )
            )
            return 0

        if args.cmd == "get":
            emit_json(store.get_task(args.task_id))
            return 0

        if args.cmd == "list":
            states = [x.strip() for x in args.states.split(",") if x.strip()] if args.states else None
            rows = store.list_tasks(states=states, source=args.source, label=args.label, limit=args.limit)
            if args.format == "table":
                if not rows:
                    print("(no tasks)")
                else:
                    print(f"{'ID':>4}  {'STATE':<18}  {'SOURCE':<8}  {'CLAIMED_BY':<14}  TITLE")
                    for r in rows:
                        cb = r.get("claimed_by") or "-"
                        print(f"{r['id']:>4}  {r['state']:<18}  {r['source']:<8}  {cb:<14}  {r['title']}")
            else:
                emit_json(rows)
            return 0

        if args.cmd == "context":
            ctx = store.get_context(args.task_id, timeline_limit=args.timeline_limit)
            if args.format == "md":
                print(render_context_markdown(ctx))
            else:
                emit_json(ctx)
            return 0

        if args.cmd == "set-state":
            emit_json(
                store.set_state(
                    args.task_id,
                    args.state,
                    reason=args.reason,
                    stage=args.stage,
                    head_sha=args.head_sha,
                    release_claim=args.release_claim,
                    role=role,
                )
            )
            return 0

        if args.cmd == "claim":
            states = [x.strip() for x in args.states.split(",") if x.strip()]
            claimed = store.claim_task(
                worker=args.worker,
                stage=args.stage,
                states=states,
                to_state=args.to_state,
                task_id=args.task_id,
                lease_sec=args.lease_sec,
                pid=args.pid,
                role=role,
            )
            emit_json(claimed)
            return 0

        if args.cmd == "heartbeat":
            emit_json(
                store.heartbeat_claim(
                    args.task_id, worker=args.worker, lease_sec=args.lease_sec, role=role
                )
            )
            return 0

        if args.cmd == "release":
            emit_json(
                store.release_claim(
                    args.task_id,
                    worker=args.worker,
                    to_state=args.to_state,
                    reason=args.reason,
                    force=args.force,
                    role=role,
                )
            )
            return 0

        if args.cmd == "anchor":
            if args.anchor_cmd == "set":
                emit_json(store.set_anchor(args.task_id, args.key, args.value, role=role))
            elif args.anchor_cmd == "get":
                anchors = store.get_anchors(args.task_id)
                if args.key not in anchors:
                    raise StoreError(
                        f"Anchor '{args.key}' not found on task #{args.task_id}.",
                        EXIT_NOT_FOUND,
                    )
                print(anchors[args.key]["value"])
            elif args.anchor_cmd == "list":
                emit_json(store.get_anchors(args.task_id))
            elif args.anchor_cmd == "del":
                deleted = store.delete_anchor(args.task_id, args.key, role=role)
                emit_json({"task_id": args.task_id, "key": args.key, "deleted": deleted})
            return 0

        if args.cmd == "progress":
            if args.progress_cmd == "add":
                try:
                    payload = json.loads(args.payload_json or "{}")
                    if not isinstance(payload, dict):
                        raise ValueError("payload must be a JSON object")
                except ValueError as exc:
                    raise StoreError(f"Invalid --payload-json: {exc}", EXIT_USAGE)
                emit_json(
                    store.add_progress(
                        args.task_id,
                        summary=args.summary,
                        action=args.action,
                        stage=args.stage,
                        verdict=args.verdict,
                        head_sha=args.head_sha,
                        payload=payload,
                        duration_sec=args.duration_sec,
                        model=args.model,
                        role=role,
                    )
                )
            elif args.progress_cmd == "list":
                emit_json(store.list_timeline(args.task_id, limit=args.limit))
            return 0

        if args.cmd == "artifact":
            if args.artifact_cmd == "add":
                emit_json(
                    store.attach_artifact(
                        args.task_id,
                        Path(args.src_path),
                        stage=args.stage,
                        round_num=args.round_num,
                        head_sha=args.head_sha,
                        kind=args.kind,
                        name=args.name,
                        copy=not args.move,
                        role=role,
                    )
                )
            elif args.artifact_cmd == "list":
                emit_json(store.list_artifacts(args.task_id, stage=args.stage, kind=args.kind))
            return 0

        if args.cmd == "gallery":
            emit_json(store.build_visual_gallery(args.task_id, role=role))
            return 0

        if args.cmd == "decide":
            body = read_text_arg(args.body, args.body_file) or ""
            emit_json(
                store.record_decision(
                    args.task_id,
                    action=args.action,
                    author=args.author,
                    body=body,
                    target_sha=args.target_sha,
                    source=args.source,
                    dedup_key=args.dedup_key,
                    auto_transition=args.auto_transition,
                    approve_state=args.approve_state,
                    role=role,
                )
            )
            return 0

        if args.cmd == "decisions":
            emit_json(store.list_decisions(args.task_id, unconsumed_only=args.unconsumed))
            return 0

        if args.cmd == "consume-decision":
            emit_json(store.consume_decision(args.decision_id, role=role))
            return 0

        if args.cmd == "find-branch":
            emit_json(store.find_by_branch(args.branch))
            return 0

        if args.cmd == "get-by-ref":
            emit_json(store.get_by_ref(args.source, args.external_ref))
            return 0

        if args.cmd == "comment":
            if args.comment_cmd == "set":
                body = read_text_arg(args.body, args.body_file)
                if body is None:
                    raise StoreError("comment set requires --body or --body-file", EXIT_USAGE)
                emit_json(
                    store.set_comment(
                        args.task_id, kind=args.kind, marker=args.marker, body=body, role=role
                    )
                )
            elif args.comment_cmd == "get":
                text = store.get_comment(args.task_id, kind=args.kind, marker=args.marker)
                if text:
                    sys.stdout.write(text)
                    if not text.endswith("\n"):
                        sys.stdout.write("\n")
            elif args.comment_cmd == "list":
                emit_json(store.list_comments(args.task_id, kind=args.kind))
            return 0

        raise StoreError(f"Unknown command: {args.cmd}", EXIT_USAGE)

    except StoreError as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return exc.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
