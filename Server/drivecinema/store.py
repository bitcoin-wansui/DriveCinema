import hashlib
import secrets
import sqlite3
import time
from contextlib import contextmanager
from cryptography.fernet import Fernet


class Store:
    def __init__(self, settings):
        self.settings = settings
        self.box = Fernet(settings.encryption_key.encode())
        settings.data_dir.mkdir(parents=True, exist_ok=True)
        self.path = settings.data_dir / 'jobs.sqlite3'
        with self.connect() as db:
            db.executescript('''
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS account_deletions (
                    user_id TEXT PRIMARY KEY, requested REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS users (
                    id TEXT PRIMARY KEY, refresh BLOB NOT NULL, drive_root TEXT,
                    created REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS sessions (
                    hash TEXT PRIMARY KEY, user_id TEXT NOT NULL, expires REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY, user_id TEXT NOT NULL, request_id TEXT NOT NULL,
                    kind TEXT NOT NULL, source BLOB NOT NULL, name TEXT NOT NULL,
                    state TEXT NOT NULL, action TEXT, torrent_id INTEGER, torrent_hash TEXT,
                    total INTEGER NOT NULL DEFAULT 0, downloaded INTEGER NOT NULL DEFAULT 0,
                    uploaded INTEGER NOT NULL DEFAULT 0, drive_folder TEXT,
                    error TEXT, created REAL NOT NULL, updated REAL NOT NULL,
                    completed REAL, cleanup_at REAL, cleaned INTEGER NOT NULL DEFAULT 0,
                    UNIQUE(user_id,request_id)
                );
                CREATE TABLE IF NOT EXISTS folders (
                    job_id TEXT NOT NULL, path TEXT NOT NULL, remote_id TEXT NOT NULL,
                    PRIMARY KEY(job_id,path)
                );
                CREATE TABLE IF NOT EXISTS uploads (
                    job_id TEXT NOT NULL, path TEXT NOT NULL, remote_id TEXT NOT NULL,
                    session BLOB, offset INTEGER NOT NULL DEFAULT 0,
                    size INTEGER NOT NULL, md5 TEXT, verified INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(job_id,path)
                );
                CREATE TABLE IF NOT EXISTS quotas (
                    user_id TEXT PRIMARY KEY, task_bytes INTEGER, monthly_bytes INTEGER, updated REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ai_tokens (
                    id TEXT PRIMARY KEY, user_id TEXT NOT NULL, hash TEXT UNIQUE NOT NULL,
                    label TEXT NOT NULL, created REAL NOT NULL, last_used REAL
                );
                CREATE TABLE IF NOT EXISTS nodes (
                    id TEXT PRIMARY KEY, name TEXT UNIQUE NOT NULL, token TEXT UNIQUE NOT NULL,
                    slots INTEGER NOT NULL, created REAL NOT NULL, seen REAL
                );
            ''')
            columns = lambda table: {row['name'] for row in db.execute(f'PRAGMA table_info({table})')}
            if 'email' not in columns('users'):
                db.execute('ALTER TABLE users ADD COLUMN email TEXT')
            if 'download_progress_at' not in columns('jobs'):
                db.execute('ALTER TABLE jobs ADD COLUMN download_progress_at REAL')
            # Existing tasks were admitted under the old limits; new magnets start unchecked until metadata arrives.
            if 'quota_checked' not in columns('jobs'):
                db.execute('ALTER TABLE jobs ADD COLUMN quota_checked INTEGER NOT NULL DEFAULT 1')
            # NULL node: this server runs the job. Otherwise the node holds it until lease_until.
            if 'node' not in columns('jobs'):
                db.execute('ALTER TABLE jobs ADD COLUMN node TEXT')
                db.execute('ALTER TABLE jobs ADD COLUMN lease_until REAL')
            # Deleted jobs leave the user's list but keep their row, so monthly traffic still counts them.
            if 'deleted' not in columns('jobs'):
                db.execute('ALTER TABLE jobs ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0')
            # High-water mark of bytes downloaded on prior nodes so lease expiry does not erase quota usage.
            if 'prior_downloaded' not in columns('jobs'):
                db.execute('ALTER TABLE jobs ADD COLUMN prior_downloaded INTEGER NOT NULL DEFAULT 0')
            # Set once the torrent has uploaded its share (Settings.seed_ratio_limit): it seeds no further,
            # and the server copy goes as soon as the Drive upload is verified.
            if 'seed_done' not in columns('jobs'):
                db.execute('ALTER TABLE jobs ADD COLUMN seed_done INTEGER NOT NULL DEFAULT 0')

    @contextmanager
    def connect(self):
        db = sqlite3.connect(self.path, timeout=30)
        db.row_factory = sqlite3.Row
        try:
            yield db
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.close()

    def encrypt(self, text):
        return self.box.encrypt(text.encode())

    def decrypt(self, value):
        return self.box.decrypt(value).decode()

    def user(self, user_id):
        with self.connect() as db:
            row = db.execute('SELECT * FROM users WHERE id=?', (user_id,)).fetchone()
        return dict(row) if row else None

    def set_user(self, user_id, refresh, root=None, email=None):
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            if db.execute("SELECT 1 FROM account_deletions WHERE user_id=?", (user_id,)).fetchone():
                from .rpc import ServiceError
                raise ServiceError("Account deletion is in progress. Please wait before signing in again.")
            db.execute('''INSERT INTO users(id,refresh,drive_root,created,email) VALUES(?,?,?,?,?)
                          ON CONFLICT(id) DO UPDATE SET refresh=excluded.refresh,
                          drive_root=COALESCE(excluded.drive_root,users.drive_root),
                          email=COALESCE(excluded.email,users.email)''',
                       (user_id, self.encrypt(refresh), root, time.time(), email))

    def set_root(self, user_id, root):
        with self.connect() as db:
            db.execute('UPDATE users SET drive_root=? WHERE id=?', (root, user_id))

    def session(self, user_id):
        token = secrets.token_urlsafe(48)
        expires = time.time() + self.settings.session_days * 86400
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            if (not db.execute('SELECT 1 FROM users WHERE id=?', (user_id,)).fetchone()
                    or db.execute('SELECT 1 FROM account_deletions WHERE user_id=?', (user_id,)).fetchone()):
                from .rpc import ServiceError
                raise ServiceError('Account is absent or deletion is in progress.')
            db.execute('DELETE FROM sessions WHERE expires<?', (time.time(),))
            db.execute('INSERT INTO sessions VALUES(?,?,?)', (hashlib.sha256(token.encode()).hexdigest(), user_id, expires))
        return token, expires

    def authenticate(self, token):
        with self.connect() as db:
            row = db.execute('''SELECT s.user_id FROM sessions s JOIN users u ON u.id=s.user_id
                                WHERE s.hash=? AND s.expires>?
                                AND NOT EXISTS(SELECT 1 FROM account_deletions d WHERE d.user_id=s.user_id)''',
                             (hashlib.sha256(token.encode()).hexdigest(), time.time())).fetchone()
        return row['user_id'] if row else None

    def jobs(self, user_id=None):
        with self.connect() as db:
            rows = db.execute('SELECT * FROM jobs' + (' WHERE user_id=?' if user_id else '') + ' ORDER BY created DESC',
                              (user_id,) if user_id else ()).fetchall()
        return [dict(row) for row in rows]

    def job(self, job_id, user_id=None):
        with self.connect() as db:
            row = db.execute('SELECT * FROM jobs WHERE id=?' + (' AND user_id=?' if user_id else ''),
                             (job_id, user_id) if user_id else (job_id,)).fetchone()
        return dict(row) if row else None

    def update_job(self, job_id, **values):
        allowed = {'action','name','state','torrent_id','torrent_hash','total','downloaded','prior_downloaded','uploaded','drive_folder','error','completed','cleanup_at','cleaned','quota_checked','node','lease_until','download_progress_at','deleted','seed_done'}
        assert values.keys() <= allowed
        values['updated'] = time.time()
        with self.connect() as db:
            db.execute('UPDATE jobs SET ' + ','.join(key + '=?' for key in values) + ' WHERE id=?', (*values.values(), job_id))

    def transition(self, job_id, states, **values):
        """Local worker state change; jobs held by a remote node never match."""
        assert values.keys() <= {'state','error','completed','cleanup_at','uploaded'}
        values['updated'] = time.time()
        with self.connect() as db:
            result = db.execute('UPDATE jobs SET '+','.join(k+'=?' for k in values)+
                                ' WHERE id=? AND action IS NULL AND node IS NULL AND state IN ('+','.join('?' for _ in states)+')',
                                (*values.values(),job_id,*states))
            return result.rowcount == 1

    def set_quota(self, user_id, task_bytes, monthly_bytes):
        """Values: None uses the server default, quota.UNLIMITED removes the limit."""
        with self.connect() as db:
            db.execute('''INSERT INTO quotas VALUES(?,?,?,?) ON CONFLICT(user_id) DO UPDATE SET
                          task_bytes=excluded.task_bytes, monthly_bytes=excluded.monthly_bytes, updated=excluded.updated''',
                       (user_id, task_bytes, monthly_bytes, time.time()))

    def folder(self, job, path):
        with self.connect() as db:
            row = db.execute('SELECT remote_id FROM folders WHERE job_id=? AND path=?', (job,path)).fetchone()
        return row['remote_id'] if row else None

    def save_folder(self, job, path, remote):
        with self.connect() as db:
            db.execute('INSERT OR REPLACE INTO folders VALUES(?,?,?)', (job,path,remote))

    def upload(self, job, path):
        with self.connect() as db:
            row = db.execute('SELECT * FROM uploads WHERE job_id=? AND path=?', (job,path)).fetchone()
        return dict(row) if row else None

    def save_upload(self, job, path, remote, size, **values):
        with self.connect() as db:
            db.execute('INSERT OR IGNORE INTO uploads(job_id,path,remote_id,size) VALUES(?,?,?,?)', (job,path,remote,size))
            if values:
                assert values.keys() <= {'session','offset','verified','md5'}
                if values.get('session') is not None:
                    values['session'] = self.encrypt(values['session'])
                db.execute('UPDATE uploads SET ' + ','.join(key + '=?' for key in values) + ' WHERE job_id=? AND path=?',
                           (*values.values(),job,path))


def public_job(job, rates=None):
    from .paths import content_name
    total = job['total']
    rates = rates or {}
    return dict(downloadRate=rates.get('download') if job['state']=='downloading' else None,
                uploadRate=rates.get('upload') if job['state']=='uploading' else None,
                id=job['id'], name=content_name(job['name']) or '等待获取任务名称', state=job['state'], totalBytes=total,
                downloadedBytes=job['downloaded'], uploadedBytes=job['uploaded'],
                downloadProgress=min(1,job['downloaded']/total) if total else 0,
                uploadProgress=min(1,job['uploaded']/total) if total else 0,
                pendingAction=job['action'], error=job['error'], driveFolderID=job['drive_folder'], cleanupAt=job['cleanup_at'],
                completedAt=job['completed'], localCleaned=bool(job['cleaned']), infoHash=job['torrent_hash'])
