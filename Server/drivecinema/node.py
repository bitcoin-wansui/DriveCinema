"""Download node: runs jobs for the central DriveCinema service on another machine.

    python -m drivecinema.node

Configuration comes from the environment: DRIVECINEMA_CONTROL_URL (the central
service, e.g. https://dc.example.com), DRIVECINEMA_NODE_TOKEN (from
`python -m drivecinema.admin node-add`), DRIVECINEMA_DOWNLOAD_DIR and the local
TRANSMISSION_RPC_* settings.

The node keeps no state of its own. Each tick it asks the central service which jobs
it holds, finds their torrents by download directory, acts on the central state and
pending user action, and reports progress back. Files of jobs it no longer holds are
removed. Drive uploads use access tokens and upload bookkeeping from the central
service, so an interrupted upload resumes wherever the job runs next.
"""
import concurrent.futures
import os
import re
import shutil
import signal
import sys
import threading
import time
import traceback
from dataclasses import dataclass
from pathlib import Path
import httpx
from .google_drive import DriveUploader
from .paths import content_name, validate_paths
from .rpc import ServiceError, TransmissionRPC, seeded, limit_seeding
from .worker import RateMeter, upload_tree


@dataclass(frozen=True)
class NodeSettings:
    control_url: str
    token: str
    download_dir: Path
    rpc_url: str = 'http://127.0.0.1:9091/transmission/rpc'
    rpc_user: str = 'drivecinema'
    rpc_password: str = ''
    reserve_bytes: int = 1024**3
    interval: float = 5

    @classmethod
    def environment(cls):
        url = os.environ['DRIVECINEMA_CONTROL_URL']
        if not url.startswith('https://'):
            raise SystemExit('DRIVECINEMA_CONTROL_URL must use HTTPS; the node token is sent with every request.')
        return cls(
            control_url=url,
            token=os.environ['DRIVECINEMA_NODE_TOKEN'],
            download_dir=Path(os.environ.get('DRIVECINEMA_DOWNLOAD_DIR', '/home/agent/downloads')),
            rpc_url=os.environ.get('TRANSMISSION_RPC_URL', 'http://127.0.0.1:9091/transmission/rpc'),
            rpc_user=os.environ.get('TRANSMISSION_RPC_USER', 'drivecinema'),
            rpc_password=os.environ.get('TRANSMISSION_RPC_PASSWORD', ''),
            reserve_bytes=int(os.environ.get('DISK_RESERVE_BYTES', str(1024**3))),
        )


class Released(Exception):
    """The central service no longer assigns this job to the node."""


class ControlError(ServiceError):
    """Transient or HTTP failure talking to the central control plane."""


class Control:
    def __init__(self, settings, client=None):
        self.base = settings.control_url.rstrip('/')
        self.client = client or httpx.Client(timeout=60, follow_redirects=False)
        self.headers = {'Authorization': 'Bearer '+settings.token}

    def call(self, method, path, **kwargs):
        try:
            response = self.client.request(method, self.base+path, headers=self.headers, **kwargs)
        except httpx.HTTPError:
            raise ControlError('无法连接中心服务。') from None
        if response.status_code == 404 and path.startswith('/v1/nodes/jobs/'):
            raise Released()
        if response.status_code != 200:
            raise ControlError('中心服务请求失败（HTTP %d）。' % response.status_code)
        return response.json()


class Records:
    """The part of Store that DriveUploader uses, kept by the central service for one job.

    DriveUploader's user_id is the job ID here. Upload sessions arrive decrypted over
    the authenticated channel, so decrypt() passes values through."""
    def __init__(self, control, job_id):
        self.control = control
        self.prefix = f'/v1/nodes/jobs/{job_id}/drive'
        self.offsets = {}

    def user(self, _):
        return {'drive_root': self.control.call('GET', self.prefix+'/root')['rootID']}

    def set_root(self, _, root):
        self.control.call('PUT', self.prefix+'/root', json={'rootID': root})

    def folder(self, _, path):
        return self.control.call('GET', self.prefix+'/folders', params={'path': path})['remoteID']

    def save_folder(self, _, path, remote):
        self.control.call('PUT', self.prefix+'/folders', json={'path': path, 'remoteID': remote})

    def upload(self, _, path):
        return self.control.call('GET', self.prefix+'/uploads', params={'path': path})['upload']

    def save_upload(self, _, path, remote, size, **values):
        if 'offset' in values:
            self.offsets[path] = values['offset']
        self.control.call('PUT', self.prefix+'/uploads', json={'path': path, 'remoteID': remote, 'size': size, **values})

    def decrypt(self, value):
        return value


