"""Remote download nodes, as seen from the central service.

A node is another machine with its own Transmission (see node.py). It claims queued
jobs this server has no room for, renews a lease while it holds them, and reports
progress and state changes. Quotas, user actions and job state stay here. A node
receives a held job's source, short-lived Drive access tokens and that job's upload
bookkeeping, never an account's refresh token.
"""
import hashlib
import secrets
import time
import uuid
from fastapi import APIRouter, Header, HTTPException
from pydantic import BaseModel, Field
from .paths import content_name
from .rpc import ServiceError
from . import quota

EVENTS = ('downloading','paused','uploading','uploaded','failed','error','cleaned','lost')
# Drive bookkeeping is only reachable while a node uploads or verifies before cleanup.
DRIVE_STATES = ('uploading','uploaded')
CLEANUP_RETRY_SECONDS = 3600


def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def add(store, name, slots):
    """Register a node; the returned token is shown once and stored only as a hash."""
    token = secrets.token_urlsafe(32)
    with store.connect() as db:
        db.execute('INSERT INTO nodes VALUES(?,?,?,?,?,NULL)', (str(uuid.uuid4()), name, digest(token), slots, time.time()))
    return token


def remove(store, name):
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        row = db.execute('SELECT id FROM nodes WHERE name=?', (name,)).fetchone()
        if not row:
            return False
        # Its jobs return to this server on the next worker tick.
        db.execute('UPDATE jobs SET lease_until=0 WHERE node=?', (row['id'],))
        db.execute('DELETE FROM nodes WHERE id=?', (row['id'],))
    return True


def listing(store):
    with store.connect() as db:
        return [dict(row) for row in db.execute('''SELECT nodes.name, nodes.slots, nodes.seen, COUNT(jobs.id) AS held
                                                   FROM nodes LEFT JOIN jobs ON jobs.node=nodes.id
                                                   GROUP BY nodes.id ORDER BY nodes.created''')]


def authenticate(store, token):
    with store.connect() as db:
        row = db.execute('SELECT * FROM nodes WHERE token=?', (digest(token),)).fetchone()
        if row:
            db.execute('UPDATE nodes SET seen=? WHERE id=?', (time.time(), row['id']))
    return dict(row) if row else None


def available(db, settings):
    """Whether a node has checked in recently enough to take queued jobs."""
    return db.execute('SELECT 1 FROM nodes WHERE seen>?', (time.time()-settings.node_lease_seconds,)).fetchone() is not None


def assign(db, job_id, values, where='', args=()):
    return db.execute('UPDATE jobs SET '+','.join(key+'=?' for key in values)+' WHERE id=?'+where, (*values.values(), job_id, *args)).rowcount


def released(job, message):
    """Field updates that hand a job back to this server when its node lets go of it."""
    # The info hash stays: it identifies the torrent for duplicate checks wherever the job runs next.
    values = dict(node=None, lease_until=None, torrent_id=None, action=None, updated=time.time())
    prior = max(job.get('prior_downloaded') or 0, job['downloaded'])
    if job.get('deleted') or job['state'] in ('uploaded','cancelled') or job['action'] in ('cancel','cleanup'):
        # The node's copy is gone with it, so there is nothing left to clean here.
        state = job['state'] if job['state'] in ('uploaded','cancelled','failed') else 'cancelled'
        values.update(state=state, cleaned=1, cleanup_at=None)
    elif job['state'] == 'failed' and job['action'] != 'retry':
        # Preserve the actual failure reason; clear local progress while retaining quota traffic.
        values.update(downloaded=0, prior_downloaded=prior)
    else:
        # Upload offsets stay in the uploads table; a re-download resumes them after the MD5 check.
        values.update(state='queued', downloaded=0, prior_downloaded=prior, error=message)
    return values


def expire(store, settings):
    """Release jobs whose node stopped renewing its lease."""
    now = time.time()
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        for job in db.execute('SELECT * FROM jobs WHERE node IS NOT NULL AND lease_until<?', (now,)).fetchall():
            row = dict(job)
            updated = assign(db, row['id'], released(row, '下载节点已离线，任务已重新排队。'), ' AND node=? AND lease_until<?', (row['node'], now))
            if updated and row.get('deleted'):
                db.execute('DELETE FROM uploads WHERE job_id=?', (row['id'],))
                db.execute('DELETE FROM folders WHERE job_id=?', (row['id'],))


