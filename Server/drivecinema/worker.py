import concurrent.futures
import shutil
import time
from .google_drive import DriveUploader
from .paths import job_directory, upload_plan, disk_file, validate_paths, content_name, source_name
from .rpc import ServiceError, TransmissionRPC, SEED_FIELDS, seeded, limit_seeding
from . import nodes, quota

# States that occupy an active slot; queued jobs wait for one. A paused job keeps its
# files but gives up its slot, and on resume either starts again or rejoins the queue.
RUNNING = ('adding','downloading','uploading')
CLEANUP_RETRY_SECONDS = 3600


def occupies_slot(job):
    """Whether a job currently holds or is pending an active slot."""
    if job['deleted'] or job['action'] in ('pause', 'cancel'):
        return False
    return job['state'] in RUNNING or job['action'] in ('resume', 'retry')


def reserves_disk(job):
    """Whether a job still expects to write remaining bytes to its host's disk."""
    if job['deleted'] or job['action'] == 'cancel':
        return False
    if job['state'] in RUNNING or job['state'] == 'paused':
        return True
    if job['state'] == 'queued' and job['torrent_id'] is not None:
        return True
    return job['action'] in ('resume', 'retry')


def user_slot(settings, jobs, job):
    """Whether the job's account may run another task, on this server or a node."""
    return sum(x['id'] != job['id'] and x['user_id'] == job['user_id'] and occupies_slot(x) for x in jobs) < settings.active_per_user


def local_capacity(settings, jobs, job):
    """Whether this server has a slot and disk space for the job; nodes hold their own."""
    running = [x for x in jobs if x['id'] != job['id'] and not x['node'] and occupies_slot(x)]
    if len(running) >= settings.active_global:
        return False
    reserved = [x for x in jobs if x['id'] != job['id'] and not x['node'] and reserves_disk(x)]
    outstanding = sum(max(0,(x['total'] or settings.max_task_bytes)-x['downloaded']) for x in reserved)
    needed = max(0,(job['total'] or settings.max_task_bytes)-job['downloaded'])
    return shutil.disk_usage(settings.download_dir).free-outstanding >= settings.reserve_bytes+needed


class RateMeter:
    """Smoothed bytes per second of a growing byte counter."""
    def __init__(self):
        self.sample = None
        self.rate = None

    def update(self, value):
        now = time.monotonic()
        if self.sample and now > self.sample[0] and value >= self.sample[1]:
            current = (value-self.sample[1])/(now-self.sample[0])
            self.rate = int(current if self.rate is None else self.rate*0.6+current*0.4)
        self.sample = (now,value)
        return self.rate


def upload_tree(uploader, job_id, path, torrent, progress, cancelled, created):
    """Upload a finished torrent under one Drive folder. Returns False when cancelled."""
    root_name,relatives,is_series = upload_plan(torrent['name'],torrent['files'])
    root = uploader.folder(job_id,'/',root_name,uploader.root(),series=is_series)
    created(root)
    for info,relative in zip(torrent['files'],relatives):
        if cancelled():
            return False
        local = disk_file(path,info['name'])
        if not local.is_file() or local.stat().st_size != int(info['length']):
            raise ServiceError('下载文件不完整，保留本机进度，等待重试。')
        parent = root
        for index,part in enumerate(relative.parts[:-1]):
            key = '/'.join(relative.parts[:index+1])
            parent = uploader.folder(job_id,key,part,parent)
        uploader.upload_file(job_id,str(relative),local,parent,progress,cancelled)
    return True


