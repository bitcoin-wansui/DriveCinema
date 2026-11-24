import collections
import logging
import time
import uuid
from threading import Lock, Event, Thread
from contextlib import asynccontextmanager
import asyncio
import fcntl
from .worker import Worker
from fastapi import FastAPI, Header, HTTPException, Request
from pydantic import BaseModel, Field
from .settings import Settings
from .store import Store
from .rpc import TransmissionRPC, ServiceError
from .google_drive import GoogleOAuth, DriveUploader
from . import ai_access, jobs, mcp, nodes


class Authorization(BaseModel):
    serverAuthCode: str = Field(min_length=1,max_length=8192)


class NewJob(BaseModel):
    clientRequestID: uuid.UUID
    kind: str
    source: str = Field(min_length=1,max_length=3*1024**2)


class Action(BaseModel):
    action: str


class TokenRequest(BaseModel):
    label: str = Field(default='AI 助手',min_length=1,max_length=60)


def create_app(settings=None, store=None, rpc=None, oauth=None, uploader_factory=None, run_worker=False):
    settings = settings or Settings.environment()
    store = store or Store(settings)
    rpc = rpc or TransmissionRPC(settings)
    oauth = oauth or GoogleOAuth(settings)
    uploaders = uploader_factory or (lambda user,token=None: DriveUploader(store,oauth,user,access_token=token))
    settings.download_dir.mkdir(parents=True,exist_ok=True)
    transfer_rates = {}
    worker_wakeup = Event()
    worker_state = {'last_tick': None, 'error': None}
    @asynccontextmanager
    async def lifespan(app):
        if not run_worker:
            yield
            return
        stopping = Event()
        lock = (settings.data_dir/'worker.lock').open('w')
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        worker = Worker(store,rpc,oauth,stopping=stopping,rates=transfer_rates)
        def loop():
            run_worker_loop(worker.tick, stopping, worker_wakeup, worker_state)
        thread = Thread(target=loop,name='download-worker',daemon=True)
        thread.start()
        try:
            yield
        finally:
            stopping.set()
            worker_wakeup.set()
            await asyncio.to_thread(thread.join,10)
            worker.pool.shutdown(wait=False,cancel_futures=True)
            lock.close()
    app = FastAPI(title='DriveCinema',docs_url=None,redoc_url=None,lifespan=lifespan)
    app.state.store = store
    app.state.transfer_rates = transfer_rates
    app.state.worker_wakeup = worker_wakeup
    app.include_router(nodes.router(store,settings,oauth,transfer_rates))
    app.include_router(mcp.router(store,settings,transfer_rates,wakeup=worker_wakeup))
    rates = collections.defaultdict(collections.deque)
    rate_lock = Lock()

    def user(authorization):
        token = authorization[7:] if authorization and authorization.startswith('Bearer ') else ''
        identity = store.authenticate(token) if token else None
        if not identity:
            raise HTTPException(401,'云端会话已过期，请重新授权。')
        return identity

    @app.exception_handler(ServiceError)
    async def service_error(request, error):
        from fastapi.responses import JSONResponse
        return JSONResponse(status_code=409,content={'detail':str(error)})

    @app.get('/health')
    def health():
        value = {'status':'ok','googleConfigured':bool(oauth.web)}
        if run_worker:
            last = worker_state['last_tick']
            value['workerLastTickSeconds'] = None if last is None else round(time.time()-last)
            if worker_state['error']:
                value['workerError'] = worker_state['error']
        return value

    @app.get('/v1/config')
    def config():
        return {'configured':bool(oauth.web),'serverClientID':oauth.web['client_id'] if oauth.web else None,
                'maxTaskBytes':settings.max_task_bytes,'seedRetentionHours':settings.retention_hours,
                'seedRatioLimit':settings.seed_ratio_limit,
                'driveRootName':'DriveCinema 下载'}

    @app.post('/v1/auth/google')
    def authorize(body: Authorization, request: Request, x_requested_with: str | None = Header(default=None)):
        if x_requested_with != 'DriveCinema':
            raise HTTPException(400,'缺少 App 请求标识。')
        address = request.client.host if request.client else 'unknown'
        with rate_lock:
            now = time.time()
            while rates[address] and rates[address][0] < now-60:
                rates[address].popleft()
            if len(rates[address]) >= 20:
                raise HTTPException(429,'授权请求过于频繁，请稍后重试。')
            rates[address].append(now)
            if len(rates)>10000:
                for key in list(rates):
                    if not rates[key] or rates[key][-1]<now-60:
                        rates.pop(key,None)
        if not oauth.web:
            raise HTTPException(503,'服务器尚未配置 Google Web OAuth。')
        identity,refresh,access,email = oauth.exchange(body.serverAuthCode)
        previous = store.user(identity)
        if not refresh:
            if not previous:
                raise HTTPException(409,'Google 未返回离线授权，请重新授权或在 Google 账号中移除此 App 授权后再连接。')
            refresh = store.decrypt(previous['refresh'])
        store.set_user(identity,refresh,email=email)
        root = uploaders(identity,access).root()
        token,expires = store.session(identity)
        return {'sessionToken':token,'userID':identity,'driveRootID':root,'expiresAt':expires}

    @app.exception_handler(jobs.JobError)
    async def job_error(request, error):
        from fastapi.responses import JSONResponse
        return JSONResponse(status_code=error.status,content={'detail':error.detail})

    @app.get('/v1/jobs')
    def list_jobs(authorization: str | None = Header(default=None)):
        return jobs.listing(store,settings,transfer_rates,user(authorization))

    @app.post('/v1/jobs',status_code=201)
    def add_job(body: NewJob,authorization: str | None = Header(default=None)):
        return jobs.add(store,settings,user(authorization),str(body.clientRequestID),body.kind,body.source,wakeup=worker_wakeup)

    @app.post('/v1/jobs/{job_id}/actions')
    def job_action(job_id: str,body: Action,authorization: str | None = Header(default=None)):
        return jobs.act(store,settings,transfer_rates,user(authorization),job_id,body.action,wakeup=worker_wakeup)

    # Personal tokens for AI clients using the MCP endpoint; each is shown once and stored hashed.
    @app.get('/v1/ai-tokens')
    def list_ai_tokens(authorization: str | None = Header(default=None)):
        return {'tokens':ai_access.listing(store,user(authorization)),'mcpPath':'/mcp'}

    @app.post('/v1/ai-tokens',status_code=201)
    def create_ai_token(body: TokenRequest,authorization: str | None = Header(default=None)):
        try:
            return ai_access.create(store,user(authorization),body.label)
        except ValueError as error:
            raise HTTPException(400,str(error)) from None
        except ai_access.AccountUnavailable as error:
            raise HTTPException(401,str(error)) from None
        except ai_access.TooManyTokens as error:
            raise HTTPException(429,str(error)) from None

    @app.post('/v1/ai-tokens/{token_id}/revoke')
    def revoke_ai_token(token_id: str,authorization: str | None = Header(default=None)):
        if not ai_access.revoke(store,user(authorization),token_id):
            raise HTTPException(404,'访问令牌不存在。')
        return {'revoked':True}

    @app.post("/v1/account/delete", status_code=202)
    def delete_account(authorization: str | None = Header(default=None)):
        from .deletion import request_deletion
        identity = user(authorization)
        request_deletion(store, identity)
        worker_wakeup.set()
        return {"accepted": True}

    return app


def run_worker_loop(tick, stopping, wakeup, state, interval=5):
    """Runs `tick` until stopped. A failing round is logged and retried on the next one, so a
    transient error (e.g. a locked database) never ends the worker while the API keeps answering."""
    log = logging.getLogger('drivecinema.worker')
    while not stopping.is_set():
        wakeup.clear()
        try:
            tick()
            state['last_tick'] = time.time()
            state['error'] = None
        except Exception as error:
            state['error'] = f'{type(error).__name__}: {error}'[:300]
            log.exception('Worker round failed; retrying')
        if not stopping.is_set():
            wakeup.wait(interval)


# The systemd API process supplies environment settings. Test clients use create_app directly.
def app_factory():
    return create_app(run_worker=True)