def payload(store, job):
    files = []
    if job['state'] == 'uploaded':
        with store.connect() as db:
            files = [dict(remoteID=row['remote_id'], size=row['size'], md5=row['md5'], verified=bool(row['verified']))
                     for row in db.execute('SELECT * FROM uploads WHERE job_id=?', (job['id'],))]
    # The source (up to a few MB for .torrent files) is only needed to add the torrent.
    source = store.decrypt(job['source']) if job['state'] == 'adding' else None
    return dict(id=job['id'], kind=job['kind'], source=source, name=job['name'],
                state=job['state'], action=job['action'], total=job['total'], quotaChecked=bool(job['quota_checked']),
                cleanupAt=job['cleanup_at'], deleted=bool(job['deleted']), files=files,
                seedRatioLimit=store.settings.seed_ratio_limit, seedDone=bool(job['seed_done']))


def claim(store, settings, node, free):
    """Give the node the oldest queued job this server cannot start, if it fits."""
    from .worker import occupies_slot, reserves_disk, user_slot, local_capacity
    now = time.time()
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        jobs = [dict(row) for row in db.execute('SELECT * FROM jobs ORDER BY created')]
        active_on_node = [x for x in jobs if x['node'] == node['id'] and occupies_slot(x)]
        if len(active_on_node) >= node['slots']:
            return None
        deleting = {row['user_id'] for row in db.execute('SELECT user_id FROM account_deletions')}
        # `free` already excludes the node's own reserve.
        reserved_on_node = [x for x in jobs if x['node'] == node['id'] and reserves_disk(x)]
        free -= sum(max(0, (x['total'] or settings.max_task_bytes)-x['downloaded']) for x in reserved_on_node)
        held_hashes = {x['torrent_hash'] for x in jobs if x['node'] == node['id'] and x['torrent_hash']}
        for job in jobs:
            if job['state'] != 'queued' or job['action'] or job['node'] or job['deleted'] or job['user_id'] in deleting:
                continue
            # A resumed job waiting for a slot keeps its partial files and torrent on this server.
            if job['torrent_id'] is not None:
                continue
            # Wait for this node to drop an earlier copy of the same torrent before claiming a new one.
            if job['torrent_hash'] and job['torrent_hash'] in held_hashes:
                continue
            # This server starts what it has room for; nodes take the overflow.
            if not user_slot(settings, jobs, job) or local_capacity(settings, jobs, job):
                continue
            if max(0, (job['total'] or settings.max_task_bytes)-job['downloaded']) > free:
                continue
            # The node adds a fresh torrent, with its whole seeding allowance.
            values = dict(node=node['id'], state='adding', lease_until=now+settings.node_lease_seconds, error=None, updated=now,
                          seed_done=0)
            assign(db, job['id'], values)
            return {**job, **values}
    return None


