import base64
import hashlib
import json
import shutil
import time
import uuid
from pathlib import Path
from types import SimpleNamespace
import httpx
import pytest
from cryptography.fernet import Fernet
from fastapi.testclient import TestClient
from drivecinema.api import create_app
from drivecinema.settings import Settings
from drivecinema.store import Store
from drivecinema.rpc import TransmissionRPC, ServiceError
from drivecinema.paths import folder_plan, upload_plan, torrent_hash, disk_file, job_directory, validate_source
from drivecinema.google_drive import GoogleOAuth, DriveUploader
from drivecinema.worker import Worker
from drivecinema import quota

MAGNET = 'magnet:?xt=urn:btih:'+'a'*40

def magnet(n):
    """A distinct magnet per job; the API rejects a second active job for the same torrent."""
    return 'magnet:?xt=urn:btih:%040x' % n

@pytest.fixture
def settings(tmp_path):
    downloads = tmp_path/'downloads'; downloads.mkdir()
    return Settings(data_dir=tmp_path/'state',download_dir=downloads,encryption_key=Fernet.generate_key().decode(),
                    max_task_bytes=1024**2,reserve_bytes=0,retention_hours=24)

class FakeOAuth:
    web = {'client_id':'fixture.apps.googleusercontent.com'}
    def exchange(self,code):
        return code,'private-refresh-'+code,'access-'+code,code+'@example.com'
    def refresh(self,refresh):
        return 'refreshed'

class FakeUploader:
    def __init__(self,store,user,**kwargs):
        self.store,self.user = store,user
    def root(self):
        value = 'root-'+self.user
        self.store.set_root(self.user,value)
        return value
    def folder(self,job,path,name,parent,series=False):
        self.store.save_folder(job,path,'folder-'+name)
        return 'folder-'+name
    def upload_file(self,job,relative,path,parent,progress,cancelled):
        assert not cancelled()
        checksum = hashlib.md5(path.read_bytes()).hexdigest()
        self.store.save_upload(job,relative,'file-'+relative,path.stat().st_size,md5=checksum,offset=path.stat().st_size,verified=1)
        progress()
    def verify(self,remote,size,checksum):
        assert size>=0 and len(checksum)==32

class FakeRPC:
    def __init__(self): self.rows=[]; self.calls=[]
    def torrents(self,ids=None): return [dict(row) for row in self.rows if ids is None or row['id'] in ids]
    def owned(self,job,path):
        rows = self.torrents([job['torrent_id']])
        if not rows: return None
        row=rows[0]
        if row['downloadDir'] != str(path) or row['hashString'] != job['torrent_hash']: raise ServiceError('ownership')
        return row
    def call(self,method,args=None):
        self.calls.append((method,args))
        if method=='torrent-add':
            self.rows=[dict(id=7,name='OriginalFolder',hashString='a'*40,downloadDir=args['download-dir'],
                            metadataPercentComplete=1,leftUntilDone=0,error=0,
                            files=[dict(name='OriginalFolder/movie.mkv',length=5,bytesCompleted=5)])]
            return {'torrent-added':{'id':7,'name':'OriginalFolder','hashString':'a'*40}}
        if method=='torrent-remove': self.rows=[]
        if method=='torrent-get': return {'torrents':[dict(row) for row in self.rows]}
        return {}

@pytest.fixture
def service(settings):
    store=Store(settings); rpc=FakeRPC(); oauth=FakeOAuth()
    factory=lambda user,token=None: FakeUploader(store,user)
    app=create_app(settings,store,rpc,oauth,factory)
    client=TestClient(app)
    def login(identity):
        result=client.post('/v1/auth/google',headers={'X-Requested-With':'DriveCinema'},json={'serverAuthCode':identity})
        assert result.status_code==200
        return {'Authorization':'Bearer '+result.json()['sessionToken']}
    return SimpleNamespace(client=client,store=store,rpc=rpc,oauth=oauth,factory=factory,login=login,settings=settings)

def test_authentication_sessions_and_sources_are_not_stored_in_plaintext(service):
    headers=service.login('alpha')
    assert service.client.get('/v1/jobs',headers=headers).status_code==200
    assert service.client.get('/v1/jobs').status_code==401
    assert service.client.get('/v1/jobs',headers={'Authorization':'Bearer wrong'}).status_code==401
    raw=service.store.path.read_bytes()
    assert b'private-refresh-alpha' not in raw
    assert headers['Authorization'].encode() not in raw
    assert service.client.post('/v1/auth/google',json={'serverAuthCode':'alpha'}).status_code==400

def test_users_cannot_list_or_control_other_users_jobs(service):
    alpha=service.login('alpha'); beta=service.login('beta')
    result=service.client.post('/v1/jobs',headers=alpha,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET})
    job=result.json()
    assert result.status_code==201
    assert service.client.get('/v1/jobs',headers=beta).json()['jobs']==[]
    response=service.client.post('/v1/jobs/'+job['id']+'/actions',headers=beta,json={'action':'cancel'})
    assert response.status_code==404
    assert service.store.job(job['id'])['state']=='queued'
    assert MAGNET.encode() not in service.store.path.read_bytes()

def test_add_retries_are_idempotent_and_quotas_are_enforced(service,monkeypatch):
    headers=service.login('alpha')
    body={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}
    first=service.client.post('/v1/jobs',headers=headers,json=body)
    again=service.client.post('/v1/jobs',headers=headers,json=body)
    assert first.json()['id']==again.json()['id']
    changed={**body,'source':MAGNET+'&dn=changed'}
    assert service.client.post('/v1/jobs',headers=headers,json=changed).status_code==409
    new={**body,'clientRequestID':str(uuid.uuid4())}
    # The same torrent is not queued twice under another request ID.
    assert service.client.post('/v1/jobs',headers=headers,json=new).status_code==409
    new={**new,'source':magnet(1)}
    assert service.client.post('/v1/jobs',headers=headers,json=new).status_code==201
    # Beyond the active limit, new jobs queue instead of being rejected.
    assert service.client.post('/v1/jobs',headers=headers,json={**new,'clientRequestID':str(uuid.uuid4()),'source':magnet(2)}).json()['state']=='queued'
    beta=service.login('beta')
    monkeypatch.setattr(shutil,'disk_usage',lambda path: SimpleNamespace(free=1))
    assert service.client.post('/v1/jobs',headers=beta,json={**new,'clientRequestID':str(uuid.uuid4())}).status_code==507

def test_a_request_id_queues_again_once_its_task_was_deleted_or_cancelled(service):
    """The app derives request IDs from the episode and torrent, so the same request comes back."""
    headers=service.login('alpha')
    body={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}
    first=service.client.post('/v1/jobs',headers=headers,json=body).json()
    assert service.client.post('/v1/jobs/'+first['id']+'/actions',headers=headers,json={'action':'delete'}).status_code==200
    second=service.client.post('/v1/jobs',headers=headers,json=body)
    assert second.status_code==201 and second.json()['id']!=first['id'] and second.json()['state']=='queued'
    assert [job['id'] for job in service.client.get('/v1/jobs',headers=headers).json()['jobs']]==[second.json()['id']]
    # A cancel still being carried out keeps answering; once cancelled, the request queues anew.
    assert service.client.post('/v1/jobs/'+second.json()['id']+'/actions',headers=headers,json={'action':'cancel'}).status_code==200
    assert service.client.post('/v1/jobs',headers=headers,json=body).json()['id']==second.json()['id']
    Worker(service.store,service.rpc,service.oauth,service.factory).tick()
    assert service.store.job(second.json()['id'])['state']=='cancelled'
    third=service.client.post('/v1/jobs',headers=headers,json=body).json()
    assert third['id'] not in (first['id'],second.json()['id']) and third['state']=='queued'
    # A failed task stays the answer, so the app can retry that one instead of adding a twin.
    service.store.update_job(third['id'],state='failed',error='x')
    assert service.client.post('/v1/jobs',headers=headers,json=body).json()['id']==third['id']

