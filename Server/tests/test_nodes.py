import dataclasses
import hashlib
import time
import uuid
from pathlib import Path
from types import SimpleNamespace
import pytest
from cryptography.fernet import Fernet
from fastapi.testclient import TestClient
from drivecinema.api import create_app
from drivecinema.node import Control, NodeSettings, NodeWorker
from drivecinema.settings import Settings
from drivecinema.store import Store
from drivecinema.worker import Worker
from drivecinema import nodes

MAGNET = 'magnet:?xt=urn:btih:'+'a'*40


class FakeOAuth:
    web = {'client_id':'fixture.apps.googleusercontent.com'}
    def exchange(self,code):
        return code,'private-refresh-'+code,'access-'+code,code+'@example.com'
    def refresh(self,refresh):
        assert refresh.startswith('private-refresh-')
        return 'access-from-refresh'


class LocalRPC:
    """The central server's Transmission; these tests keep every job on the node."""
    def torrents(self,ids=None): return []
    def owned(self,job,path): return None
    def call(self,method,args=None): raise AssertionError('central Transmission used for '+method)


class NodeRPC:
    """The node's Transmission: torrents stay incomplete until finish()."""
    def __init__(self,size=5):
        self.rows,self.calls,self.size,self.next = [],[],size,1
    def torrents(self,ids=None):
        return [dict(row,files=[dict(file) for file in row['files']]) for row in self.rows]
    def call(self,method,args=None):
        self.calls.append((method,args))
        if method=='torrent-add':
            row=dict(id=self.next,name='NodeFolder',hashString='b'*40,downloadDir=args['download-dir'],metadataPercentComplete=1,
                     leftUntilDone=self.size,error=0,rateDownload=1000,files=[dict(name='NodeFolder/movie.mkv',length=self.size,bytesCompleted=0)])
            self.next+=1; self.rows.append(row)
            return {'torrent-added':{'id':row['id'],'name':row['name'],'hashString':row['hashString']}}
        if method=='torrent-remove':
            self.rows=[row for row in self.rows if row['id'] not in args['ids']]
        return {}
    def finish(self):
        for row in self.rows:
            row.update(leftUntilDone=0); row['files'][0]['bytesCompleted']=self.size
            path=Path(row['downloadDir'])/'NodeFolder'/'movie.mkv'
            path.parent.mkdir(parents=True,exist_ok=True); path.write_bytes(b'x'*self.size)


class DriveFake:
    """Uploads through the node's Records, so bookkeeping goes through the node API."""
    verified = []
    def __init__(self,records,job_id):
        self.records,self.job = records,job_id
    def root(self):
        root=self.records.user(self.job)['drive_root'] or 'root1'
        self.records.set_root(self.job,root)
        return root
    def folder(self,job,path,name,parent,series=False):
        remote=self.records.folder(job,path) or 'folder'+hashlib.md5(path.encode()).hexdigest()[:8]
        self.records.save_folder(job,path,remote)
        return remote
    def upload_file(self,job,relative,path,parent,progress,cancelled):
        size=path.stat().st_size
        self.records.save_upload(job,relative,'file'+hashlib.md5(relative.encode()).hexdigest()[:8],size,
                                 md5=hashlib.md5(path.read_bytes()).hexdigest(),offset=size,verified=1)
        progress()
    def verify(self,remote,size,checksum):
        DriveFake.verified.append(remote)