class NodeUploader(DriveUploader):
    def __init__(self, records, control, job_id, client=None):
        super().__init__(records, None, job_id, client=client)
        self.control = control

    def fresh_token(self):
        return self.control.call('POST', f'/v1/nodes/jobs/{self.user_id}/drive/token')['accessToken']


class NodeWorker:
    def __init__(self, settings, control, rpc, uploader_factory=None, stopping=None):
        self.settings, self.control, self.rpc = settings, control, rpc
        self.uploaders = uploader_factory or (lambda records, job_id: NodeUploader(records, control, job_id))
        # One upload at a time, as on the central server.
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
        self.uploads = {}
        self.meters = {}
        self.cancelled = set()
        self.stopping = stopping
        self.listing = []

    def directory(self, job_id):
        if not re.fullmatch(r'[0-9a-f-]{36}', job_id):
            raise ServiceError('任务标识无效。')
        return self.settings.download_dir/job_id

    def torrent(self, path):
        own = [torrent for torrent in self.listing if torrent['downloadDir'] == str(path)]
        if len(own) > 1:
            raise ServiceError('任务目录归属异常，已停止操作。')
        return own[0] if own else None

    def busy(self, job_id=None):
        """Whether an upload is running, for one job or at all."""
        if job_id is None:
            return any(not future.done() for future in self.uploads.values())
        return job_id in self.uploads and not self.uploads[job_id].done()

    def sync(self, job_id, **report):
        return self.control.call('POST', f'/v1/nodes/jobs/{job_id}/sync', json=report)['job']

    def progress(self, torrent):
        report = {'torrentHash': torrent['hashString'], 'name': content_name(torrent.get('name')),
                  'downloadRate': max(0, int(torrent.get('rateDownload') or 0))}
        if torrent.get('metadataPercentComplete', 0) >= 1:
            files = torrent.get('files', [])
            validate_paths(files)
            report.update(total=sum(int(file['length']) for file in files),
                          downloaded=sum(min(int(file.get('bytesCompleted', 0)), int(file['length'])) for file in files))
        return report

    def add(self, job, path):
        path.mkdir(parents=True, exist_ok=True, mode=0o770)
        args = {'download-dir': str(path), 'paused': True, 'filename' if job['kind'] == 'magnet' else 'metainfo': job['source']}
        added = self.rpc.call('torrent-add', args)
        if 'torrent-duplicate' in added:
            raise ServiceError('此种子已在下载节点上，暂不重复添加。')
        item = added.get('torrent-added')
        if not item:
            raise ServiceError('Transmission 没有返回新任务。')
        self.start(job, item['id'])
        torrent = {**item, 'downloadDir': str(path)}
        self.listing.append(torrent)
        return torrent

    def start(self, job, torrent_id):
        """Start a torrent at 1 KiB/s until the central service has checked its real size against quotas."""
        self.rpc.call('torrent-set', {'ids': [torrent_id], 'downloadLimited': True, 'downloadLimit': 1})
        self.rpc.call('torrent-start', {'ids': [torrent_id]})
        # Transmission drops a ratio limit that was already met when a torrent is started, so set it after.
        limit_seeding(self.rpc, torrent_id, job.get('seedRatioLimit') or 0)

    def stop_torrent(self, job_id):
        try:
            torrent = self.torrent(self.directory(job_id))
            if torrent:
                self.rpc.call('torrent-stop', {'ids': [torrent['id']]})
        except ServiceError:
            pass

    def remove(self, torrent, path):
        if torrent:
            self.rpc.call('torrent-remove', {'ids': [torrent['id']], 'delete-local-data': True})
        if path.exists():
            if path.is_symlink() or not path.resolve().is_relative_to(self.settings.download_dir.resolve()):
                raise ServiceError('下载节点目录归属异常，未执行清理。')
            shutil.rmtree(path)

    def verify(self, job):
        files = job['files']
        if not files or not all(file['verified'] for file in files):
            raise ServiceError('尚未验证全部 Drive 文件，不清理下载节点副本。')
        uploader = self.uploaders(Records(self.control, job['id']), job['id'])
        for file in files:
            uploader.verify(file['remoteID'], file['size'], file['md5'])

    def step(self, job):
        job_id, state, action = job['id'], job['state'], job['action']
        path = self.directory(job_id)
        torrent = self.torrent(path)
        due = state == 'uploaded' and job['cleanupAt'] is not None and job['cleanupAt'] <= time.time()
        if job.get('deleted') or state == 'cancelled' or action in ('cancel', 'cleanup') or due:
            if self.busy(job_id):
                # Let the upload observe the cancellation before removing its files.
                self.cancelled.add(job_id)
                self.sync(job_id)
                return
            if state == 'uploaded' and not job.get('deleted'):
                self.verify(job)
            self.remove(torrent, path)
            self.sync(job_id, event='cleaned')
            return
        if state == 'adding':
            torrent = torrent or self.add(job, path)
            self.sync(job_id, event='downloading', **self.progress(torrent))
            return
        if torrent is None:
            if not self.busy(job_id):
                self.sync(job_id, event='lost')
            return
        if action == 'pause' and state == 'downloading':
            self.rpc.call('torrent-stop', {'ids': [torrent['id']]})
            self.sync(job_id, event='paused', **self.progress(torrent))
        elif action in ('resume', 'retry') and state in ('paused', 'failed'):
            self.start(job, torrent['id'])
            self.sync(job_id, event='downloading', **self.progress(torrent))
        elif state == 'downloading':
            self.download(job, torrent)
        elif state == 'uploading':
            had_upload = self.busy(job_id) or job_id in self.uploads
            meter = self.meters.get(job_id)
            current = self.sync(job_id, uploadRate=meter.rate if meter else None)
            if not current or current['state'] != 'uploading' or current['action'] or current.get('deleted'):
                return
            # After a node restart the upload resumes from the central offsets.
            if not had_upload and not self.busy():
                self.start_upload(job_id, torrent)
        elif state == 'uploaded' and not job.get('seedDone') and seeded(torrent, job.get('seedRatioLimit') or 0):
            # Uploaded its share: stop seeding; the central service brings the cleanup forward.
            self.rpc.call('torrent-stop', {'ids': [torrent['id']]})
            self.sync(job_id, seeded=True)
        else:
            # Paused, failed, or seeding after upload: keep the lease.
            self.sync(job_id)

    def download(self, job, torrent):
        job_id, report = job['id'], self.progress(torrent)
        if not job.get('seedDone') and seeded(torrent, job.get('seedRatioLimit') or 0):
            # Past its share while still downloading: the download goes on, its uploads end.
            self.rpc.call('torrent-set', {'ids': [torrent['id']], 'uploadLimited': True, 'uploadLimit': 0})
            report['seeded'] = True
        current = self.sync(job_id, **report)
        if current is None or current['state'] != 'downloading':
            if current and current['state'] == 'failed':
                self.rpc.call('torrent-stop', {'ids': [torrent['id']]})
            return
        if not current['quotaChecked']:
            return
        self.rpc.call('torrent-set', {'ids': [torrent['id']], 'downloadLimited': False})
        if shutil.disk_usage(self.settings.download_dir).free < self.settings.reserve_bytes:
            raise ServiceError('下载节点剩余空间不足，已暂停。')
        if torrent.get('error', 0):
            raise ServiceError('Transmission 报告下载错误，请检查后重试。')
        files = torrent.get('files', [])
        complete = torrent.get('leftUntilDone', 1) == 0 and all(int(file.get('bytesCompleted', 0)) == int(file['length']) for file in files)
        if complete and not self.busy():
            current = self.sync(job_id, event='uploading')
            if current and current['state'] == 'uploading':
                self.start_upload(job_id, torrent)

    def start_upload(self, job_id, torrent):
        self.cancelled.discard(job_id)
        self.meters[job_id] = RateMeter()
        self.uploads[job_id] = self.pool.submit(self.upload, job_id, torrent)

    def upload(self, job_id, torrent):
        def cancelled():
            return job_id in self.cancelled or (self.stopping is not None and self.stopping.is_set())
        records = Records(self.control, job_id)
        meter = self.meters[job_id]
        try:
            uploader = self.uploaders(records, job_id)
            done = upload_tree(uploader, job_id, self.directory(job_id), torrent,
                               lambda: meter.update(sum(records.offsets.values())), cancelled,
                               lambda root: self.sync(job_id, driveFolder=root))
            if done and not cancelled():
                self.sync(job_id, event='uploaded')
        except (Released, ControlError):
            pass
        except Exception as error:
            if not cancelled():
                message = str(error) if isinstance(error, ServiceError) else '上传进程遇到错误，已保留文件与断点，可重试。'
                self.report(job_id, 'failed', message)
        finally:
            self.meters.pop(job_id, None)

    def report(self, job_id, event, message):
        try:
            self.sync(job_id, event=event, error=message)
        except (ServiceError, Released):
            pass

    def prune(self, held):
        """Remove torrents and directories of jobs this node no longer holds."""
        for job_id, future in list(self.uploads.items()):
            if job_id not in held:
                self.cancelled.add(job_id)
            if future.done():
                del self.uploads[job_id]
        root = self.settings.download_dir.resolve()
        for torrent in self.listing:
            path = Path(torrent['downloadDir'])
            if path.parent.resolve() == root and path.name not in held and not self.busy(path.name):
                self.rpc.call('torrent-remove', {'ids': [torrent['id']], 'delete-local-data': True})
        for path in self.settings.download_dir.iterdir():
            if path.name not in held and path.is_dir() and not path.is_symlink() and not self.busy(path.name):
                shutil.rmtree(path)

    def run(self, job):
        try:
            self.step(job)
        except Released:
            # The next tick's prune removes its files.
            self.cancelled.add(job['id'])
        except ControlError as error:
            print(error, file=sys.stderr, flush=True)
        except Exception as error:
            message = str(error) if isinstance(error, ServiceError) else '下载节点处理任务时出错，进度已保留，请重试。'
            if not isinstance(error, ServiceError):
                traceback.print_exc()
            if job['state'] in ('adding', 'downloading'):
                self.stop_torrent(job['id'])
            self.report(job['id'], 'failed' if job['state'] in ('adding', 'downloading') else 'error', message)

    @staticmethod
    def _job_priority(job):
        if job.get('deleted') or job['state'] == 'cancelled' or job['action'] in ('cancel', 'pause', 'cleanup'):
            return 0
        if job['action'] in ('resume', 'retry'):
            return 1
        return 2

    def tick(self):
        held = self.control.call('GET', '/v1/nodes/jobs')['jobs']
        self.listing = self.rpc.torrents()
        self.prune({job['id'] for job in held})
        self.listing = self.rpc.torrents()
        for job in sorted(held, key=self._job_priority):
            self.run(job)
        free = max(0, shutil.disk_usage(self.settings.download_dir).free-self.settings.reserve_bytes)
        claimed = self.control.call('POST', '/v1/nodes/claim', json={'freeBytes': free})['job']
        if claimed:
            self.run(claimed)


def main():
    settings = NodeSettings.environment()
    settings.download_dir.mkdir(parents=True, exist_ok=True)
    stopping = threading.Event()
    for number in (signal.SIGTERM, signal.SIGINT):
        signal.signal(number, lambda *_: stopping.set())
    worker = NodeWorker(settings, Control(settings), TransmissionRPC(settings), stopping=stopping)
    while not stopping.is_set():
        try:
            worker.tick()
        except ServiceError as error:
            print(error, file=sys.stderr, flush=True)
        except Exception:
            traceback.print_exc()
        stopping.wait(settings.interval)
    worker.pool.shutdown(wait=True, cancel_futures=True)


if __name__ == '__main__':
    main()