def test_jobs_beyond_active_limit_wait_in_queue(settings):
    import dataclasses
    store=Store(dataclasses.replace(settings,active_per_user=1,queued_per_user=3)); rpc=FakeRPC(); oauth=FakeOAuth()
    factory=lambda user,token=None: FakeUploader(store,user)
    client=TestClient(create_app(store.settings,store,rpc,oauth,factory))
    token=client.post('/v1/auth/google',headers={'X-Requested-With':'DriveCinema'},json={'serverAuthCode':'alpha'}).json()['sessionToken']
    headers={'Authorization':'Bearer '+token}
    ids=[client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(n)}).json()['id'] for n in range(3)]
    assert client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(3)}).status_code==429
    rpc.rows=[]
    worker=Worker(store,rpc,oauth,factory)
    rpc.call=lambda method,args=None,original=rpc.call: (original(method,args), rpc.rows[0].update(leftUntilDone=5)) [0] if method=='torrent-add' else original(method,args)
    worker.tick()
    assert [store.job(x)['state'] for x in ids]==['downloading','queued','queued']
    assert client.post('/v1/jobs/'+ids[0]+'/actions',headers=headers,json={'action':'cancel'}).status_code==200
    worker.tick()
    assert [store.job(x)['state'] for x in ids]==['cancelled','downloading','queued']
    worker.pool.shutdown()