def build(tmp_path,**overrides):
    central=tmp_path/'central'; central.mkdir()
    # By default this server has no slot, so every queued job overflows to the node.
    settings=Settings(data_dir=tmp_path/'state',download_dir=central,encryption_key=Fernet.generate_key().decode(),
                      max_task_bytes=1024**2,reserve_bytes=0,retention_hours=24,active_global=0)
    settings=dataclasses.replace(settings,**overrides)
    store=Store(settings); oauth=FakeOAuth()
    # Login asks for the Drive root; leave it unset so the node's upload creates it.
    client=TestClient(create_app(settings,store,LocalRPC(),oauth,lambda user,token=None: SimpleNamespace(root=lambda: None)))
    session=client.post('/v1/auth/google',headers={'X-Requested-With':'DriveCinema'},json={'serverAuthCode':'alpha'}).json()['sessionToken']
    user={'Authorization':'Bearer '+session}
    token=nodes.add(store,'node-1',2)
    node_dir=tmp_path/'node'; node_dir.mkdir()
    node_settings=NodeSettings(control_url='http://testserver',token=token,download_dir=node_dir,reserve_bytes=0)
    rpc=NodeRPC()
    node=NodeWorker(node_settings,Control(node_settings,client),rpc,uploader_factory=DriveFake)
    worker=Worker(store,LocalRPC(),oauth,lambda user,token=None: None)
    def add_job():
        body={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':MAGNET}
        return client.post('/v1/jobs',headers=user,json=body).json()['id']
    return SimpleNamespace(store=store,client=client,user=user,token=token,node=node,rpc=rpc,worker=worker,
                           node_dir=node_dir,add_job=add_job,auth={'Authorization':'Bearer '+token})

@pytest.fixture
def env(tmp_path):
    value=build(tmp_path)
    yield value
    value.node.pool.shutdown(wait=True)


def test_node_takes_overflow_uploads_and_cleans_up_after_retention(env):
    job_id=env.add_job()
    env.node.tick()
    job=env.store.job(job_id)
    assert job['state']=='downloading' and job['node'] and job['torrent_hash']=='b'*40
    assert job['lease_until']>time.time()
    env.node.tick()
    assert env.store.job(job_id)['quota_checked']==1
    assert ('torrent-set',{'ids':[1],'downloadLimited':False}) in env.rpc.calls
    env.rpc.finish()
    env.node.tick()
    env.node.uploads[job_id].result()
    job=env.store.job(job_id)
    assert job['state']=='uploaded' and job['uploaded']==5 and job['drive_folder']
    assert env.store.upload(job_id,'movie.mkv')['verified']==1
    assert env.store.user('alpha')['drive_root']=='root1'
    listed=env.client.get('/v1/jobs',headers=env.user).json()['jobs'][0]
    assert listed['state']=='uploaded' and listed['name']=='NodeFolder'
    # Seeding renews the lease; once retention passes the node verifies Drive and removes its copy.
    env.node.tick()
    assert env.rpc.rows
    env.store.update_job(job_id,cleanup_at=time.time()-1)
    env.node.tick()
    job=env.store.job(job_id)
    assert job['cleaned']==1 and job['node'] is None and job['state']=='uploaded'
    assert env.rpc.rows==[] and not (env.node_dir/job_id).exists()
    assert DriveFake.verified


def test_node_stops_seeding_at_twice_the_download_and_cleans_up_early(env):
    job_id=env.add_job()
    env.node.tick()
    # The node's Transmission gets the limit with the torrent, after it is started.
    assert env.rpc.calls[-2:]==[('torrent-start',{'ids':[1]}),('torrent-set',{'ids':[1],'seedRatioMode':1,'seedRatioLimit':2.0})]
    env.node.tick(); env.rpc.finish(); env.node.tick()
    env.node.uploads[job_id].result()
    assert env.store.job(job_id)['state']=='uploaded'
    env.rpc.rows[0].update(uploadedEver=9,downloadedEver=5,sizeWhenDone=5)
    env.node.tick()
    job=env.store.job(job_id)
    assert job['seed_done']==0 and job['cleanup_at']>time.time()+80000 and env.rpc.rows
    env.rpc.rows[0].update(uploadedEver=10)
    env.node.tick()
    job=env.store.job(job_id)
    assert job['seed_done']==1 and job['cleanup_at']<=time.time() and job['node']
    assert ('torrent-stop',{'ids':[1]}) in env.rpc.calls
    env.node.tick()
    job=env.store.job(job_id)
    assert job['cleaned']==1 and job['node'] is None and job['state']=='uploaded'
    assert env.rpc.rows==[] and not (env.node_dir/job_id).exists()


def test_node_job_seeded_before_its_drive_upload_ends_is_cleaned_right_after(env):
    job_id=env.add_job()
    env.node.tick(); env.node.tick()
    env.rpc.rows[0].update(uploadedEver=10,downloadedEver=1,sizeWhenDone=5)
    env.node.tick()
    assert env.store.job(job_id)['seed_done']==1 and env.store.job(job_id)['state']=='downloading'
    assert ('torrent-set',{'ids':[1],'uploadLimited':True,'uploadLimit':0}) in env.rpc.calls
    env.node.tick()
    assert env.rpc.calls.count(('torrent-set',{'ids':[1],'uploadLimited':True,'uploadLimit':0}))==1
    env.rpc.finish(); env.node.tick()
    env.node.uploads[job_id].result()
    job=env.store.job(job_id)
    assert job['state']=='uploaded' and job['cleanup_at']<=time.time()
    env.node.tick()
    assert env.store.job(job_id)['cleaned']==1 and env.rpc.rows==[]
    # Claimed again later, the job starts with a fresh torrent and a fresh allowance.
    env.store.update_job(job_id,state='queued',cleaned=0,torrent_hash=None)
    env.node.tick()
    assert env.store.job(job_id)['seed_done']==0 and env.store.job(job_id)['node']


def test_server_keeps_jobs_it_has_room_for_and_node_api_is_scoped(tmp_path):
    env=build(tmp_path,active_global=5)
    job_id=env.add_job()
    env.node.tick()
    assert env.store.job(job_id)['node'] is None and env.rpc.rows==[]
    assert env.client.get('/v1/nodes/jobs').status_code==401
    assert env.client.get('/v1/nodes/jobs',headers=env.user).status_code==401
    other={'Authorization':'Bearer '+nodes.add(env.store,'node-2',1)}
    with env.store.connect() as db:
        db.execute("UPDATE jobs SET node=(SELECT id FROM nodes WHERE name='node-1'),state='downloading',lease_until=? WHERE id=?",(time.time()+60,job_id))
    assert env.client.post(f'/v1/nodes/jobs/{job_id}/sync',headers=other,json={}).status_code==404
    assert env.client.post(f'/v1/nodes/jobs/{job_id}/drive/token',headers=other).status_code==404
    env.node.pool.shutdown()


def test_drive_access_needs_a_held_uploading_job_and_never_returns_refresh_token(env):
    job_id=env.add_job()
    env.node.tick()
    assert env.client.get('/v1/nodes/jobs',headers=env.auth).json()['jobs'][0]['source'] is None
    assert env.client.post(f'/v1/nodes/jobs/{job_id}/drive/token',headers=env.auth).status_code==409
    assert env.client.get(f'/v1/nodes/jobs/{job_id}/drive/root',headers=env.auth).status_code==409
    env.store.update_job(job_id,state='uploading')
    response=env.client.post(f'/v1/nodes/jobs/{job_id}/drive/token',headers=env.auth)
    assert response.json()=={'accessToken':'access-from-refresh'}
    assert b'private-refresh' not in env.client.get('/v1/nodes/jobs',headers=env.auth).content


def test_expired_lease_requeues_and_node_drops_its_copy(env):
    job_id=env.add_job()
    env.node.tick()
    env.store.update_job(job_id,lease_until=time.time()-1)
    env.worker.tick()
    job=env.store.job(job_id)
    assert job['state']=='queued' and job['node'] is None and job['torrent_id'] is None and '离线' in job['error']
    # The node removes the copy it no longer holds before claiming the requeued job afresh.
    env.node.tick()
    assert [row['id'] for row in env.rpc.rows]==[2]
    assert ('torrent-remove',{'ids':[1],'delete-local-data':True}) in env.rpc.calls
    assert env.store.job(job_id)['state']=='downloading'
    nodes.remove(env.store,'node-1')
    env.worker.tick()
    assert env.store.job(job_id)['node'] is None
    assert env.client.get('/v1/nodes/jobs',headers=env.auth).status_code==401


def test_user_actions_reach_the_node(env):
    job_id=env.add_job()
    env.node.tick()
    env.node.tick()
    assert env.client.post(f'/v1/jobs/{job_id}/actions',headers=env.user,json={'action':'pause'}).status_code==200
    env.node.tick()
    assert env.store.job(job_id)['state']=='paused' and ('torrent-stop',{'ids':[1]}) in env.rpc.calls
    assert env.client.post(f'/v1/jobs/{job_id}/actions',headers=env.user,json={'action':'resume'}).status_code==200
    env.node.tick()
    assert env.store.job(job_id)['state']=='downloading'
    assert env.client.post(f'/v1/jobs/{job_id}/actions',headers=env.user,json={'action':'cancel'}).status_code==200
    env.node.tick()
    job=env.store.job(job_id)
    assert job['state']=='cancelled' and job['cleaned']==1 and job['node'] is None
    assert env.rpc.rows==[] and not (env.node_dir/job_id).exists()


def test_quota_is_enforced_centrally_when_node_reports_size(env):
    job_id=env.add_job()
    env.store.set_quota('alpha',3,None)
    env.node.tick()
    env.node.tick()
    job=env.store.job(job_id)
    assert job['state']=='failed' and '单任务上限' in job['error']
    assert ('torrent-stop',{'ids':[1]}) in env.rpc.calls
    assert ('torrent-set',{'ids':[1],'downloadLimited':False}) not in env.rpc.calls


def test_account_deletion_waits_for_node_to_release_jobs(env):
    job_id=env.add_job()
    env.node.tick()
    assert env.client.post('/v1/account/delete',headers=env.user).status_code==202
    env.worker.tick()
    assert env.store.user('alpha') is not None
    env.node.tick()
    assert env.store.job(job_id)['node'] is None and env.rpc.rows==[]
    env.worker.tick()
    assert env.store.user('alpha') is None and env.store.job(job_id) is None


def test_admin_registers_lists_and_removes_nodes(env,capsys,monkeypatch):
    from drivecinema import admin
    for key,value in dict(DRIVECINEMA_DATA_DIR=str(env.store.settings.data_dir),DRIVECINEMA_DOWNLOAD_DIR=str(env.store.settings.download_dir),
                          DRIVECINEMA_ENCRYPTION_KEY=env.store.settings.encryption_key).items():
        monkeypatch.setenv(key,value)
    admin.main(['--env','/nonexistent','node-add','vps-1','--slots','3'])
    token=capsys.readouterr().out.strip().split('=',1)[1]
    assert nodes.authenticate(env.store,token)['slots']==3
    assert token.encode() not in env.store.path.read_bytes()
    admin.main(['--env','/nonexistent','node-remove','vps-1'])
    assert nodes.authenticate(env.store,token) is None and 'node-1' in capsys.readouterr().out


def test_deleting_a_node_job_releases_it_and_the_node_drops_its_copy(env):
    job_id=env.add_job()
    env.node.tick()
    assert ('torrent-set',{'ids':[1],'downloadLimited':True,'downloadLimit':1}) in env.rpc.calls
    assert env.store.job(job_id)['node'] and env.rpc.rows
    env.store.save_upload(job_id,'movie.mkv','remote-1',5,session='https://www.googleapis.com/upload/s',offset=2)
    env.store.save_folder(job_id,'/','folder-1')
    response=env.client.post('/v1/jobs/'+job_id+'/actions',headers=env.user,json={'action':'delete'})
    assert response.status_code==200
    job=env.store.job(job_id)
    assert job['deleted']==1 and job['node'] is not None and job['cleaned']==0 and job['state']=='cancelled'
    assert env.client.get('/v1/jobs',headers=env.user).json()['jobs']==[]
    env.worker.tick()
    env.node.tick()
    job=env.store.job(job_id)
    assert env.rpc.rows==[] and not (env.node_dir/job_id).exists()
    assert job['node'] is None and job['cleaned']==1
    assert env.store.upload(job_id,'movie.mkv') is None
    assert env.store.folder(job_id,'/') is None


def test_deleting_uploaded_node_job_waits_for_node_before_account_deletion_and_skips_verify(env):
    job_id=env.add_job()
    env.node.tick()
    env.node.tick()
    env.rpc.finish()
    env.node.tick()
    env.node.uploads[job_id].result()
    assert env.store.job(job_id)['state']=='uploaded' and env.store.upload(job_id,'movie.mkv') is not None
    # Simulate the Drive file already trashed so verify() would fail if called on a deleted job.
    class BrokenVerify(DriveFake):
        def verify(self,*args): raise AssertionError('verify must not run for deleted job')
    env.node.uploaders=BrokenVerify
    assert env.client.post('/v1/jobs/'+job_id+'/actions',headers=env.user,json={'action':'delete'}).status_code==200
    assert env.client.post('/v1/account/delete',headers=env.user).status_code==202
    # Central worker must wait until the node deletes its local copy.
    env.worker.tick()
    assert env.store.user('alpha') is not None and env.store.job(job_id)['node'] is not None
    env.node.tick()
    assert env.rpc.rows==[] and not (env.node_dir/job_id).exists()
    assert env.store.job(job_id)['node'] is None and env.store.job(job_id)['cleaned']==1
    assert env.store.upload(job_id,'movie.mkv') is None and env.store.folder(job_id,'/') is None
    env.worker.tick()
    assert env.store.user('alpha') is None and env.store.job(job_id) is None


def test_deleted_node_job_lease_expiry_purges_uploads_and_folders(env):
    job_id=env.add_job()
    env.node.tick()
    env.store.save_upload(job_id,'movie.mkv','remote-1',5,offset=1)
    env.store.save_folder(job_id,'/','folder-1')
    assert env.client.post('/v1/jobs/'+job_id+'/actions',headers=env.user,json={'action':'delete'}).status_code==200
    env.store.update_job(job_id,lease_until=time.time()-1)
    env.worker.tick()
    job=env.store.job(job_id)
    assert job['node'] is None and job['cleaned']==1
    assert env.store.upload(job_id,'movie.mkv') is None and env.store.folder(job_id,'/') is None


def test_node_prune_waits_while_upload_is_busy(env):
    from concurrent.futures import Future
    job_id=env.add_job()
    env.node.tick()
    path=env.node_dir/job_id
    path.mkdir(parents=True,exist_ok=True); (path/'movie.mkv').write_bytes(b'abc')
    future=Future()
    env.node.uploads[job_id]=future
    env.node.listing=env.rpc.torrents()
    env.node.prune(set())
    assert job_id in env.node.cancelled
    assert len(env.rpc.rows)==1 and path.exists()
    assert not any(m=='torrent-remove' for m,_ in env.rpc.calls)
    future.set_result(None)
    env.node.listing=env.rpc.torrents()
    env.node.prune(set())
    assert env.rpc.rows==[] and not path.exists()


def test_node_transient_control_error_does_not_fail_jobs_and_paused_stays_paused(env,monkeypatch):
    import httpx
    from drivecinema.rpc import ServiceError
    job_id=env.add_job()
    env.node.tick()
    env.node.tick()
    # One transient HTTP error during sync must not mark downloading job failed or stop its torrent.
    original_request=env.node.control.client.request
    failed_once=[False]
    def flaky(method,url,**kwargs):
        if '/sync' in url and not failed_once[0]:
            failed_once[0]=True
            raise httpx.ConnectError('transient')
        return original_request(method,url,**kwargs)
    monkeypatch.setattr(env.node.control.client,'request',flaky)
    env.node.tick()
    assert env.store.job(job_id)['state']=='downloading'
    assert not any(m=='torrent-stop' for m,_ in env.rpc.calls)
    # Pause the job, then simulate a non-control error in step -> must report 'error', not 'failed'.
    assert env.client.post('/v1/jobs/'+job_id+'/actions',headers=env.user,json={'action':'pause'}).status_code==200
    env.node.tick()
    assert env.store.job(job_id)['state']=='paused'
    monkeypatch.setattr(env.node,'step',lambda job: (_ for _ in ()).throw(ServiceError('paused glitch')))
    env.node.run(env.client.get('/v1/nodes/jobs',headers=env.auth).json()['jobs'][0])
    job=env.store.job(job_id)
    assert job['state']=='paused' and 'paused glitch' in job['error']


def test_node_stops_torrent_before_failing_on_unsafe_path_or_rpc_error(env):
    job_id=env.add_job()
    env.node.tick()
    env.rpc.rows[0]['files']=[dict(name='../escape.mkv',length=5,bytesCompleted=0)]
    env.node.tick()
    job=env.store.job(job_id)
    assert job['state']=='failed' and '不安全' in job['error']
    assert ('torrent-stop',{'ids':[1]}) in env.rpc.calls


def test_node_does_not_restart_upload_when_background_upload_already_finished(env):
    job_id=env.add_job()
    env.node.tick()
    env.node.tick()
    env.rpc.finish()
    env.store.update_job(job_id,state='uploading')
    stale_snapshot=env.client.get('/v1/nodes/jobs',headers=env.auth).json()['jobs'][0]
    assert stale_snapshot['state']=='uploading'
    # Simulate background upload finishing with a real Drive failure before step() runs on stale_snapshot.
    env.store.update_job(job_id,state='failed',error='Drive 空间不足')
    started=[]
    env.node.start_upload=lambda jid,t: started.append(jid)
    env.node.listing=env.rpc.torrents()
    env.node.run(stale_snapshot)
    assert started==[]
    assert env.store.job(job_id)['state']=='failed' and env.store.job(job_id)['error']=='Drive 空间不足'


def test_node_uploaded_event_does_not_override_pending_cancel(env):
    job_id=env.add_job()
    env.node.tick()
    env.node.tick()
    env.store.update_job(job_id,state='uploading')
    assert env.client.post('/v1/jobs/'+job_id+'/actions',headers=env.user,json={'action':'cancel'}).status_code==200
    # Background upload reports uploaded while cancel is pending.
    resp=env.client.post(f'/v1/nodes/jobs/{job_id}/sync',headers=env.auth,json={'event':'uploaded'})
    assert resp.status_code==200
    job=env.store.job(job_id)
    assert job['state']=='uploading' and job['action']=='cancel'
    # Next node tick cancels and removes local files without verifying Drive.
    env.node.tick()
    job=env.store.job(job_id)
    assert job['state']=='cancelled' and job['action'] is None and job['cleaned']==1 and job['node'] is None
    assert env.rpc.rows==[]


def test_node_verify_failure_backs_off_cleanup_at(env):
    from drivecinema.rpc import ServiceError
    job_id=env.add_job()
    env.node.tick(); env.node.tick()
    env.rpc.finish(); env.node.tick()
    env.node.uploads[job_id].result()
    calls=[]
    class FailingVerify(DriveFake):
        def verify(self,*args):
            calls.append(args)
            raise ServiceError('Drive 文件已被移到回收站')
    env.node.uploaders=FailingVerify
    env.store.update_job(job_id,cleanup_at=time.time()-1)
    env.node.tick()
    assert len(calls)==1
    job=env.store.job(job_id)
    assert job['state']=='uploaded' and job['cleaned']==0 and job['cleanup_at']>time.time()+3000
    assert '回收站' in job['error']
    env.node.tick()
    assert len(calls)==1


def test_node_slots_and_pending_resume_retry_limits(tmp_path):
    env=build(tmp_path,active_per_user=2)
    # Replace node-1 with a 1-slot node to test node['slots'] enforcement independently of active_per_user.
    with env.store.connect() as db:
        db.execute("UPDATE nodes SET slots=1 WHERE name='node-1'")
    j1=env.client.post('/v1/jobs',headers=env.user,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+'1'*40}).json()['id']
    j2=env.client.post('/v1/jobs',headers=env.user,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+'2'*40}).json()['id']
    j3=env.client.post('/v1/jobs',headers=env.user,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+'3'*40}).json()['id']
    with env.store.connect() as db:
        node_id=db.execute("SELECT id FROM nodes WHERE name='node-1'").fetchone()['id']
    lease=time.time()+120
    env.store.update_job(j1,node=node_id,lease_until=lease,state='paused')
    env.store.update_job(j2,node=node_id,lease_until=lease,state='paused')
    # Resuming j1 occupies the node's sole slot while pending; j2 resume and j3 claim must wait.
    assert env.client.post(f'/v1/jobs/{j1}/actions',headers=env.user,json={'action':'resume'}).status_code==200
    assert env.client.post(f'/v1/jobs/{j2}/actions',headers=env.user,json={'action':'resume'}).status_code==429
    with env.store.connect() as db:
        node_row=dict(db.execute("SELECT * FROM nodes WHERE name='node-1'").fetchone())
    assert nodes.claim(env.store,env.store.settings,node_row,10**9) is None
    # Failed job on the 1-slot node cannot retry while j1 holds the slot.
    env.store.update_job(j2,state='failed')
    assert env.client.post(f'/v1/jobs/{j2}/actions',headers=env.user,json={'action':'retry'}).status_code==429
    # Once j1 is downloading with a pending pause, j2 CAN retry.
    env.store.update_job(j1,state='downloading',action='pause')
    assert env.client.post(f'/v1/jobs/{j2}/actions',headers=env.user,json={'action':'retry'}).status_code==200
    env.node.pool.shutdown(wait=True)