def sync(store, settings, node, job_id, report):
    """Apply a node's report to a held job. Returns the job, or None once released."""
    now = time.time()
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        row = db.execute('SELECT * FROM jobs WHERE id=? AND node=?', (job_id, node['id'])).fetchone()
        if not row:
            raise HTTPException(404, '任务已不由此节点处理。')
        job = dict(row)
        state, action, event = job['state'], job['action'], report.event
        values = dict(lease_until=now+settings.node_lease_seconds, updated=now)
        if report.name and content_name(report.name):
            values['name'] = content_name(report.name)
        if report.torrentHash:
            values['torrent_hash'] = report.torrentHash
        if report.driveFolder:
            values['drive_folder'] = report.driveFolder
        if report.total:
            values['total'] = report.total
        if report.downloaded is not None:
            values['downloaded'] = report.downloaded
        if state == 'uploading':
            values['uploaded'] = db.execute('SELECT COALESCE(SUM(offset),0) AS n FROM uploads WHERE job_id=?', (job_id,)).fetchone()['n']
        # The node's torrent has uploaded its share: it seeds no further and its copy can go.
        seed_done = bool(job['seed_done'] or (report.seeded and settings.seed_ratio_limit > 0))
        if seed_done and not job['seed_done']:
            values['seed_done'] = 1
            if state == 'uploaded' and not job['cleaned']:
                values['cleanup_at'] = now
        if event in ('cleaned','lost'):
            current_job = {**job, **({} if report.downloaded is None else {'downloaded': report.downloaded})}
            values = released(current_job, '下载节点丢失了任务文件，已重新排队。')
        elif event == 'downloading' and (state == 'adding' or (action in ('resume','retry') and state in ('paused','failed'))):
            values.update(state='downloading', action=None, error=None)
        elif event == 'paused' and action == 'pause' and state == 'downloading':
            values.update(state='paused', action=None)
        elif event == 'uploading' and state == 'downloading' and not action:
            values.update(state='uploading', error=None)
        elif event == 'uploaded' and state == 'uploading' and not action:
            values.update(state='uploaded', uploaded=job['total'], completed=now,
                          cleanup_at=now+(0 if seed_done else settings.retention_hours*3600), error=None)
        elif event == 'failed' and state in ('adding','downloading','uploading') and not action:
            values.update(state='failed', error=report.error or '下载节点处理失败，请重试。')
        elif event == 'error':
            values.update(error=report.error, action=None)
            if state == 'uploaded' and not job['cleaned'] and job['cleanup_at'] is not None and job['cleanup_at'] <= now:
                values['cleanup_at'] = now + CLEANUP_RETRY_SECONDS
        merged = {**job, **values}
        if merged['state'] == 'downloading' and merged['action'] != 'cancel' and report.total:
            stop = quota.violation(db, settings, merged, merged['total'], merged['downloaded'])
            if stop:
                values.update(state='failed', error=stop, action=None)
            elif not job['quota_checked']:
                values['quota_checked'] = 1
        assign(db, job_id, values)
        merged = {**job, **values}
        if merged['node'] is None and (merged['deleted'] or (merged['state'] == 'failed' and merged['cleaned'])):
            db.execute('DELETE FROM uploads WHERE job_id=?', (job_id,))
            db.execute('DELETE FROM folders WHERE job_id=?', (job_id,))
    return None if merged['node'] is None else merged


class Claim(BaseModel):
    freeBytes: int = Field(ge=0)


class Report(BaseModel):
    event: str | None = Field(default=None, pattern='^('+'|'.join(EVENTS)+')$')
    error: str | None = Field(default=None, max_length=500)
    name: str | None = Field(default=None, max_length=1024)
    torrentHash: str | None = Field(default=None, pattern='^[0-9a-f]{40}$')
    total: int | None = Field(default=None, ge=0)
    downloaded: int | None = Field(default=None, ge=0)
    downloadRate: int | None = Field(default=None, ge=0)
    uploadRate: int | None = Field(default=None, ge=0)
    driveFolder: str | None = Field(default=None, pattern='^[A-Za-z0-9_-]{1,200}$')
    seeded: bool | None = None


class Root(BaseModel):
    rootID: str = Field(pattern='^[A-Za-z0-9_-]{1,200}$')


class Folder(BaseModel):
    path: str = Field(min_length=1, max_length=4096)
    remoteID: str = Field(pattern='^[A-Za-z0-9_-]{1,200}$')


class Upload(BaseModel):
    path: str = Field(min_length=1, max_length=4096)
    remoteID: str = Field(pattern='^[A-Za-z0-9_-]{1,200}$')
    size: int = Field(ge=0)
    session: str | None = Field(default=None, max_length=4096)
    offset: int | None = Field(default=None, ge=0)
    verified: int | None = Field(default=None, ge=0, le=1)
    md5: str | None = Field(default=None, pattern='^[0-9a-f]{32}$')


