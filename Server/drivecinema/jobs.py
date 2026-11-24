"""Cloud download task operations for one account.

Shared by the REST API and the MCP endpoint, so both enforce the same quotas, limits and
state rules. Failures raise JobError with the HTTP status the REST API answers with.
"""
import shutil
import time
import uuid
from . import nodes, quota
from .paths import validate_source, source_name, source_hash
from .store import public_job
from .worker import occupies_slot, reserves_disk

ACTIONS = {
    'pause': ('downloading',), 'resume': ('paused',), 'retry': ('failed',),
    'cancel': ('queued','adding','downloading','paused','uploading','failed'),
    'cleanup': ('uploaded','cancelled'),
    'delete': ('queued','adding','downloading','paused','uploading','failed','uploaded','cancelled'),
}


class JobError(Exception):
    def __init__(self, status, detail):
        super().__init__(detail)
        self.status, self.detail = status, detail


def listing(store, settings, rates, identity):
    with store.connect() as db:
        usage = quota.summary(db, settings, identity)
    jobs = [public_job(job, rates.get(job['id'])) for job in store.jobs(identity) if not job['deleted']]
    return {'jobs': jobs, 'quota': usage}


def add(store, settings, identity, request_id, kind, source, wakeup=None):
    """Queue a magnet or base64 .torrent. Repeating a request ID returns the same task."""
    size = validate_source(kind, source)
    if kind == 'torrent' and size <= 0:
        raise JobError(400, '种子没有可下载内容。')
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        if (not db.execute('SELECT 1 FROM users WHERE id=?', (identity,)).fetchone()
                or db.execute('SELECT 1 FROM account_deletions WHERE user_id=?', (identity,)).fetchone()):
            raise JobError(401, '账号已注销或正在删除。')
        existing = db.execute('SELECT * FROM jobs WHERE user_id=? AND request_id=?', (identity, request_id)).fetchone()
        if existing and (existing['deleted'] or existing['state'] == 'cancelled'):
            # A deleted or cancelled task no longer answers for its request: asking again queues a new one.
            db.execute('UPDATE jobs SET request_id=? WHERE id=?', (request_id+':'+existing['id'], existing['id']))
            existing = None
        if existing:
            if existing['kind'] != kind or store.decrypt(existing['source']) != source:
                raise JobError(409, '请求标识已用于其他任务。')
            return public_job(dict(existing))
        info_hash = source_hash(kind, source)
        # The same torrent twice would only fail in Transmission; say so before queueing it.
        if info_hash and db.execute('''SELECT 1 FROM jobs WHERE user_id=? AND torrent_hash=? AND deleted=0
                                       AND (state IN ('queued','adding','downloading','paused','uploading')
                                            OR (state='uploaded' AND cleaned=0))''', (identity, info_hash)).fetchone():
            raise JobError(409, '该资源已在云端下载列表中。')
        limits = quota.limits(db, settings, identity)
        if limits['task'] is not None and size > limits['task']:
            raise JobError(413, '种子内容超过此账号的单任务上限。')
        if limits['monthly'] is not None and quota.used(db, settings, identity)+max(size, 1) > limits['monthly']:
            raise JobError(403, '本月下载流量配额不足。')
        pending = db.execute("SELECT user_id FROM jobs WHERE state IN ('queued','adding','downloading','uploading','paused')").fetchall()
        if sum(job['user_id'] == identity for job in pending) >= settings.queued_per_user:
            raise JobError(429, '排队任务达到上限，请等待现有任务完成。')
        # Queued jobs hold no disk yet; the worker re-checks space before starting each one,
        # and a live download node can take jobs this server has no room for.
        local_jobs = [dict(x) for x in db.execute('SELECT * FROM jobs WHERE node IS NULL AND deleted=0').fetchall()]
        reserved = [x for x in local_jobs if reserves_disk(x)]
        outstanding = sum(max(0, (job['total'] or settings.max_task_bytes)-job['downloaded']) for job in reserved)
        if (shutil.disk_usage(settings.download_dir).free-outstanding < settings.reserve_bytes+(size or settings.max_task_bytes)
                and not nodes.available(db, settings)):
            raise JobError(507, '服务器暂存空间不足，请稍后再试。')
        job_id = str(uuid.uuid4())
        now = time.time()
        if info_hash:
            # Ask a node holding this user's old failed copy of the same torrent to drop it first.
            db.execute('''UPDATE jobs SET action='cleanup', updated=?
                          WHERE user_id=? AND torrent_hash=? AND state='failed' AND cleaned=0
                                AND action IS NULL AND node IS NOT NULL''', (now, identity, info_hash))
        # Known sizes are charged now; magnets are checked by the worker once metadata gives the size.
        db.execute('''INSERT INTO jobs(id,user_id,request_id,kind,source,name,state,total,created,updated,quota_checked,torrent_hash)
                      VALUES(?,?,?,?,?,?,'queued',?,?,?,?,?)''',
                   (job_id, identity, request_id, kind, store.encrypt(source), source_name(kind, source), size, now, now, int(size > 0), info_hash))
    if wakeup is not None:
        wakeup.set()
    return public_job(store.job(job_id))