def test_released_preserves_failed_error_keeps_quota_and_resets_local_disk_need(tmp_path,monkeypatch):
    import shutil
    env=build(tmp_path,active_global=1)
    try:
        # Fill central's 1 local slot so the node claims job_id, then free it later to test local retry.
        blocker=env.client.post('/v1/jobs',headers=env.user,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+'9'*40}).json()['id']
        env.store.update_job(blocker,state='downloading')
        job_id=env.add_job()
        env.node.tick()
        env.rpc.rows[0]['files'][0]['length']=500
        env.rpc.rows[0]['files'][0]['bytesCompleted']=400
        env.node.tick()
        # Fail the job with a specific reason, then expire the node lease.
        env.store.update_job(job_id,state='failed',error='任务超过此账号的单任务上限，已暂停。',lease_until=time.time()-1)
        env.worker.tick()
        job=env.store.job(job_id)
        assert job['state']=='failed' and job['node'] is None
        assert job['error']=='任务超过此账号的单任务上限，已暂停。'
        assert job['downloaded']==0 and job['prior_downloaded']==400
        assert env.client.get('/v1/jobs',headers=env.user).json()['quota']['monthlyUsedBytes']==400
        # Free the central slot; retrying locally must need the full 500 bytes (not 500-400=100).
        env.store.update_job(blocker,state='cancelled',cleaned=1)
        monkeypatch.setattr(shutil,'disk_usage',lambda path: SimpleNamespace(free=300))
        assert env.client.post(f'/v1/jobs/{job_id}/actions',headers=env.user,json={'action':'retry'}).status_code==507
        monkeypatch.setattr(shutil,'disk_usage',lambda path: SimpleNamespace(free=600))
        assert env.client.post(f'/v1/jobs/{job_id}/actions',headers=env.user,json={'action':'retry'}).status_code==200

        # Also verify active downloading job retains downloaded bytes for quota after lease expiry + delete.
        j2=env.client.post('/v1/jobs',headers=env.user,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+'c'*40}).json()['id']
        env.store.update_job(j2,node='node-gone',state='downloading',total=600,downloaded=350,lease_until=time.time()-1)
        nodes.expire(env.store,env.store.settings)
        assert env.store.job(j2)['state']=='queued' and env.store.job(j2)['downloaded']==0 and env.store.job(j2)['prior_downloaded']==350
        assert env.client.post(f'/v1/jobs/{j2}/actions',headers=env.user,json={'action':'delete'}).status_code==200
        # job_id is still failed with pending retry (prior=400), j2 is cancelled (prior=350).
        assert env.client.get('/v1/jobs',headers=env.user).json()['quota']['monthlyUsedBytes']==400+350
    finally:
        env.node.pool.shutdown(wait=True)