def test_stalled_downloads_release_slots_and_preserve_files_across_restart(service):
    headers = service.login('alpha')
    ids = [service.client.post('/v1/jobs',headers=headers,json={
        'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(n)}).json()['id'] for n in range(4)]
    old = time.time()-service.settings.download_stall_seconds-10
    paths = []
    for index,job_id in enumerate(ids[:2]):
        service.store.update_job(job_id,state='downloading',torrent_id=index+1,torrent_hash='a'*40,
                                 total=5,downloaded=3,quota_checked=1,download_progress_at=old)
        path = job_directory(service.settings,service.store.job(job_id))
        path.mkdir(parents=True); (path/'partial').write_bytes(b'abc'); paths.append(path)
        service.rpc.rows.append(dict(id=index+1,name='partial',hashString='a'*40,downloadDir=str(path),
            metadataPercentComplete=1,leftUntilDone=2,error=0,status=4,rateDownload=0,
            # Transmission can report activity while only uploading to peers.
            activityDate=time.time(),isStalled=False,files=[dict(name='partial',length=5,bytesCompleted=3)]))
    worker = Worker(Store(service.settings),service.rpc,service.oauth,service.factory)
    try:
        worker.tick()
        assert [service.store.job(x)['state'] for x in ids] == ['failed','failed','downloading','downloading']
        assert all((path/'partial').read_bytes()==b'abc' for path in paths)
        assert all(('torrent-stop',{'ids':[n]}) in service.rpc.calls for n in (1,2))
        assert not any(method=='torrent-remove' for method,args in service.rpc.calls)
        assert all('释放并发名额' in service.store.job(x)['error'] for x in ids[:2])
    finally:
        worker.pool.shutdown()


@pytest.mark.parametrize('scenario', ['progress','paused','checking','metadata','legacy','complete','disabled'])
def test_download_timeout_handles_progress_metadata_and_non_download_states(service,scenario):
    from concurrent.futures import Future
    from dataclasses import replace
    headers = service.login('alpha')
    job_id = service.client.post('/v1/jobs',headers=headers,json={
        'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    old = time.time()-service.settings.download_stall_seconds-10
    service.store.update_job(job_id,state='paused' if scenario=='paused' else 'downloading',
        torrent_id=1,torrent_hash='a'*40,total=5,downloaded=2,quota_checked=1,
        download_progress_at=None if scenario=='legacy' else old)
    path = job_directory(service.settings,service.store.job(job_id))
    service.rpc.rows = [dict(id=1,name='partial',hashString='a'*40,downloadDir=str(path),
        metadataPercentComplete=0 if scenario=='metadata' else 1,
        leftUntilDone=0 if scenario=='complete' else 3,error=0,
        status=2 if scenario=='checking' else 4,rateDownload=0,
        files=[dict(name='partial',length=5,bytesCompleted=5 if scenario=='complete' else 3 if scenario=='progress' else 2)])]
    if scenario=='disabled':
        service.store.settings = replace(service.settings,download_stall_seconds=0)
    worker = Worker(service.store,service.rpc,service.oauth,service.factory)
    # A completed download waiting for the upload slot must never time out.
    worker.upload_job = Future()
    try:
        worker.tick()
        job = service.store.job(job_id)
        assert job['state'] == ('failed' if scenario=='metadata' else 'paused' if scenario=='paused' else 'downloading')
        assert (('torrent-stop',{'ids':[1]}) in service.rpc.calls) == (scenario=='metadata')
        if scenario in ('progress','checking','legacy'):
            assert job['download_progress_at'] > old
    finally:
        worker.pool.shutdown()


@pytest.mark.parametrize('action,state', [('resume','paused'),('retry','failed')])
def test_resuming_or_retrying_stalled_download_gets_a_fresh_timeout(service,action,state):
    headers = service.login('alpha')
    job_id = service.client.post('/v1/jobs',headers=headers,json={
        'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    service.store.update_job(job_id,state=state,action=action,torrent_id=1,torrent_hash='a'*40,
                             download_progress_at=1)
    path = job_directory(service.settings,service.store.job(job_id))
    service.rpc.rows = [dict(id=1,hashString='a'*40,downloadDir=str(path))]
    worker = Worker(service.store,service.rpc,service.oauth,service.factory)
    try:
        worker.tick()
        assert service.store.job(job_id)['state']=='downloading'
        assert service.store.job(job_id)['download_progress_at']>1
        assert ('torrent-start',{'ids':[1]}) in service.rpc.calls
    finally:
        worker.pool.shutdown()

@pytest.mark.parametrize('source,expected', [
    (MAGNET, '等待获取任务名称'),
    (MAGNET+'&dn=%E7%94%B5%E5%BD%B1+2026.mkv', '电影 2026.mkv'),
    (MAGNET+'&dn='+'a'*40, '等待获取任务名称'),
])
def test_new_tasks_use_magnet_display_name_without_showing_hash(service, source, expected):
    headers = service.login('alpha')
    result = service.client.post('/v1/jobs', headers=headers,
        json={'clientRequestID':str(uuid.uuid4()), 'kind':'magnet', 'source':source})
    assert result.status_code == 201
    assert result.json()['name'] == expected


def test_torrent_task_uses_metainfo_name_before_rpc_add(service):
    metadata = b'd4:infod6:lengthi5e4:name9:Movie.mkvee'
    headers = service.login('alpha')
    result = service.client.post('/v1/jobs', headers=headers,
        json={'clientRequestID':str(uuid.uuid4()), 'kind':'torrent',
              'source':base64.b64encode(metadata).decode()})
    assert result.status_code == 201
    assert result.json()['name'] == 'Movie.mkv'


def test_real_name_replaces_initial_hash_after_metadata_arrives(service, monkeypatch):
    headers = service.login('alpha')
    added = service.client.post('/v1/jobs', headers=headers,
        json={'clientRequestID':str(uuid.uuid4()), 'kind':'magnet', 'source':MAGNET+'&dn=Link+Title'}).json()
    original = service.rpc.call
    def call(method, args=None):
        value = original(method, args)
        if method == 'torrent-add':
            service.rpc.rows[0].update(name='a'*40, metadataPercentComplete=0, files=[])
            value['torrent-added']['name'] = 'a'*40
        return value
    monkeypatch.setattr(service.rpc, 'call', call)
    worker = Worker(service.store, service.rpc, service.oauth, service.factory)
    worker.tick()
    assert service.store.job(added['id'])['name'] == 'Link Title'
    service.rpc.rows[0].update(name='Actual Movie.mkv', metadataPercentComplete=1, leftUntilDone=5,
                              files=[dict(name='Actual Movie.mkv',length=5,bytesCompleted=0)])
    worker.tick()
    assert service.client.get('/v1/jobs',headers=headers).json()['jobs'][0]['name'] == 'Actual Movie.mkv'
    # Existing records from the old worker are repaired on the next poll too.
    service.store.update_job(added['id'], name='a'*40)
    worker.tick()
    assert service.store.job(added['id'])['name'] == 'Actual Movie.mkv'
    worker.pool.shutdown()


def test_legacy_hash_is_hidden_even_without_active_rpc_task(service):
    headers = service.login('alpha')
    added = service.client.post('/v1/jobs', headers=headers,
        json={'clientRequestID':str(uuid.uuid4()), 'kind':'magnet', 'source':MAGNET}).json()
    service.store.update_job(added['id'], name='a'*40, state='cancelled')
    assert service.client.get('/v1/jobs',headers=headers).json()['jobs'][0]['name'] == '等待获取任务名称'


def test_api_to_worker_upload_and_cleanup_preserves_existing_folder(service):
    headers=service.login('alpha')
    added=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick()
    job=service.store.job(added['id']); directory=job_directory(service.settings,job)
    (directory/'OriginalFolder').mkdir(); (directory/'OriginalFolder/movie.mkv').write_bytes(b'video')
    worker.tick(); worker.upload_job.result(timeout=3)
    uploaded=service.client.get('/v1/jobs',headers=headers).json()['jobs'][0]
    assert uploaded['state']=='uploaded' and uploaded['uploadProgress']==1
    assert uploaded['driveFolderID']=='folder-OriginalFolder'
    assert uploaded['cleanupAt']-uploaded['completedAt']==86400
    with service.store.connect() as db:
        assert db.execute('SELECT path FROM uploads').fetchone()['path']=='movie.mkv'
        assert db.execute('SELECT path FROM folders').fetchone()['path']=='/'
    assert directory.exists()
    worker.tick(); assert directory.exists()
    service.store.update_job(job['id'],cleanup_at=time.time()-1)
    worker.tick()
    assert not directory.exists()
    assert service.store.job(job['id'])['cleaned']==1
    assert any(method=='torrent-remove' and args['delete-local-data'] for method,args in service.rpc.calls)
    worker.pool.shutdown()

def uploaded_job(service):
    """A job downloaded and uploaded by a fresh worker, still seeding from this server."""
    headers=service.login('alpha')
    added=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick()
    directory=job_directory(service.settings,service.store.job(added['id']))
    (directory/'OriginalFolder').mkdir(); (directory/'OriginalFolder/movie.mkv').write_bytes(b'video')
    worker.tick(); worker.upload_job.result(timeout=3)
    assert service.store.job(added['id'])['state']=='uploaded'
    return worker,added['id'],directory

def test_seeding_stops_at_twice_the_download_and_the_server_copy_is_cleaned(service):
    worker,job_id,directory=uploaded_job(service)
    # Transmission enforces the limit itself too, in case this worker is not running.
    assert ('torrent-set',{'ids':[7],'seedRatioMode':1,'seedRatioLimit':2.0}) in service.rpc.calls
    assert service.client.get('/v1/config').json()['seedRatioLimit']==2.0
    service.rpc.rows[0].update(status=6,uploadedEver=9,downloadedEver=5,sizeWhenDone=5)
    worker.tick()
    job=service.store.job(job_id)
    assert job['seed_done']==0 and job['cleanup_at']>time.time()+80000 and directory.exists()
    service.rpc.rows[0].update(uploadedEver=10)
    worker.tick()
    job=service.store.job(job_id)
    assert job['seed_done']==1 and job['cleanup_at']<=time.time()
    assert ('torrent-stop',{'ids':[7]}) in service.rpc.calls
    worker.tick()
    job=service.store.job(job_id)
    assert job['cleaned']==1 and job['state']=='uploaded' and not directory.exists() and service.rpc.rows==[]
    worker.pool.shutdown()

def test_torrent_stopped_by_transmission_at_its_ratio_counts_as_seeded(service):
    worker,job_id,directory=uploaded_job(service)
    # Wasted bytes count as downloaded: Transmission's own ratio decides, not the torrent's size.
    service.rpc.rows[0].update(status=0,isFinished=True,uploadedEver=12,downloadedEver=6,sizeWhenDone=5)
    worker.tick(); worker.tick()
    assert service.store.job(job_id)['cleaned']==1 and not directory.exists()
    worker.pool.shutdown()

def test_seeded_cleanup_that_cannot_verify_drive_backs_off_with_the_torrent_stopped(service):
    worker,job_id,directory=uploaded_job(service)
    calls=[]
    class Broken(FakeUploader):
        def verify(self,*args):
            calls.append(args)
            raise ServiceError('Drive 文件已被移到回收站')
    worker.uploaders=lambda user: Broken(service.store,user)
    service.rpc.rows[0].update(status=6,uploadedEver=10,downloadedEver=5,sizeWhenDone=5)
    for _ in range(4): worker.tick()
    job=service.store.job(job_id)
    assert len(calls)==1 and job['cleaned']==0 and job['cleanup_at']>time.time()+3000 and directory.exists()
    assert [call for call in service.rpc.calls if call[0]=='torrent-stop']==[('torrent-stop',{'ids':[7]})]
    worker.pool.shutdown()

def test_unreachable_transmission_does_not_flag_a_finished_job(service):
    worker,job_id,directory=uploaded_job(service)
    def down(method,args=None): raise ServiceError('Transmission 暂时无法连接。')
    service.rpc.call=down
    worker.tick(); worker.tick()
    job=service.store.job(job_id)
    assert job['error'] is None and job['seed_done']==0 and job['cleanup_at']>time.time()+80000
    worker.pool.shutdown()

def test_upload_past_the_limit_while_downloading_is_cut_and_cleanup_follows_the_drive_upload(service):
    headers=service.login('alpha')
    job_id=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick()
    # Early on little is downloaded: the share is measured against the whole torrent.
    service.rpc.rows[0].update(status=4,leftUntilDone=4,uploadedEver=4,downloadedEver=1,sizeWhenDone=5)
    service.rpc.rows[0]['files'][0]['bytesCompleted']=1
    worker.tick()
    assert service.store.job(job_id)['seed_done']==0
    service.rpc.rows[0].update(uploadedEver=10)
    worker.tick()
    assert service.store.job(job_id)['seed_done']==1 and service.store.job(job_id)['state']=='downloading'
    assert ('torrent-set',{'ids':[7],'uploadLimited':True,'uploadLimit':0}) in service.rpc.calls
    assert not any(method=='torrent-stop' for method,_ in service.rpc.calls)
    directory=job_directory(service.settings,service.store.job(job_id))
    (directory/'OriginalFolder').mkdir(); (directory/'OriginalFolder/movie.mkv').write_bytes(b'video')
    service.rpc.rows[0].update(leftUntilDone=0); service.rpc.rows[0]['files'][0]['bytesCompleted']=5
    worker.tick(); worker.upload_job.result(timeout=3)
    job=service.store.job(job_id)
    assert job['state']=='uploaded' and job['cleanup_at']<=time.time()
    assert ('torrent-stop',{'ids':[7]}) in service.rpc.calls
    worker.tick()
    assert service.store.job(job_id)['cleaned']==1 and not directory.exists()
    worker.pool.shutdown()

def test_starting_a_torrent_again_keeps_its_seeding_limit(service):
    """Transmission drops a ratio limit that was already met when a torrent is started by hand."""
    headers=service.login('alpha')
    job_id=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    service.store.update_job(job_id,state='failed',action='retry',torrent_id=1,torrent_hash='a'*40)
    path=job_directory(service.settings,service.store.job(job_id))
    service.rpc.rows=[dict(id=1,hashString='a'*40,downloadDir=str(path))]
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick()
    methods=[call for call in service.rpc.calls if call[0] in ('torrent-start','torrent-set')]
    assert methods[-2:]==[('torrent-start',{'ids':[1]}),('torrent-set',{'ids':[1],'seedRatioMode':1,'seedRatioLimit':2.0})]
    worker.pool.shutdown()

def test_seeding_limit_can_be_switched_off(settings):
    import dataclasses
    store=Store(dataclasses.replace(settings,seed_ratio_limit=0)); rpc=FakeRPC(); oauth=FakeOAuth()
    factory=lambda user,token=None: FakeUploader(store,user)
    client=TestClient(create_app(store.settings,store,rpc,oauth,factory))
    token=client.post('/v1/auth/google',headers={'X-Requested-With':'DriveCinema'},json={'serverAuthCode':'alpha'}).json()['sessionToken']
    service=SimpleNamespace(client=client,store=store,rpc=rpc,oauth=oauth,factory=factory,settings=store.settings,
                            login=lambda identity: {'Authorization':'Bearer '+token})
    worker,job_id,directory=uploaded_job(service)
    rpc.rows[0].update(status=6,uploadedEver=500,downloadedEver=5,sizeWhenDone=5)
    worker.tick(); worker.tick()
    assert store.job(job_id)['cleaned']==0 and directory.exists()
    assert not any('seedRatioLimit' in (args or {}) for _,args in rpc.calls)
    worker.pool.shutdown()

def test_cleanup_refuses_missing_or_mismatched_drive_files(service):
    headers=service.login('alpha')
    job=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    service.store.update_job(job['id'],state='uploaded',cleanup_at=time.time()-1)
    service.store.save_upload(job['id'],'video','remote',5,verified=1,md5='a'*32)
    class Broken(FakeUploader):
        def verify(self,*args): raise ServiceError('checksum failed')
    worker=Worker(service.store,service.rpc,service.oauth,lambda user:Broken(service.store,user))
    worker.tick()
    assert service.store.job(job['id'])['cleaned']==0
    assert 'checksum' in service.store.job(job['id'])['error']
    assert not any(method=='torrent-remove' for method,args in service.rpc.calls)
    worker.pool.shutdown()

def test_duplicate_torrent_never_adopts_existing_owner(service):
    headers=service.login('alpha')
    result=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    class Duplicate(FakeRPC):
        def call(self,method,args=None):
            if method=='torrent-add': return {'torrent-duplicate':{'id':9,'name':'private','hashString':'a'*40}}
            return super().call(method,args)
    worker=Worker(service.store,Duplicate(),service.oauth,service.factory)
    worker.tick()
    assert service.store.job(result['id'])['state']=='failed'
    assert service.store.job(result['id'])['torrent_id'] is None
    worker.pool.shutdown()

@pytest.mark.parametrize('name,files,expected,paths',[
    ('Name',[{'name':'Folder/a.mkv','length':1},{'name':'Folder/sub/b.srt','length':2}],'Folder',['a.mkv','sub/b.srt']),
    ('Name',[{'name':'Movie.mkv','length':1}],'Movie',['Movie.mkv']),
    ('Pack',[{'name':'a.mkv','length':1},{'name':'b.mkv','length':1}],'Pack',['a.mkv','b.mkv']),
    ('庆余年2.第01集.4K.mp4',[{'name':'庆余年2.第01集.4K.mp4','length':1}],'庆余年',['庆余年2.第01集.4K.mp4']),
    ('庆余年.第二季.第02集.mp4',[{'name':'庆余年.第二季.第02集.mp4','length':1}],'庆余年',['庆余年.第二季.第02集.mp4']),
    ('The.Last.of.Us.S02E01.1080p',[{'name':'The.Last.of.Us.S02E01.1080p/The.Last.of.Us.S02E01.1080p.mkv','length':1},
                                    {'name':'The.Last.of.Us.S02E01.1080p/The.Last.of.Us.S02E01.chs.srt','length':1}],
     'The Last of Us',['The.Last.of.Us.S02E01.1080p.mkv','The.Last.of.Us.S02E01.chs.srt']),
    ('[ANi] 葬送的芙莉莲 - 01 [1080P].mp4',[{'name':'[ANi] 葬送的芙莉莲 - 01 [1080P].mp4','length':1}],
     '葬送的芙莉莲',['[ANi] 葬送的芙莉莲 - 01 [1080P].mp4']),
])
def test_folder_layout_does_not_double_wrap(name,files,expected,paths):
    folder,relative=folder_plan(name,files)
    assert folder==expected and [str(p) for p in relative]==paths


def test_series_episodes_reuse_existing_drive_series_folder(settings):
    store = Store(settings)
    store.set_user('alpha', 'refresh', root='root-folder')
    created_folders = []
    created_bodies = []
    def handler(request):
        if request.method == 'GET' and request.url.path == '/drive/v3/files':
            query = request.url.params.get('q', '')
            if "key='drivecinemaSeries'" in query and created_folders:
                return httpx.Response(200, json={'files': [{'id': created_folders[0]}]})
            return httpx.Response(200, json={'files': []})
        if request.method == 'POST' and request.url.path == '/drive/v3/files':
            created_bodies.append(json.loads(request.content))
            folder_id = f'series-folder-{len(created_folders)+1}'
            created_folders.append(folder_id)
            return httpx.Response(201, json={'id': folder_id})
        raise AssertionError(f'Unexpected request: {request.method} {request.url}')
    uploader = DriveUploader(store, FakeOAuth(), 'alpha', httpx.Client(transport=httpx.MockTransport(handler)), access_token='token')
    f1, _, s1 = upload_plan('庆余年2.第01集.4K.mp4', [{'name': '庆余年2.第01集.4K.mp4', 'length': 10}])
    f2, _, s2 = upload_plan('庆余年.第二季.S02E02.2160p.mp4', [{'name': '庆余年.第二季.S02E02.2160p.mp4', 'length': 10}])
    assert f1 == f2 == '庆余年' and s1 is True and s2 is True
    id1 = uploader.folder(str(uuid.uuid4()), '/', f1, 'root-folder', series=s1)
    id2 = uploader.folder(str(uuid.uuid4()), '/', f2, 'root-folder', series=s2)
    assert id1 == id2 == 'series-folder-1'
    assert len(created_folders) == 1
    assert 'drivecinemaSeries' in created_bodies[0]['appProperties']

    # Standalone movies (including Chinese sequels 2-9) must NOT be tagged or merged.
    m1, _, ms1 = upload_plan('流浪地球.mp4', [{'name': '流浪地球.mp4', 'length': 10}])
    m2, _, ms2 = upload_plan('流浪地球2.mp4', [{'name': '流浪地球2.mp4', 'length': 10}])
    assert (m1, ms1) == ('流浪地球', False) and (m2, ms2) == ('流浪地球2', False)
    mid1 = uploader.folder(str(uuid.uuid4()), '/', m1, 'root-folder', series=ms1)
    mid2 = uploader.folder(str(uuid.uuid4()), '/', m2, 'root-folder', series=ms2)
    assert mid1 != mid2
    assert all('drivecinemaSeries' not in body['appProperties'] for body in created_bodies[1:])


@pytest.mark.parametrize('name,files,expected,paths,is_series',[
    ('庆余年2.第01集.4K',[{'name':'庆余年2.第01集.4K/第01集.mp4','length':1}],'庆余年',['第01集.mp4'],True),
    ('Show.S01E01.1080p',[{'name':'Show.S01E01.1080p/S01E01.mkv','length':1},
                          {'name':'Show.S01E01.1080p/Sample/sample.mkv','length':1}],
     'Show',['S01E01.mkv','Sample/sample.mkv'],True),
    ('The.Last.of.Us.S02E01.1080p',[{'name':'The.Last.of.Us.S02E01.1080p/The.Last.of.Us.S02E01.1080p.mkv','length':1},
                                    {'name':'The.Last.of.Us.S02E01.1080p/The.Last.of.Us.S02E01-sample.mkv','length':1}],
     'The Last of Us',['The.Last.of.Us.S02E01.1080p.mkv','The.Last.of.Us.S02E01-sample.mkv'],True),
    ('战狼2.2017.4K',[{'name':'战狼2.2017.4K/战狼2.2017.4K.mkv','length':1}],'战狼2.2017.4K',['战狼2.2017.4K.mkv'],False),
])
def test_upload_plan_unwraps_bare_episode_and_sample_videos(name,files,expected,paths,is_series):
    folder,relative,series=upload_plan(name,files)
    assert folder==expected and [str(p) for p in relative]==paths and series is is_series

@pytest.mark.parametrize('name',['../escape','/absolute','Folder/../escape','folder\\file','folder//file'])
def test_unsafe_paths_are_rejected(name):
    with pytest.raises(ServiceError): folder_plan('name',[{'name':name,'length':1}])

def test_symlinks_cannot_upload_files_outside_task(tmp_path):
    root=tmp_path/'root'; root.mkdir()
    outside=tmp_path/'secret'; outside.write_text('secret')
    (root/'file').symlink_to(outside)
    with pytest.raises(ServiceError): disk_file(root,'file')

def test_rpc_409_replays_once_with_same_body_and_auth_errors_do_not_retry(settings):
    calls=[]
    def handler(request):
        calls.append(request)
        if len(calls)==1: return httpx.Response(409,headers={'X-Transmission-Session-Id':'session'})
        assert request.headers['X-Transmission-Session-Id']=='session'
        return httpx.Response(200,json={'result':'success','arguments':{'version':'3.00'}})
    rpc=TransmissionRPC(settings,httpx.Client(transport=httpx.MockTransport(handler)))
    assert rpc.call('session-get')['version']=='3.00'
    assert calls[0].content==calls[1].content
    count=[]
    rpc=TransmissionRPC(settings,httpx.Client(transport=httpx.MockTransport(lambda req:(count.append(req) or httpx.Response(403,text='private secret')))))
    with pytest.raises(ServiceError) as error: rpc.call('session-get')
    assert len(count)==1 and 'private' not in str(error.value)

def test_oauth_exchanges_code_and_verifies_web_audience_and_write_scope(settings,tmp_path):
    web={'client_id':'web.apps.googleusercontent.com','client_secret':'private-secret'}
    path=tmp_path/'oauth.json'; path.write_text(json.dumps({'web':web}))
    from dataclasses import replace
    configured=replace(settings,oauth_file=path)
    scopes=['https://www.googleapis.com/auth/drive.file']
    def handler(request):
        assert request.url.host=='oauth2.googleapis.com'
        assert b'private-secret' in request.content and b'authorization_code' in request.content
        return httpx.Response(200,json={'id_token':'jwt','access_token':'access','refresh_token':'refresh','scope':' '.join(scopes)})
    def verifier(value,request,audience):
        assert value=='jwt' and audience==web['client_id']
        return {'sub':'alpha','iss':'https://accounts.google.com','email':'alpha@example.com','email_verified':True}
    oauth=GoogleOAuth(configured,httpx.Client(transport=httpx.MockTransport(handler)),verifier)
    assert oauth.exchange('code')==('alpha','refresh','access','alpha@example.com')
    scopes.clear()
    with pytest.raises(ServiceError): oauth.exchange('code')

def test_resumable_upload_recovers_offset_refreshes_auth_and_verifies_size_md5(settings,tmp_path):
    store=Store(settings); store.set_user('alpha','refresh',root='root')
    path=tmp_path/'movie.mkv'; path.write_bytes(b'abcdef')
    job=str(uuid.uuid4()); checksum=hashlib.md5(b'abcdef').hexdigest()
    store.save_upload(job,'movie.mkv','remote',6,session='https://www.googleapis.com/upload/resume',offset=1,md5=checksum)
    requests=[]; expired=[True]
    def handler(request):
        requests.append(request)
        if expired[0]:
            expired[0]=False
            return httpx.Response(401)
        assert request.headers['Authorization']=='Bearer refreshed'
        if request.url.path=='/upload/resume':
            if request.headers['Content-Range']=='bytes */6':
                return httpx.Response(308,headers={'Range':'bytes=0-2'})
            assert request.headers['Content-Range']=='bytes 3-5/6' and request.content==b'def'
            return httpx.Response(200,json={'id':'remote'})
        assert request.url.path=='/drive/v3/files/remote'
        return httpx.Response(200,json={'id':'remote','size':'6','md5Checksum':checksum,'trashed':False})
    uploader=DriveUploader(store,FakeOAuth(),'alpha',httpx.Client(transport=httpx.MockTransport(handler)),access_token='expired')
    uploader.upload_file(job,'movie.mkv',path,'folder',lambda:None,lambda:False)
    entry=store.upload(job,'movie.mkv')
    assert entry['verified']==1 and entry['offset']==6
    assert requests[0].headers['Content-Range']==requests[1].headers['Content-Range']=='bytes */6'
    assert b'https://www.googleapis.com/upload/resume' not in store.path.read_bytes()

def test_untrusted_upload_location_cannot_receive_google_token(settings):
    store=Store(settings); store.set_user('alpha','refresh')
    uploader=DriveUploader(store,FakeOAuth(),'alpha')
    with pytest.raises(ServiceError): uploader.request('PUT','https://attacker.example/upload')

def test_job_list_reports_live_download_rate_only_while_downloading(service):
    headers=service.login('alpha')
    added=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    assert added['downloadRate'] is None and added['uploadRate'] is None
    worker=Worker(service.store,service.rpc,service.oauth,service.factory,rates=service.client.app.state.transfer_rates)
    worker.tick()
    service.rpc.rows[0].update(leftUntilDone=3,rateDownload=1234,files=[dict(name='OriginalFolder/movie.mkv',length=5,bytesCompleted=2)])
    worker.tick()
    listed=service.client.get('/v1/jobs',headers=headers).json()['jobs'][0]
    assert listed['state']=='downloading' and listed['downloadRate']==1234 and listed['uploadRate'] is None
    service.client.post('/v1/jobs/'+added['id']+'/actions',headers=headers,json={'action':'pause'})
    worker.tick()
    assert service.client.get('/v1/jobs',headers=headers).json()['jobs'][0]['downloadRate'] is None
    worker.pool.shutdown()

def test_pause_resume_cancel_and_cleanup_affect_only_owned_task(service):
    headers=service.login('alpha')
    job=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick()
    for action,state in [('pause','paused'),('resume','downloading'),('cancel','cancelled')]:
        response=service.client.post('/v1/jobs/'+job['id']+'/actions',headers=headers,json={'action':action})
        assert response.status_code==200
        worker.tick()
        assert service.store.job(job['id'])['state']==state
    assert job_directory(service.settings,service.store.job(job['id'])).exists()
    assert service.client.post('/v1/jobs/'+job['id']+'/actions',headers=headers,json={'action':'cleanup'}).status_code==200
    worker.tick()
    assert service.store.job(job['id'])['cleaned']==1
    assert not job_directory(service.settings,service.store.job(job['id'])).exists()
    worker.pool.shutdown()

def test_pending_cancel_prevents_queued_job_from_starting(service):
    headers=service.login('alpha')
    job=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()
    assert service.client.post('/v1/jobs/'+job['id']+'/actions',headers=headers,json={'action':'cancel'}).status_code==200
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick()
    assert not any(method=='torrent-add' for method,args in service.rpc.calls)
    assert service.store.job(job['id'])['state']=='cancelled'
    worker.pool.shutdown()

def test_one_api_process_runs_and_stops_persistent_worker(service):
    app=create_app(service.settings,service.store,service.rpc,service.oauth,service.factory,run_worker=True)
    with TestClient(app) as client:
        assert client.get('/health').status_code==200
        assert (service.settings.data_dir/'worker.lock').exists()
    # Restart can reacquire the same worker lease and retains the database.
    with TestClient(app) as client:
        assert client.get('/v1/config').json()['seedRetentionHours']==24


def torrent_source(length):
    return base64.b64encode(f'd4:infod6:lengthi{length}e4:name9:Movie.mkvee'.encode()).decode()

def test_task_size_limit_is_per_account_and_can_be_unlimited(service):
    alpha=service.login('alpha'); beta=service.login('beta')
    big={'kind':'torrent','source':torrent_source(2*1024**2)}
    assert service.client.post('/v1/jobs',headers=alpha,json={**big,'clientRequestID':str(uuid.uuid4())}).status_code==413
    service.store.set_quota('alpha',quota.UNLIMITED,quota.UNLIMITED)
    assert service.client.post('/v1/jobs',headers=alpha,json={**big,'clientRequestID':str(uuid.uuid4())}).status_code==201
    assert service.client.post('/v1/jobs',headers=beta,json={**big,'clientRequestID':str(uuid.uuid4())}).status_code==413
    listed=service.client.get('/v1/jobs',headers=alpha).json()['quota']
    assert listed['taskLimitBytes'] is None and listed['monthlyLimitBytes'] is None
    assert listed['monthlyUsedBytes']==2*1024**2
    assert service.store.user('alpha')['email']=='alpha@example.com'

def test_monthly_traffic_is_checked_when_magnet_size_arrives(service):
    headers=service.login('alpha')
    service.store.set_quota('alpha',None,8)
    add=lambda: service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET})
    first=add().json()
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    worker.tick(); service.rpc.rows[0].update(leftUntilDone=5,files=[dict(name='OriginalFolder/movie.mkv',length=5,bytesCompleted=0)])
    worker.tick()
    assert service.store.job(first['id'])['state']=='downloading'
    service.store.update_job(first['id'],state='uploaded',downloaded=5,cleaned=1)
    second=add()
    assert second.status_code==201
    worker.tick(); service.rpc.rows[0].update(leftUntilDone=5,files=[dict(name='OriginalFolder/movie.mkv',length=5,bytesCompleted=0)])
    worker.tick()
    failed=service.store.job(second.json()['id'])
    assert failed['state']=='failed' and '流量' in failed['error']
    assert ('torrent-stop',{'ids':[7]}) in service.rpc.calls
    usage=service.client.get('/v1/jobs',headers=headers).json()['quota']
    assert usage['monthlyUsedBytes']==5 and usage['monthlyLimitBytes']==8
    retry=lambda: service.client.post('/v1/jobs/'+failed['id']+'/actions',headers=headers,json={'action':'retry'})
    assert retry().status_code==403
    service.store.set_quota('alpha',None,5)
    assert add().status_code==403
    service.store.set_quota('alpha',None,quota.UNLIMITED)
    assert retry().status_code==200
    worker.tick(); worker.tick()
    resumed=service.store.job(failed['id'])
    assert resumed['state']=='downloading' and resumed['quota_checked']==1
    worker.pool.shutdown()

def test_quota_limits_parse_and_months_follow_configured_zone(settings):
    assert quota.parse_limit('20GiB')==20*1024**3 and quota.parse_limit('1.5g')==int(1.5*1024**3)
    assert quota.parse_limit('unlimited')==quota.UNLIMITED and quota.parse_limit('default') is None
    with pytest.raises(ValueError): quota.parse_limit('lots')
    # 2026-10-31 17:00 UTC is already November in Shanghai.
    start,end=quota.period(settings,1793466000)
    assert start==1793462400 and end==1796054400

def test_admin_sets_quota_by_email(service,capsys,monkeypatch):
    from drivecinema import admin
    service.login('alpha')
    for key,value in dict(DRIVECINEMA_DATA_DIR=str(service.settings.data_dir),DRIVECINEMA_DOWNLOAD_DIR=str(service.settings.download_dir),
                          DRIVECINEMA_ENCRYPTION_KEY=service.settings.encryption_key).items():
        monkeypatch.setenv(key,value)
    admin.main(['--env','/nonexistent','set','ALPHA@example.com','--monthly','unlimited'])
    admin.main(['--env','/nonexistent','set','alpha','--task','8GiB'])
    with service.store.connect() as db:
        row=db.execute('SELECT * FROM quotas').fetchone()
    assert row['task_bytes']==8*1024**3 and row['monthly_bytes']==quota.UNLIMITED
    assert '不限' in capsys.readouterr().out


def test_account_deletion_revokes_sessions_and_isolates_other_users(service):
    a = service.login('delete-alpha'); b = service.login('keep-beta')
    job_a = service.client.post('/v1/jobs', headers=a, json={'clientRequestID': str(uuid.uuid4()), 'kind': 'magnet', 'source': MAGNET}).json()
    job_b = service.client.post('/v1/jobs', headers=b, json={'clientRequestID': str(uuid.uuid4()), 'kind': 'magnet', 'source': MAGNET}).json()
    assert service.client.post('/v1/account/delete').status_code == 401
    assert service.client.post('/v1/account/delete', headers=a).status_code == 202
    assert service.client.get('/v1/jobs', headers=a).status_code == 401
    assert service.store.job(job_a['id'])['state'] == 'cancelled'
    assert service.store.job(job_b['id'])['state'] == 'queued'
    worker = Worker(service.store, service.rpc, service.oauth, uploader_factory=service.factory)
    from drivecinema.deletion import process_deletions
    try:
        process_deletions(worker)
        assert service.store.user('delete-alpha') is None
        assert service.store.job(job_a['id']) is None
        assert service.store.user('keep-beta') is not None
        assert service.store.job(job_b['id']) is not None
        assert service.client.get('/v1/jobs', headers=b).status_code == 200
    finally:
        worker.pool.shutdown()


def test_account_deletion_waits_for_upload_and_retries_cleanup_failure(service):
    a = service.login('delete-wait')
    job = service.client.post('/v1/jobs', headers=a, json={'clientRequestID': str(uuid.uuid4()), 'kind': 'magnet', 'source': MAGNET}).json()
    from concurrent.futures import Future
    from drivecinema.deletion import process_deletions, pending_deletions
    worker = Worker(service.store, service.rpc, service.oauth, uploader_factory=service.factory)
    worker.upload_job = Future()
    try:
        assert service.client.post('/v1/account/delete', headers=a).status_code == 202
        process_deletions(worker)
        assert service.store.user('delete-wait') is not None
        assert service.client.post('/v1/auth/google', headers={'X-Requested-With': 'DriveCinema'}, json={'serverAuthCode': 'delete-wait'}).status_code == 409
        worker.upload_job.set_result(None)
        original = worker.cleanup
        def fail(_): raise ServiceError('offline')
        worker.cleanup = fail
        process_deletions(worker)
        assert 'delete-wait' in pending_deletions(service.store)
        assert service.store.user('delete-wait') is not None
        worker.cleanup = original
        process_deletions(worker)
        assert service.store.user('delete-wait') is None
        assert service.store.job(job['id']) is None
    finally:
        worker.pool.shutdown()


def test_deleting_account_cannot_mint_session_or_use_a_racing_stale_session(service):
    from drivecinema.deletion import request_deletion
    headers = service.login('delete-race')
    request_deletion(service.store, 'delete-race')
    with pytest.raises(ServiceError):
        service.store.session('delete-race')
    # Simulate a session minted by a login already in flight before the deletion request.
    stale = 'racing-stale-token'
    with service.store.connect() as db:
        db.execute('INSERT INTO sessions VALUES(?,?,?)', (hashlib.sha256(stale.encode()).hexdigest(), 'delete-race', time.time()+100))
    assert service.client.get('/v1/jobs', headers={'Authorization': 'Bearer '+stale}).status_code == 401
    assert service.store.jobs('delete-race') == []


def test_deletion_between_authentication_and_job_transaction_rejects_new_job(service):
    from drivecinema.deletion import request_deletion
    headers = service.login('delete-add-race')
    authenticate = service.store.authenticate
    def racing_authenticate(token):
        identity = authenticate(token)
        if identity: request_deletion(service.store, identity)
        return identity
    service.store.authenticate = racing_authenticate
    response = service.client.post('/v1/jobs', headers=headers, json={'clientRequestID': str(uuid.uuid4()), 'kind': 'magnet', 'source': MAGNET})
    assert response.status_code == 401
    assert service.store.jobs('delete-add-race') == []


class MultiRPC(FakeRPC):
    """Keeps one stopped/started torrent per job, each still downloading."""
    def call(self,method,args=None):
        self.calls.append((method,args))
        if method=='torrent-add':
            number=sum(method=='torrent-add' for method,_ in self.calls)
            row=dict(id=number,name='Show.S01E%02d' % number,hashString='%040x' % number,downloadDir=args['download-dir'],
                     metadataPercentComplete=1,leftUntilDone=5,error=0,status=0,
                     files=[dict(name='Show.S01E%02d.mkv' % number,length=5,bytesCompleted=0)])
            self.rows.append(row)
            return {'torrent-added':{key:row[key] for key in ('id','name','hashString')}}
        if method=='torrent-remove':
            self.rows=[row for row in self.rows if row['id'] not in args['ids']]
        if method in ('torrent-start','torrent-stop'):
            for row in self.rows:
                if row['id'] in args['ids']: row['status']=0 if method=='torrent-stop' else 4
        return {}

@pytest.fixture
def limited(settings):
    import dataclasses
    store=Store(dataclasses.replace(settings,active_per_user=1)); rpc=MultiRPC(); oauth=FakeOAuth()
    factory=lambda user,token=None: FakeUploader(store,user)
    client=TestClient(create_app(store.settings,store,rpc,oauth,factory))
    token=client.post('/v1/auth/google',headers={'X-Requested-With':'DriveCinema'},json={'serverAuthCode':'alpha'}).json()['sessionToken']
    headers={'Authorization':'Bearer '+token}
    ids=[client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(n+1)}).json()['id'] for n in range(2)]
    worker=Worker(store,rpc,oauth,factory)
    act=lambda job_id,action: client.post('/v1/jobs/'+job_id+'/actions',headers=headers,json={'action':action})
    yield SimpleNamespace(store=store,rpc=rpc,client=client,headers=headers,ids=ids,worker=worker,act=act,settings=store.settings)
    worker.pool.shutdown()

def test_pausing_frees_the_slot_and_resume_waits_in_queue_when_full(limited):
    first,second=limited.ids
    limited.worker.tick()
    assert [limited.store.job(x)['state'] for x in limited.ids]==['downloading','queued']
    assert limited.act(first,'pause').status_code==200
    limited.worker.tick()
    # The paused job keeps its files but no longer blocks the queue.
    assert [limited.store.job(x)['state'] for x in limited.ids]==['paused','downloading']
    assert job_directory(limited.settings,limited.store.job(first)).exists()
    assert limited.act(first,'resume').status_code==200
    limited.worker.tick()
    assert [limited.store.job(x)['state'] for x in limited.ids]==['queued','downloading']
    assert limited.store.job(first)['torrent_id']==1
    # Once a slot frees up, the requeued job restarts its existing torrent instead of adding another.
    assert limited.act(second,'cancel').status_code==200
    limited.worker.tick()
    assert [limited.store.job(x)['state'] for x in limited.ids]==['downloading','cancelled']
    assert limited.store.job(first)['torrent_id']==1
    assert sum(method=='torrent-add' for method,_ in limited.rpc.calls)==2

def test_requeued_job_with_local_files_is_not_handed_to_a_node(limited):
    from drivecinema import nodes
    first,second=limited.ids
    limited.worker.tick()
    limited.act(first,'pause'); limited.worker.tick()
    limited.act(first,'resume'); limited.worker.tick()
    assert limited.store.job(first)['state']=='queued'
    limited.act(second,'pause'); limited.worker.tick()
    nodes.add(limited.store,'n1',2)
    with limited.store.connect() as db:
        node=dict(db.execute('SELECT * FROM nodes').fetchone())
    claimed=nodes.claim(limited.store,limited.settings,node,10**12)
    assert claimed is None or claimed['id']!=first

def test_delete_hides_job_removes_server_copy_and_keeps_quota(limited):
    first,second=limited.ids
    limited.worker.tick()
    assert ('torrent-set',{'ids':[1],'downloadLimited':True,'downloadLimit':1}) in limited.rpc.calls
    limited.rpc.rows[0]['files'][0]['bytesCompleted']=3
    limited.worker.tick()
    assert limited.store.job(first)['downloaded']==3
    path=job_directory(limited.settings,limited.store.job(first))
    used=limited.client.get('/v1/jobs',headers=limited.headers).json()['quota']['monthlyUsedBytes']
    assert used==5
    assert limited.act(first,'delete').status_code==200
    listed=limited.client.get('/v1/jobs',headers=limited.headers).json()
    assert [job['id'] for job in listed['jobs']]==[second]
    assert listed['quota']['monthlyUsedBytes']==3
    assert limited.act(first,'cancel').status_code==404
    limited.worker.tick()
    job=limited.store.job(first)
    assert job['state']=='cancelled' and job['cleaned']==1 and not path.exists()
    assert all(row['id']!=1 for row in limited.rpc.rows)
    # The freed slot goes to the next queued job in the same tick, while quota still retains first's 3 bytes.
    assert limited.store.job(second)['state']=='downloading'
    assert limited.client.get('/v1/jobs',headers=limited.headers).json()['quota']['monthlyUsedBytes']==3

def test_finished_and_cleaned_jobs_can_be_deleted(limited):
    first,_=limited.ids
    limited.store.save_upload(first,'a.mkv','remote-1',5,verified=1,md5='a'*32)
    limited.store.save_folder(first,'/','folder-1')
    limited.store.update_job(first,state='uploaded',cleaned=1)
    assert limited.act(first,'delete').status_code==200
    assert limited.store.job(first)['state']=='uploaded' and limited.store.job(first)['deleted']==1
    assert limited.store.upload(first,'a.mkv') is None and limited.store.folder(first,'/') is None

def test_same_torrent_can_be_added_again_after_it_failed_or_was_deleted(limited):
    first,_=limited.ids
    body={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(1)}
    assert limited.client.post('/v1/jobs',headers=limited.headers,json=body).status_code==409
    limited.act(first,'delete')
    assert limited.client.post('/v1/jobs',headers=limited.headers,json=body).status_code==201
    assert limited.client.get('/v1/jobs',headers=limited.headers).json()['jobs'][0]['infoHash']=='%040x' % 1


def test_readding_same_torrent_after_local_failure_cleans_old_failed_torrent(service):
    headers=service.login('alpha')
    first=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    class DuplicateAwareRPC(FakeRPC):
        def call(self,method,args=None):
            self.calls.append((method,args))
            if method=='torrent-add':
                if any(row['hashString']=='a'*40 for row in self.rows):
                    return {'torrent-duplicate':{'id':self.rows[0]['id'],'name':'OriginalFolder','hashString':'a'*40}}
                row=dict(id=len(self.calls),name='OriginalFolder',hashString='a'*40,downloadDir=args['download-dir'],
                         metadataPercentComplete=1,leftUntilDone=5,error=0,
                         files=[dict(name='OriginalFolder/movie.mkv',length=5,bytesCompleted=0)])
                self.rows.append(row)
                return {'torrent-added':{k:row[k] for k in ('id','name','hashString')}}
            if method=='torrent-remove':
                self.rows=[row for row in self.rows if row['id'] not in args['ids']]
            return {}
    rpc=DuplicateAwareRPC()
    worker=Worker(service.store,rpc,service.oauth,service.factory)
    try:
        worker.tick()
        service.store.update_job(first,state='failed',error='下载停滞')
        second=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
        worker.tick()
        old=service.store.job(first); new=service.store.job(second)
        assert old['state']=='failed' and old['cleaned']==1 and old['error']=='下载停滞'
        assert new['state']=='downloading' and new['torrent_id'] is not None
    finally:
        worker.pool.shutdown()


def test_torrent_info_hash_blocks_duplicate_torrent_and_magnet(service):
    raw_info=b'd6:lengthi5e4:name9:Movie.mkve'
    metadata=b'd4:info'+raw_info+b'e'
    expected_hash=hashlib.sha1(raw_info).hexdigest()
    source=base64.b64encode(metadata).decode()
    assert torrent_hash(source)==expected_hash
    headers=service.login('alpha')
    first=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'torrent','source':source})
    assert first.status_code==201 and first.json()['infoHash']==expected_hash
    # Duplicate .torrent or matching magnet is rejected upfront with 409.
    assert service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'torrent','source':source}).status_code==409
    assert service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+expected_hash}).status_code==409