class Worker:
    def __init__(self, store, rpc, oauth, uploader_factory=None, stopping=None, rates=None):
        self.store,self.rpc,self.oauth = store,rpc,oauth
        # In-memory bytes/second per job; shared with the API and not persisted.
        self.rates = {} if rates is None else rates
        self.settings = store.settings
        self.uploaders = uploader_factory or (lambda user: DriveUploader(store,oauth,user))
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
        self.upload_job = None
        self.upload_id = None
        self.stopping = stopping
        # Upload totals of all torrents, read at most once per tick for the jobs still seeding.
        self.seed_stats = None

    def start(self, torrent_id):
        """Start a torrent, slowly until its size has passed the quota check."""
        self.rpc.call('torrent-set',{'ids':[torrent_id],'downloadLimited':True,'downloadLimit':1})
        self.rpc.call('torrent-start',{'ids':[torrent_id]})
        # Transmission drops a ratio limit that was already met when a torrent is started, so set it after.
        limit_seeding(self.rpc,torrent_id,self.settings.seed_ratio_limit)

    def end_seeding(self, job, torrent, complete):
        """The torrent has uploaded its share: stop it, or while it still downloads, only its uploads."""
        if complete:
            if torrent.get('status') != 0:
                self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
        elif not job['seed_done']:
            self.rpc.call('torrent-set',{'ids':[torrent['id']],'uploadLimited':True,'uploadLimit':0})
        if not job['seed_done']:
            self.store.update_job(job['id'],seed_done=1)

    def finish_seeding(self, job):
        """Stop an uploaded job's torrent once it has uploaded its share, and bring its cleanup forward."""
        try:
            if self.seed_stats is None:
                self.seed_stats = {}
                rows = self.rpc.call('torrent-get',{'fields':SEED_FIELDS}).get('torrents',[])
                # By hash and directory: Transmission renumbers torrents when it restarts.
                self.seed_stats = {(row['hashString'],row['downloadDir']):row for row in rows}
            row = self.seed_stats.get((job['torrent_hash'],str(job_directory(self.settings,job))))
            if not row or not seeded(row,self.settings.seed_ratio_limit):
                return
            self.rpc.call('torrent-stop',{'ids':[row['id']]})
        except ServiceError:
            # Transmission holds the limit itself; an unreachable RPC is no reason to flag a finished job.
            return
        # Cleanup follows on the next tick, with its usual Drive check and retry delay.
        self.store.update_job(job['id'],seed_done=1,cleanup_at=time.time())

    def _clean_same_user_failed(self, job, duplicate_id=None):
        """Remove a same-user uncleaned failed job's local torrent so re-adding succeeds."""
        removed = False
        for stale in self.store.jobs(job['user_id']):
            if (stale['id'] == job['id'] or stale['node'] or stale['deleted']
                    or stale['state'] != 'failed' or stale['cleaned'] or stale['action']):
                continue
            matches_hash = bool(job['torrent_hash'] and stale['torrent_hash'] == job['torrent_hash'])
            matches_dup = duplicate_id is not None and stale['torrent_id'] == duplicate_id
            if not (matches_hash or matches_dup):
                continue
            self.remove_local(stale, clear_error=False, clear_torrent_id=True)
            with self.store.connect() as db:
                db.execute('DELETE FROM uploads WHERE job_id=?', (stale['id'],))
                db.execute('DELETE FROM folders WHERE job_id=?', (stale['id'],))
            removed = True
        return removed

    def add(self, job):
        if not self.store.transition(job['id'],('queued','adding'),state='adding'):
            return
        path = job_directory(self.settings,job)
        path.mkdir(parents=True,exist_ok=True,mode=0o770)
        # Recover a successful RPC add if the worker died before committing its ID.
        own = [torrent for torrent in self.rpc.torrents() if torrent['downloadDir'] == str(path)]
        if len(own) > 1:
            raise ServiceError('任务目录归属异常，已停止添加。')
        if own:
            torrent = own[0]
        else:
            self._clean_same_user_failed(job)
            source = self.store.decrypt(job['source'])
            args = {'download-dir':str(path),'paused':True,
                    'filename' if job['kind']=='magnet' else 'metainfo':source}
            added = self.rpc.call('torrent-add',args)
            if 'torrent-duplicate' in added:
                dup_id = (added['torrent-duplicate'] or {}).get('id')
                if dup_id is not None and self._clean_same_user_failed(job, duplicate_id=dup_id):
                    added = self.rpc.call('torrent-add',args)
            if 'torrent-duplicate' in added:
                raise ServiceError('此种子已在服务器下载或做种，暂不重复添加；不会接管其他用户的任务。')
            item = added.get('torrent-added')
            if not item:
                raise ServiceError('Transmission 没有返回新任务。')
            torrent = {**item,'downloadDir':str(path)}
        name = content_name(torrent.get('name')) or source_name(job['kind'], self.store.decrypt(job['source']))
        self.store.update_job(job['id'],torrent_id=torrent['id'],torrent_hash=torrent['hashString'],name=name,
                              download_progress_at=time.time(),seed_done=0)
        if not self.store.transition(job['id'],('adding',),state='downloading',error=None):
            return
        # Bound initial magnet transfer (1 KiB/s) while metadata and quotas are being checked.
        self.start(torrent['id'])

    def check_download_progress(self, job, torrent, downloaded):
        """Only received file bytes reset the timer; peer/upload activity does not."""
        if job['state'] != 'downloading' or self.settings.download_stall_seconds <= 0:
            return
        now = time.time()
        since = job['download_progress_at']
        # Verification can temporarily reduce completed bytes. Give it a fresh window.
        if since is None or downloaded != job['downloaded'] or torrent.get('status') in (1,2):
            self.store.update_job(job['id'],download_progress_at=now)
        elif now-since >= self.settings.download_stall_seconds:
            self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
            self.rates.pop(job['id'],None)
            raise ServiceError('下载长时间没有进展（可能缺少可用分块或无法获取元数据），已停止并释放并发名额；文件与进度已保留，可重试。')

    def poll(self, job):
        path = job_directory(self.settings,job)
        torrent = self.rpc.owned(job,path)
        if not torrent:
            raise ServiceError('Transmission 任务已不存在，请重新添加。')
        name = content_name(torrent.get('name')) or content_name(job['name'])
        if not name:
            name = source_name(job['kind'], self.store.decrypt(job['source']))
        if name != job['name']:
            self.store.update_job(job['id'], name=name)
        if torrent.get('metadataPercentComplete',0) < 1:
            self.check_download_progress(job,torrent,job['downloaded'])
            return
        files = torrent.get('files',[])
        try:
            validate_paths(files)
        except ServiceError:
            if job['state'] in ('adding','downloading'):
                self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
            raise
        total = sum(int(file['length']) for file in files)
        downloaded = sum(min(int(file.get('bytesCompleted',0)),int(file['length'])) for file in files)
        self.store.update_job(job['id'],total=total,downloaded=downloaded)
        self.rates[job['id']] = {'download':max(0,int(torrent.get('rateDownload') or 0))}
        with self.store.connect() as db:
            stop = quota.violation(db,self.settings,job,total,downloaded)
        if stop:
            self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
            raise ServiceError(stop)
        free = shutil.disk_usage(self.settings.download_dir).free
        if not job['quota_checked']:
            # Unknown sizes were reserved at the default task size; reserve the real remainder now.
            reserved = [x for x in self.store.jobs() if x['id']!=job['id'] and not x['node'] and reserves_disk(x)]
            free -= sum(max(0,(x['total'] or self.settings.max_task_bytes)-x['downloaded']) for x in reserved)+total-downloaded
        if free < self.settings.reserve_bytes:
            self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
            raise ServiceError('服务器剩余空间不足，已暂停。')
        if torrent.get('error',0):
            if job['state'] in ('adding','downloading'):
                self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
            raise ServiceError('Transmission 报告下载错误，请检查后重试。')
        if not job['quota_checked']:
            self.store.update_job(job['id'],quota_checked=1)
        self.rpc.call('torrent-set',{'ids':[torrent['id']],'downloadLimited':False})
        if job['state']=='paused':
            return
        complete = torrent.get('leftUntilDone',1)==0 and all(int(file.get('bytesCompleted',0))==int(file['length']) for file in files)
        if job['seed_done'] or seeded(torrent,self.settings.seed_ratio_limit):
            self.end_seeding(job,torrent,complete)
        if not complete:
            self.check_download_progress(job,torrent,downloaded)
        if complete:
            if self.upload_job is None or self.upload_job.done():
                if self.store.transition(job['id'],('downloading','uploading'),state='uploading',error=None):
                    self.upload_job = self.pool.submit(self.upload,job['id'],torrent)
                    self.upload_id = job['id']

    def upload(self, job_id, torrent):
        job = self.store.job(job_id)
        try:
            uploader = self.uploaders(job['user_id'])
            path = job_directory(self.settings,job)
            def cancelled():
                row = self.store.job(job_id)
                return row['state'] in ('cancelled','cleaned') or row['action']=='cancel' or (self.stopping is not None and self.stopping.is_set())
            meter = RateMeter()
            def progress():
                with self.store.connect() as db:
                    value = db.execute('SELECT COALESCE(SUM(offset),0) AS n FROM uploads WHERE job_id=?',(job_id,)).fetchone()['n']
                self.store.update_job(job_id,uploaded=value)
                if (rate := meter.update(value)) is not None:
                    self.rates[job_id] = {'upload':rate}
            done = upload_tree(uploader,job_id,path,torrent,progress,cancelled,
                               lambda root: self.store.update_job(job_id,drive_folder=root))
            self.rates.pop(job_id,None)
            if done and not cancelled():
                now = time.time()
                # A torrent that already uploaded its share has nothing left to seed for.
                keep = 0 if self.store.job(job_id)['seed_done'] else self.settings.retention_hours*3600
                self.store.transition(job_id,('uploading',),state='uploaded',uploaded=sum(x['length'] for x in torrent['files']),
                                      completed=now,cleanup_at=now+keep,error=None)
        except ServiceError as error:
            self.rates.pop(job_id,None)
            if self.stopping is not None and self.stopping.is_set():
                return
            if self.store.job(job_id)['state'] not in ('cancelled','cleaned'):
                self.store.transition(job_id,('uploading',),state='failed',error=str(error))
        except Exception:
            self.rates.pop(job_id,None)
            self.store.transition(job_id,('uploading',),state='failed',error='上传进程遇到错误，已保留文件与断点，可重试。')

    def cleanup(self, job):
        if job['state'] == 'uploaded':
            uploader = self.uploaders(job['user_id'])
            with self.store.connect() as db:
                files = db.execute('SELECT * FROM uploads WHERE job_id=?',(job['id'],)).fetchall()
            if not files or any(not file['verified'] for file in files):
                raise ServiceError('尚未验证全部 Drive 文件，不清理服务器副本。')
            for file in files:
                uploader.verify(file['remote_id'],file['size'],file['md5'])
        elif job['state'] != 'cancelled':
            raise ServiceError('上传未完成，不能清理服务器副本。')
        self.remove_local(job)

    def remove_local(self, job, *, clear_error=True, clear_torrent_id=False):
        path = job_directory(self.settings,job)
        torrent = self.rpc.owned(job,path)
        if torrent:
            self.rpc.call('torrent-remove',{'ids':[torrent['id']],'delete-local-data':True})
        if path.exists():
            if path.is_symlink() or not path.resolve().is_relative_to(self.settings.download_dir.resolve()):
                raise ServiceError('服务器目录归属异常，未执行清理。')
            shutil.rmtree(path)
        values = {'cleaned': 1, 'cleanup_at': None}
        if clear_error:
            values['error'] = None
        if clear_torrent_id:
            values['torrent_id'] = None
        self.store.update_job(job['id'], **values)

    def purge(self, job):
        """Remove a deleted job's server copy; its Drive files stay."""
        if self.upload_id == job['id'] and self.upload_job is not None and not self.upload_job.done():
            return  # The upload sees the cancelled state and stops first.
        self.rates.pop(job['id'],None)
        self.remove_local(job)
        with self.store.connect() as db:
            db.execute('DELETE FROM uploads WHERE job_id=?',(job['id'],))
            db.execute('DELETE FROM folders WHERE job_id=?',(job['id'],))

    def action(self, job):
        action = job['action']
        if action=='cleanup':
            self.cleanup(job)
        elif action=='cancel':
            self.store.update_job(job['id'],state='cancelled')
            torrent = self.rpc.owned(job,job_directory(self.settings,job))
            if torrent:
                self.rpc.call('torrent-remove',{'ids':[torrent['id']],'delete-local-data':False})
        elif action in ('pause','resume'):
            torrent = self.rpc.owned(job,job_directory(self.settings,job))
            if not torrent:
                raise ServiceError('Transmission 任务不存在。')
            if action=='resume' and not self.can_start(job):
                # No free slot: wait in the queue; add() picks the stopped torrent up again.
                self.store.update_job(job['id'],state='queued',error=None,action=None)
                return
            if action=='resume':
                self.start(torrent['id'])
            else:
                self.rpc.call('torrent-stop',{'ids':[torrent['id']]})
            self.store.update_job(job['id'],state='paused' if action=='pause' else 'downloading',error=None,
                                  download_progress_at=time.time())
        elif action=='retry':
            torrent = self.rpc.owned(job,job_directory(self.settings,job))
            self.store.update_job(job['id'],state='downloading' if torrent else 'queued',error=None,
                                  download_progress_at=time.time(),**({} if torrent else {'torrent_id':None}))
            if torrent:
                self.start(torrent['id'])
        self.store.update_job(job['id'],action=None)

    def can_start(self, job):
        jobs = self.store.jobs()
        return user_slot(self.settings,jobs,job) and local_capacity(self.settings,jobs,job)

    @staticmethod
    def _tick_priority(job):
        if (job['deleted'] and not job['cleaned']) or job['action'] in ('cancel','pause','cleanup'):
            return 0
        if job['action']:
            return 1
        return 2

    def tick(self):
        from .deletion import process_deletions
        nodes.expire(self.store,self.settings)
        self.seed_stats = None
        deleting = process_deletions(self)
        # Slot-freeing deletions/cancels/pauses/cleanups first, then resumes/retries,
        # then oldest first so queued jobs start in the order added.
        jobs = sorted(reversed(self.store.jobs()),key=self._tick_priority)
        for job in jobs:
            # A node runs the jobs it holds and reports through the node API.
            if job["user_id"] in deleting or job['node']:
                continue
            try:
                if job['deleted']:
                    if not job['cleaned']:
                        self.purge(job)
                    continue
                if job['action']:
                    self.action(job)
                    continue
                if job['state']=='adding' or (job['state']=='queued' and self.can_start(job)):
                    self.add(job)
                elif job['state'] in ('downloading','uploading','paused'):
                    if job['state']=='uploading':
                        # An upload state without a live worker is recoverable after process restart,
                        # but re-read fresh state so a just-finished upload is not polled or overwritten.
                        if self.upload_job is not None and not self.upload_job.done():
                            continue
                        fresh = self.store.job(job['id'])
                        if not fresh or fresh['deleted'] or fresh['node'] or fresh['action'] or fresh['state']!='uploading':
                            continue
                        self.poll(fresh)
                    else:
                        self.poll(job)
                elif job['state']=='uploaded' and not job['cleaned'] and job['cleanup_at'] is not None:
                    if job['cleanup_at'] <= time.time():
                        self.cleanup(job)
                    elif not job['seed_done'] and self.settings.seed_ratio_limit > 0:
                        self.finish_seeding(job)
            except ServiceError as error:
                fresh = self.store.job(job['id'])
                if not fresh:
                    continue
                failed = fresh['state'] not in ('uploaded','paused','cancelled','failed') and not fresh['deleted']
                extra = {'state':'failed'} if failed else {}
                if fresh['state']=='uploaded' and not fresh['cleaned'] and fresh['cleanup_at'] is not None and fresh['cleanup_at'] <= time.time():
                    extra['cleanup_at'] = time.time() + CLEANUP_RETRY_SECONDS
                self.store.update_job(job['id'],action=None,error=str(error),**extra)
            except Exception:
                fresh = self.store.job(job['id'])
                if not fresh:
                    continue
                extra = {}
                if fresh['state']=='uploaded' and not fresh['cleaned'] and fresh['cleanup_at'] is not None and fresh['cleanup_at'] <= time.time():
                    extra['cleanup_at'] = time.time() + CLEANUP_RETRY_SECONDS
                self.store.update_job(job['id'],action=None,error='服务器暂时无法处理任务，进度已保留，请重试。',**extra)

