"""Colab 24h-Recycle Safe SQLite Persistence Manager.

Never runs SQLite WAL directly on Google Drive FUSE mounts (`/content/drive/MyDrive`).
Instead:
1. Worker runs at full local SSD speed inside `local_data_dir` (e.g. `/content/trove_worker_data`).
2. On startup (before opening stores), `restore_from_backup()` copies the latest atomic snapshot
   from `drive_backup_dir` into `local_data_dir` if local files do not exist yet.
3. A background daemon thread runs `sqlite3.Connection.backup()` every `interval_sec` (default 180s)
   to a temporary file and atomically swaps it into `drive_backup_dir` via `os.replace()`.
"""

from __future__ import annotations

import json
import os
import shutil
import sqlite3
import threading
import time
from pathlib import Path
from typing import Iterable, List, Optional, Tuple


DEFAULT_DB_NAMES: Tuple[str, ...] = ("worker_jobs.sqlite", "worker_feedback.sqlite")


def hot_backup_sqlite(src_db: Path, dst_db: Path) -> bool:
    """Create a consistent, non-blocking SQLite snapshot via the official SQLite backup API."""
    if not src_db.is_file():
        return False
    dst_db.parent.mkdir(parents=True, exist_ok=True)
    tmp_dst = dst_db.with_suffix(dst_db.suffix + ".tmp")
    src_conn = sqlite3.connect(str(src_db), timeout=10.0)
    try:
        dst_conn = sqlite3.connect(str(tmp_dst), timeout=10.0)
        try:
            src_conn.backup(dst_conn)
        finally:
            dst_conn.close()
    finally:
        src_conn.close()
    os.replace(str(tmp_dst), str(dst_db))
    return True


class ColabDriveBackupManager:
    """Coordinates startup restore and periodic atomic SQLite hot-backups to Google Drive."""

    def __init__(
        self,
        local_data_dir: Path,
        drive_backup_dir: Path,
        interval_sec: int = 180,
        db_names: Iterable[str] = DEFAULT_DB_NAMES,
    ) -> None:
        self.local_data_dir = Path(local_data_dir)
        self.drive_backup_dir = Path(drive_backup_dir)
        self.interval_sec = max(10, int(interval_sec))
        self.db_names = tuple(db_names)
        self._stop = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self.backups_completed = 0

    def restore_from_backup(self) -> List[str]:
        """Restore missing local SQLite DBs from Google Drive backup before WorkerRuntime starts."""
        self.local_data_dir.mkdir(parents=True, exist_ok=True)
        restored: List[str] = []
        if not self.drive_backup_dir.is_dir():
            return restored
        for name in self.db_names:
            src = self.drive_backup_dir / name
            dst = self.local_data_dir / name
            if src.is_file() and not dst.exists():
                tmp = dst.with_suffix(dst.suffix + ".restore_tmp")
                shutil.copy2(str(src), str(tmp))
                os.replace(str(tmp), str(dst))
                restored.append(name)
        return restored

    def backup_now(self) -> List[str]:
        """Run an immediate atomic SQLite hot-backup of all tracked databases."""
        self.drive_backup_dir.mkdir(parents=True, exist_ok=True)
        backed_up: List[str] = []
        for name in self.db_names:
            src = self.local_data_dir / name
            dst = self.drive_backup_dir / name
            if hot_backup_sqlite(src, dst):
                backed_up.append(name)
        if backed_up:
            self.backups_completed += 1
        return backed_up

    def write_endpoint_manifest(self, public_url: str) -> Path:
        """Persist current tunnel URL to Google Drive so clients can auto-discover quick tunnels."""
        self.drive_backup_dir.mkdir(parents=True, exist_ok=True)
        target = self.drive_backup_dir / "endpoint.json"
        tmp = target.with_suffix(".json.tmp")
        payload = {
            "url": public_url.rstrip("/"),
            "updatedAtMs": int(time.time() * 1000),
        }
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(str(tmp), str(target))
        return target

    def start(self) -> None:
        if self._thread is not None:
            return
        self._thread = threading.Thread(
            target=self._loop, name="trove-colab-drive-backup", daemon=True
        )
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop.wait(timeout=self.interval_sec):
            try:
                self.backup_now()
            except Exception:
                pass

    def stop_and_flush(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=3.0)
            self._thread = None
        try:
            self.backup_now()
        except Exception:
            pass