def test_worker_poll_stops_torrent_on_unsafe_paths_and_rpc_error(service):
    headers=service.login('alpha')
    job_id=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    try:
        worker.tick()
        service.rpc.rows[0]['files']=[dict(name='../escape.mkv',length=5,bytesCompleted=0)]
        worker.tick()
        assert service.store.job(job_id)['state']=='failed'
        assert ('torrent-stop',{'ids':[7]}) in service.rpc.calls

        # Also check torrent error flag stops torrent.
        service.rpc.calls.clear()
        service.store.update_job(job_id,state='downloading',error=None)
        service.rpc.rows[0].update(error=1,files=[dict(name='OriginalFolder/movie.mkv',length=5,bytesCompleted=0)])
        worker.tick()
        assert service.store.job(job_id)['state']=='failed'
        assert ('torrent-stop',{'ids':[7]}) in service.rpc.calls
    finally:
        worker.pool.shutdown()


def test_worker_tick_does_not_overwrite_recently_uploaded_job_on_stale_snapshot(service,monkeypatch):
    headers=service.login('alpha')
    job_id=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    worker=Worker(service.store,service.rpc,service.oauth,service.factory)
    try:
        worker.tick()
        stale=dict(service.store.job(job_id),state='uploading')
        # DB already reflects upload completion while tick() holds a stale snapshot.
        service.store.update_job(job_id,state='uploaded',cleanup_at=time.time()+3600)
        monkeypatch.setattr(service.store,'jobs',lambda user_id=None: [stale])
        # Even if disk is full (poll would raise ServiceError), fresh state prevents polling or failing.
        monkeypatch.setattr(shutil,'disk_usage',lambda path: SimpleNamespace(free=0))
        worker.tick()
        assert service.store.job(job_id)['state']=='uploaded'
        assert job_id not in worker.rates
    finally:
        worker.pool.shutdown()


