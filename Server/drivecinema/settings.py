from dataclasses import dataclass
from pathlib import Path
import os


@dataclass(frozen=True)
class Settings:
    data_dir: Path
    download_dir: Path
    encryption_key: str
    oauth_file: Path | None = None
    rpc_url: str = 'http://127.0.0.1:9091/transmission/rpc'
    rpc_user: str = 'drivecinema'
    rpc_password: str = ''
    # Account defaults; per-account overrides live in the quotas table. None means unlimited.
    max_task_bytes: int = 4 * 1024**3
    monthly_traffic_bytes: int | None = 20 * 1024**3
    quota_timezone: str = 'Asia/Shanghai'
    reserve_bytes: int = 1024**3
    active_per_user: int = 2
    active_global: int = 5
    # Stop local downloads with no new file bytes (including metadata waits).
    download_stall_seconds: int = 30 * 60
    # Outstanding jobs per user (queued and running); jobs beyond the active limits wait in the queue.
    queued_per_user: int = 15
    retention_hours: int = 24
    # Seeding ends early once a torrent has uploaded this many times what it downloaded; 0 lifts the limit.
    seed_ratio_limit: float = 2.0
    session_days: int = 30
    # A download node keeps a job while it renews this lease; afterwards the job returns to the queue.
    node_lease_seconds: int = 180

    @classmethod
    def environment(cls):
        return cls(
            data_dir=Path(os.environ.get('DRIVECINEMA_DATA_DIR', '/var/lib/drivecinema')),
            download_dir=Path(os.environ.get('DRIVECINEMA_DOWNLOAD_DIR', '/srv/pt/downloads/drivecinema')),
            encryption_key=encryption_key(),
            oauth_file=Path(os.environ['GOOGLE_OAUTH_FILE']) if os.environ.get('GOOGLE_OAUTH_FILE') else None,
            rpc_url=os.environ.get('TRANSMISSION_RPC_URL', 'http://127.0.0.1:9091/transmission/rpc'),
            rpc_user=os.environ.get('TRANSMISSION_RPC_USER', 'drivecinema'),
            rpc_password=os.environ.get('TRANSMISSION_RPC_PASSWORD', ''),
            max_task_bytes=int(os.environ.get('MAX_TASK_BYTES', str(4 * 1024**3))),
            monthly_traffic_bytes=optional_bytes(os.environ.get('MONTHLY_TRAFFIC_BYTES', str(20 * 1024**3))),
            quota_timezone=os.environ.get('QUOTA_TIMEZONE', 'Asia/Shanghai'),
            reserve_bytes=int(os.environ.get('DISK_RESERVE_BYTES', str(1024**3))),
            retention_hours=int(os.environ.get('SEED_RETENTION_HOURS', '24')),
            seed_ratio_limit=float(os.environ.get('SEED_RATIO_LIMIT', '2')),
            queued_per_user=int(os.environ.get('QUEUED_PER_USER', '15')),
            # 0 hands every new job to download nodes, e.g. while accepting a new node.
            active_global=int(os.environ.get('ACTIVE_GLOBAL', '5')),
            download_stall_seconds=int(os.environ.get('DOWNLOAD_STALL_SECONDS', '1800')),
        )


def encryption_key():
    """DRIVECINEMA_ENCRYPTION_KEY, or the contents of DRIVECINEMA_ENCRYPTION_KEY_FILE (as in Docker)."""
    if os.environ.get('DRIVECINEMA_ENCRYPTION_KEY'):
        return os.environ['DRIVECINEMA_ENCRYPTION_KEY']
    path = os.environ.get('DRIVECINEMA_ENCRYPTION_KEY_FILE')
    if path and Path(path).is_file():
        return Path(path).read_text().strip()
    raise KeyError('Set DRIVECINEMA_ENCRYPTION_KEY or DRIVECINEMA_ENCRYPTION_KEY_FILE.')


def optional_bytes(value):
    return None if value.strip().lower() in ('', 'unlimited') else int(value)