def act(store, settings, rates, identity, job_id, action, wakeup=None):
    """Record a user action for the worker, or apply a deletion at once."""
    deleted_result = None
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        row = db.execute('SELECT * FROM jobs WHERE id=? AND user_id=? AND deleted=0', (job_id, identity)).fetchone()
        if not row:
            raise JobError(404, '任务不存在。')
        if action not in ACTIONS or row['state'] not in ACTIONS[action] or (row['cleaned'] and action != 'delete'):
            raise JobError(409, '当前状态不支持此操作。')
        if row['action'] and action != 'delete':
            raise JobError(409, '上一项操作正在处理，请稍后重试。')
        if action == 'delete':
            # Drive files stay. The row stays hidden so this month's traffic still counts it.
            # Node-held jobs keep `node` until the node removes its copy and reports `cleaned`
            # (or its lease expires), so account deletion waits and uploads/folders are purged cleanly.
            values = dict(deleted=1, action=None, cleanup_at=None, updated=time.time())
            if row['state'] != 'uploaded':
                values['state'] = 'cancelled'
            db.execute('UPDATE jobs SET '+','.join(k+'=?' for k in values)+' WHERE id=?', (*values.values(), job_id))
            if not row['node'] and row['cleaned']:
                db.execute('DELETE FROM uploads WHERE job_id=?', (job_id,))
                db.execute('DELETE FROM folders WHERE job_id=?', (job_id,))
            rates.pop(job_id, None)
            deleted_result = public_job({**dict(row), **values})
        else:
            if action == 'resume' and row['node']:
                # A node keeps a paused job's files, so it resumes there or not at all; a local job
                # without a free slot goes back to the queue instead (see Worker.action).
                all_jobs = [dict(x) for x in db.execute('SELECT * FROM jobs WHERE deleted=0').fetchall()]
                active = [x for x in all_jobs if x['id'] != job_id and occupies_slot(x)]
                slots = db.execute('SELECT slots FROM nodes WHERE id=?', (row['node'],)).fetchone()
                if (sum(x['user_id'] == identity for x in active) >= settings.active_per_user
                        or (slots and sum(x['node'] == row['node'] for x in active) >= slots['slots'])):
                    raise JobError(429, '活跃任务已满，请等待其他任务完成或暂停后再继续。')
            if action == 'retry':
                _check_retry(db, settings, identity, row)
            db.execute('UPDATE jobs SET action=?,updated=? WHERE id=?', (action, time.time(), job_id))
            if action == 'retry':
                db.execute('UPDATE jobs SET quota_checked=0 WHERE id=?', (job_id,))
    if wakeup is not None:
        wakeup.set()
    return deleted_result if deleted_result is not None else public_job(store.job(job_id, identity))


def _check_retry(db, settings, identity, row):
    limits = quota.limits(db, settings, identity)
    if limits['task'] is not None and row['total'] > limits['task']:
        raise JobError(413, '任务超过此账号的单任务上限，不能恢复。')
    if row['total'] and quota.over_monthly(db, settings, identity, row):
        raise JobError(403, '本月下载流量配额不足，不能恢复。')
    all_jobs = [dict(x) for x in db.execute('SELECT * FROM jobs WHERE deleted=0').fetchall()]
    active = [x for x in all_jobs if x['id'] != row['id'] and occupies_slot(x)]
    # A node retries with its own files and disk; only this server's capacity is checked here.
    local = [x for x in active if not x['node']]
    slots = db.execute('SELECT slots FROM nodes WHERE id=?', (row['node'],)).fetchone() if row['node'] else None
    if (sum(x['user_id'] == identity for x in active) >= settings.active_per_user
            or (not row['node'] and len(local) >= settings.active_global)
            or (slots and sum(x['node'] == row['node'] for x in active) >= slots['slots'])):
        raise JobError(429, '活跃任务达到上限，请稍后重试。')
    reserved = [x for x in all_jobs if x['id'] != row['id'] and not x['node'] and reserves_disk(x)]
    outstanding = sum(max(0, (x['total'] or settings.max_task_bytes)-x['downloaded']) for x in reserved)
    needed = max(0, (row['total'] or settings.max_task_bytes)-row['downloaded'])
    if not row['node'] and shutil.disk_usage(settings.download_dir).free-outstanding < settings.reserve_bytes+needed:
        raise JobError(507, '服务器暂存空间不足，请稍后重试。')