def test_worker_tick_processes_pause_before_older_resume(limited):
    first,second=limited.ids
    third=limited.client.post('/v1/jobs',headers=limited.headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(3)}).json()['id']
    # Tick 1 starts first; pause first -> tick 2 pauses first and starts second.
    limited.worker.tick()
    assert limited.act(first,'pause').status_code==200
    limited.worker.tick()
    assert [limited.store.job(x)['state'] for x in (first,second,third)]==['paused','downloading','queued']
    # Simultaneously pause newer second and resume older first before the next tick.
    assert limited.act(second,'pause').status_code==200
    assert limited.act(first,'resume').status_code==200
    limited.worker.tick()
    # Second pauses first, freeing the slot for first; third must NOT steal it.
    assert [limited.store.job(x)['state'] for x in (first,second,third)]==['downloading','paused','queued']


def test_cleanup_verification_failure_backs_off_instead_of_looping(service):
    headers=service.login('alpha')
    job_id=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}).json()['id']
    service.store.update_job(job_id,state='uploaded',cleanup_at=time.time()-1)
    service.store.save_upload(job_id,'video','remote',5,verified=1,md5='a'*32)
    calls=[]
    class Broken(FakeUploader):
        def verify(self,*args):
            calls.append(args)
            raise ServiceError('Drive 文件已被移到回收站')
    worker=Worker(service.store,service.rpc,service.oauth,lambda user: Broken(service.store,user))
    try:
        worker.tick()
        assert len(calls)==1
        job=service.store.job(job_id)
        assert job['state']=='uploaded' and job['cleaned']==0 and job['cleanup_at']>time.time()+3000
        worker.tick()
        worker.tick()
        assert len(calls)==1
    finally:
        worker.pool.shutdown()