def test_node_claim_accounts_for_paused_job_disk_reservation(env):
    j1=env.add_job()
    j2=env.client.post('/v1/jobs',headers=env.user,json={'clientRequestID':str(uuid.uuid4()),'kind':'magnet','source':'magnet:?xt=urn:btih:'+'d'*40}).json()['id']
    with env.store.connect() as db:
        node_row=dict(db.execute("SELECT * FROM nodes WHERE name='node-1'").fetchone())
    # j1 is paused on node-1 with 900_000 bytes still remaining to download.
    env.store.update_job(j1,node=node_row['id'],lease_until=time.time()+120,state='paused',total=1_000_000,downloaded=100_000)
    # Node reports 1_500_000 free; after reserving 900_000 for j1, only 600_000 remains < max_task_bytes (1 MiB).
    assert nodes.claim(env.store,env.store.settings,node_row,1_500_000) is None
    # With 2_000_000 free, 2_000_000 - 900_000 >= 1 MiB -> j2 can be claimed.
    claimed=nodes.claim(env.store,env.store.settings,node_row,2_000_000)
    assert claimed is not None and claimed['id']==j2


def test_readding_same_torrent_after_node_failure_cleans_old_node_copy(env):
    j1=env.add_job()
    env.node.tick()
    # Mark j1 failed on node with same info hash as MAGNET.
    env.store.update_job(j1,state='failed',error='下载失败',torrent_hash='a'*40)
    j2=env.add_job()
    assert env.store.job(j1)['action']=='cleanup'
    # On the next tick, node cleans j1 first and then claims j2 cleanly.
    env.node.tick()
    old=env.store.job(j1)
    assert old['state']=='failed' and old['cleaned']==1 and old['node'] is None and old['error']=='下载失败'
    new=env.store.job(j2)
    assert new['state']=='downloading' and new['node'] is not None