def router(store, settings, oauth, rates):
    routes = APIRouter(prefix='/v1/nodes')

    def caller(authorization):
        token = authorization[7:] if authorization and authorization.startswith('Bearer ') else ''
        node = authenticate(store, token) if token else None
        if not node:
            raise HTTPException(401, '节点凭据无效。')
        return node

    def held(job_id, authorization, states=None):
        node = caller(authorization)
        with store.connect() as db:
            row = db.execute('SELECT * FROM jobs WHERE id=? AND node=?', (job_id, node['id'])).fetchone()
        if not row:
            raise HTTPException(404, '任务已不由此节点处理。')
        if states and (row['state'] not in states or row['deleted']):
            raise HTTPException(409, '任务当前状态不允许访问 Drive。')
        return node, dict(row)

    @routes.get('/jobs')
    def jobs(authorization: str | None = Header(default=None)):
        node = caller(authorization)
        with store.connect() as db:
            rows = [dict(row) for row in db.execute('SELECT * FROM jobs WHERE node=? ORDER BY created', (node['id'],))]
        return {'jobs': [payload(store, job) for job in rows]}

    @routes.post('/claim')
    def take(body: Claim, authorization: str | None = Header(default=None)):
        job = claim(store, settings, caller(authorization), body.freeBytes)
        return {'job': payload(store, job) if job else None}

    @routes.post('/jobs/{job_id}/sync')
    def report(job_id: str, body: Report, authorization: str | None = Header(default=None)):
        job = sync(store, settings, caller(authorization), job_id, body)
        if job and job['state'] == 'downloading' and body.downloadRate is not None:
            rates[job_id] = {'download': body.downloadRate}
        elif job and job['state'] == 'uploading' and body.uploadRate is not None:
            rates[job_id] = {'upload': body.uploadRate}
        elif not job or job['state'] not in ('downloading','uploading'):
            rates.pop(job_id, None)
        return {'job': payload(store, job) if job else None}

    @routes.post('/jobs/{job_id}/drive/token')
    def token(job_id: str, authorization: str | None = Header(default=None)):
        _, job = held(job_id, authorization, DRIVE_STATES)
        user = store.user(job['user_id'])
        if not user:
            raise ServiceError('Drive 授权不存在，请重新授权。')
        return {'accessToken': oauth.refresh(store.decrypt(user['refresh']))}

    @routes.get('/jobs/{job_id}/drive/root')
    def root(job_id: str, authorization: str | None = Header(default=None)):
        _, job = held(job_id, authorization, DRIVE_STATES)
        return {'rootID': store.user(job['user_id'])['drive_root']}

    @routes.put('/jobs/{job_id}/drive/root')
    def set_root(job_id: str, body: Root, authorization: str | None = Header(default=None)):
        _, job = held(job_id, authorization, DRIVE_STATES)
        store.set_root(job['user_id'], body.rootID)
        return {'rootID': body.rootID}

    @routes.get('/jobs/{job_id}/drive/folders')
    def folder(job_id: str, path: str, authorization: str | None = Header(default=None)):
        held(job_id, authorization, DRIVE_STATES)
        return {'remoteID': store.folder(job_id, path)}

    @routes.put('/jobs/{job_id}/drive/folders')
    def save_folder(job_id: str, body: Folder, authorization: str | None = Header(default=None)):
        held(job_id, authorization, DRIVE_STATES)
        store.save_folder(job_id, body.path, body.remoteID)
        return {'remoteID': body.remoteID}

    @routes.get('/jobs/{job_id}/drive/uploads')
    def upload(job_id: str, path: str, authorization: str | None = Header(default=None)):
        held(job_id, authorization, DRIVE_STATES)
        entry = store.upload(job_id, path)
        if entry and entry['session']:
            entry['session'] = store.decrypt(entry['session'])
        return {'upload': entry}

    @routes.put('/jobs/{job_id}/drive/uploads')
    def save_upload(job_id: str, body: Upload, authorization: str | None = Header(default=None)):
        held(job_id, authorization, DRIVE_STATES)
        values = body.model_dump(include={'session','offset','verified','md5'}, exclude_none=True)
        store.save_upload(job_id, body.path, body.remoteID, body.size, **values)
        return {'upload': None}

    return routes
