import hashlib
import json
import mimetypes
from urllib.parse import urlparse
import httpx
from google.oauth2 import id_token
from google.auth.transport.requests import Request
from .rpc import ServiceError

DRIVE_FILE_SCOPE = 'https://www.googleapis.com/auth/drive.file'


class GoogleOAuth:
    def __init__(self, settings, client=None, verifier=None):
        self.client = client or httpx.Client(timeout=30,follow_redirects=False)
        self.verifier = verifier or id_token.verify_oauth2_token
        self.web = None
        if settings.oauth_file and settings.oauth_file.exists():
            value = json.loads(settings.oauth_file.read_text())
            self.web = value.get('web')
            if not self.web or not self.web.get('client_secret') or not self.web.get('client_id','').endswith('.apps.googleusercontent.com'):
                raise RuntimeError('Google OAuth file must contain a Web application client.')

    def exchange(self, code):
        if not self.web:
            raise ServiceError('服务器尚未配置 Google Web OAuth 客户端。')
        try:
            response = self.client.post('https://oauth2.googleapis.com/token',data={
                'code':code,'client_id':self.web['client_id'],'client_secret':self.web['client_secret'],
                'redirect_uri':'','grant_type':'authorization_code',
            })
            if response.status_code != 200:
                raise ServiceError('Google 授权码已过期或不匹配，请重新授权。')
            value = response.json()
            claims = self.verifier(value['id_token'],Request(),audience=self.web['client_id'])
            if claims.get('iss') not in ('accounts.google.com','https://accounts.google.com') or not claims.get('sub'):
                raise ValueError()
            if not {DRIVE_FILE_SCOPE,'https://www.googleapis.com/auth/drive'}.intersection(value.get('scope','').split()):
                raise ServiceError('尚未授予 Drive 文件写入权限，请重新授权。')
            email = claims.get('email') if claims.get('email_verified') else None
            return claims['sub'],value.get('refresh_token'),value['access_token'],email
        except (httpx.HTTPError,ValueError,KeyError):
            raise ServiceError('Google 授权验证失败，请重新授权。') from None

    def refresh(self, refresh_token):
        if not self.web:
            raise ServiceError('服务器尚未配置 Google OAuth。')
        try:
            response = self.client.post('https://oauth2.googleapis.com/token',data={
                'client_id':self.web['client_id'],'client_secret':self.web['client_secret'],
                'refresh_token':refresh_token,'grant_type':'refresh_token',
            })
            if response.status_code != 200:
                raise ServiceError('Drive 离线授权已失效，请在 App 重新授权。')
            return response.json()['access_token']
        except (httpx.HTTPError,KeyError,ValueError):
            raise ServiceError('Drive 授权刷新失败，请稍后重试。') from None