def test_paused_and_requeued_local_jobs_reserve_disk_space(limited,monkeypatch):
    from drivecinema.worker import local_capacity
    first,second=limited.ids
    limited.worker.tick()
    limited.act(first,'pause'); limited.worker.tick()
    # first is paused locally with 900_000 bytes left; free disk is 1_500_000 < 900_000 + 1 MiB.
    limited.store.update_job(first,total=1_000_000,downloaded=100_000)
    monkeypatch.setattr(shutil,'disk_usage',lambda path: SimpleNamespace(free=1_500_000))
    assert not local_capacity(limited.settings,limited.store.jobs(),limited.store.job(second))
    # Same when first is locally re-queued with torrent_id still set.
    limited.store.update_job(first,state='queued',torrent_id=1)
    assert not local_capacity(limited.settings,limited.store.jobs(),limited.store.job(second))


def test_delete_overrides_pending_action_and_wakes_worker_immediately(service):
    headers=service.login('alpha')
    app=create_app(service.settings,service.store,service.rpc,service.oauth,service.factory,run_worker=True)
    with TestClient(app) as client:
        # Wait briefly for the initial tick on startup to settle into worker_wakeup.wait(5).
        time.sleep(0.05)
        start=time.monotonic()
        added=client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET})
        assert added.status_code==201
        job_id=added.json()['id']
        # Worker must wake immediately (well under the 5s sleep interval) and start the job.
        deadline=time.monotonic()+2.0
        while time.monotonic()<deadline and service.store.job(job_id)['state']=='queued':
            time.sleep(0.02)
        assert service.store.job(job_id)['state'] in ('adding','downloading','uploading','uploaded')
        assert time.monotonic()-start < 2.0
    # Verify delete overrides a pending action instead of returning 409.
    j2=service.client.post('/v1/jobs',headers=headers,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':magnet(5)}).json()['id']
    service.store.update_job(j2,state='downloading',action='pause')
    deleted=service.client.post(f'/v1/jobs/{j2}/actions',headers=headers,json={'action':'delete'})
    assert deleted.status_code==200
    row=service.store.job(j2)
    assert row['deleted']==1 and row['state']=='cancelled' and row['action'] is None


def test_worker_loop_survives_a_failing_round():
    from threading import Event
    from drivecinema.api import run_worker_loop
    stopping, wakeup, state, calls = Event(), Event(), {'last_tick': None, 'error': None}, []

    def tick():
        calls.append(1)
        if len(calls) == 1:
            raise RuntimeError('database is locked')
        if len(calls) == 3:
            stopping.set()

    run_worker_loop(tick, stopping, wakeup, state, interval=0)
    assert len(calls) == 3
    assert state['error'] is None and state['last_tick'] is not None