class DriveUploader:
    def __init__(self, store, oauth, user_id, client=None, access_token=None):
        self.store,self.oauth,self.user_id = store,oauth,user_id
        self.client = client or httpx.Client(timeout=120,follow_redirects=False)
        self.access_token = access_token

    def request(self, method, url, **kwargs):
        parsed = urlparse(url)
        if parsed.scheme != 'https' or parsed.hostname != 'www.googleapis.com' or parsed.username or parsed.password:
            raise ServiceError('Drive 返回了不可信的上传地址。')
        if not self.access_token:
            self.access_token = self.fresh_token()
        original_headers = kwargs.pop('headers',{})
        for attempt in range(2):
            try:
                response = self.client.request(method,url,headers={
                    'Authorization':'Bearer '+self.access_token, **original_headers
                },**kwargs)
            except httpx.HTTPError:
                raise ServiceError('Drive 上传网络中断，保留进度，可重试。') from None
            if response.status_code == 401 and attempt == 0:
                self.access_token = self.fresh_token()
                continue
            if response.status_code not in (200,201,204,308,404):
                raise ServiceError('Drive 请求失败（HTTP %d），请检查授权、空间或配额后重试。' % response.status_code)
            return response
        raise ServiceError('Drive 授权已失效。')

    def fresh_token(self):
        user = self.store.user(self.user_id)
        if not user:
            raise ServiceError('Drive 授权不存在，请重新授权。')
        return self.oauth.refresh(self.store.decrypt(user['refresh']))

    @staticmethod
    def marker(job,path):
        return {'drivecinemaJob':job,'drivecinemaPath':hashlib.sha256(path.encode()).hexdigest()}

    def find_marker(self, props, allow_multiple=False):
        query = 'trashed = false and ' + ' and '.join("appProperties has { key='%s' and value='%s' }" % (k,v) for k,v in props.items())
        response = self.request('GET','https://www.googleapis.com/drive/v3/files',params={'q':query,'fields':'files(id)','pageSize':10})
        rows = response.json().get('files',[])
        if len(rows) > 1 and not allow_multiple:
            raise ServiceError('Drive 中存在重复任务标识，请管理员核对。')
        return rows[0]['id'] if rows else None

    def create(self, name, parent, props, folder=False):
        found = self.find_marker(props)
        if found:
            return found
        body = {'name':name,'appProperties':props}
        if parent:
            body['parents'] = [parent]
        if folder:
            body['mimeType'] = 'application/vnd.google-apps.folder'
        response = self.request('POST','https://www.googleapis.com/drive/v3/files',json=body,params={'fields':'id'})
        if response.status_code not in (200,201):
            raise ServiceError('无法创建 Drive 任务目录。')
        return response.json()['id']

    def root(self):
        user = self.store.user(self.user_id)
        if user['drive_root']:
            return user['drive_root']
        root = self.create('DriveCinema 下载',None,{'drivecinemaRoot':'v1'},folder=True)
        self.store.set_root(self.user_id,root)
        return root

    def folder(self, job, path, name, parent, series=False):
        cached = self.store.folder(job,path)
        if cached:
            return cached
        props = self.marker(job,'folder:'+path)
        if path == '/' and parent and series:
            from .paths import series_key
            key = series_key(name)
            if key:
                series_prop = {'drivecinemaSeries': hashlib.sha256(f'{parent}:{key}'.encode()).hexdigest()}
                existing = self.find_marker(series_prop, allow_multiple=True)
                if existing:
                    self.store.save_folder(job,path,existing)
                    return existing
                props = {**props, **series_prop}
        value = self.create(name,parent,props,folder=True)
        self.store.save_folder(job,path,value)
        return value

    def verify(self, remote, size, checksum):
        response = self.request('GET','https://www.googleapis.com/drive/v3/files/'+remote,
                                params={'fields':'id,size,md5Checksum,trashed'})
        if response.status_code != 200:
            raise ServiceError('Drive 上传文件未找到，保留服务器副本。')
        data = response.json()
        if data.get('trashed') or int(data.get('size',-1)) != size or data.get('md5Checksum') != checksum:
            raise ServiceError('Drive 大小或校验值不一致，保留服务器副本。')

    def upload_file(self, job_id, relative, path, parent, progress, cancelled):
        size = path.stat().st_size
        checksum = hashlib.md5()
        with path.open('rb') as stream:
            while chunk := stream.read(4*1024**2):
                if cancelled():
                    raise ServiceError('任务已取消。')
                checksum.update(chunk)
        digest = checksum.hexdigest()
        if cancelled():
            raise ServiceError('任务已取消。')
        entry = self.store.upload(job_id,relative)
        if not entry:
            remote = self.create(path.name,parent,self.marker(job_id,'file:'+relative))
            self.store.save_upload(job_id,relative,remote,size,md5=digest)
            entry = self.store.upload(job_id,relative)
        if entry['size'] != size or entry['md5'] != digest:
            raise ServiceError('服务器文件已改变，不能沿用原上传进度。')
        if entry['verified']:
            self.verify(entry['remote_id'],size,digest)
            return
        remote = entry['remote_id']
        mime = mimetypes.guess_type(path.name)[0] or 'application/octet-stream'
        session = self.store.decrypt(entry['session']) if entry['session'] else None
        offset = 0
        if size == 0:
            self.request('PATCH','https://www.googleapis.com/upload/drive/v3/files/'+remote,
                         params={'uploadType':'media'},content=b'',headers={'Content-Type':mime})
        else:
            if session:
                status = self.request('PUT',session,content=b'',headers={'Content-Range':'bytes */%d' % size})
                if status.status_code == 404:
                    session = None
                elif status.status_code in (200,201):
                    offset = size
                elif status.status_code == 308:
                    offset = self.offset(status,size)
            if not session:
                initiated = self.request('PATCH','https://www.googleapis.com/upload/drive/v3/files/'+remote,
                                         params={'uploadType':'resumable'},json={},headers={
                                             'X-Upload-Content-Type':mime,'X-Upload-Content-Length':str(size)})
                session = initiated.headers.get('Location')
                if not session:
                    raise ServiceError('Drive 没有返回断点上传地址。')
                self.store.save_upload(job_id,relative,remote,size,session=session,offset=0)
            with path.open('rb') as stream:
                while offset < size:
                    if cancelled():
                        raise ServiceError('任务已取消。')
                    stream.seek(offset)
                    chunk = stream.read(min(4*1024**2,size-offset))
                    if not chunk:
                        raise ServiceError('服务器文件读取不完整。')
                    response = self.request('PUT',session,content=chunk,headers={
                        'Content-Type':mime,'Content-Range':'bytes %d-%d/%d' % (offset,offset+len(chunk)-1,size)})
                    if response.status_code in (200,201):
                        offset = size
                    elif response.status_code == 308:
                        confirmed = self.offset(response,size)
                        if confirmed <= offset or confirmed > offset+len(chunk):
                            raise ServiceError('Drive 上传确认范围无效，请重试。')
                        offset = confirmed
                    else:
                        raise ServiceError('Drive 上传会话已失效，请重试。')
                    self.store.save_upload(job_id,relative,remote,size,offset=offset)
                    progress()
        self.verify(remote,size,digest)
        self.store.save_upload(job_id,relative,remote,size,offset=size,verified=1)
        progress()

    @staticmethod
    def offset(response,size):
        value = response.headers.get('Range','')
        if not value:
            return 0
        import re
        match = re.fullmatch(r'bytes=0-(\d+)',value)
        offset = int(match[1])+1 if match else -1
        if not 0 <= offset <= size:
            raise ServiceError('Drive 上传确认范围无效。')
        return offset
