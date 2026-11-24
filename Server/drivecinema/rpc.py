import threading
import httpx


class ServiceError(Exception):
    pass


# What deciding whether a torrent has seeded its share needs, without the file lists.
SEED_FIELDS = ['id','hashString','downloadDir','uploadedEver','downloadedEver','sizeWhenDone','isFinished']


def seeded(torrent, ratio):
    """Whether a torrent has uploaded `ratio` times what it downloads, or Transmission stopped it for that."""
    if ratio <= 0:
        return False
    if torrent.get('isFinished'):
        return True
    # Until a download completes, its share is measured against the whole torrent.
    baseline = max(int(torrent.get('downloadedEver') or 0), int(torrent.get('sizeWhenDone') or 0))
    return baseline > 0 and int(torrent.get('uploadedEver') or 0) >= ratio*baseline


def limit_seeding(rpc, torrent_id, ratio):
    """Have Transmission stop the torrent at the ratio itself, whether or not this service is running."""
    if ratio > 0:
        rpc.call('torrent-set',{'ids':[torrent_id],'seedRatioMode':1,'seedRatioLimit':ratio})


class TransmissionRPC:
    fields = ['id','name','hashString','status','percentDone','leftUntilDone','totalSize','downloadedEver',
              'downloadDir','metadataPercentComplete','files','error','errorString','rateDownload',
              'uploadedEver','sizeWhenDone','isFinished']

    def __init__(self, settings, client=None):
        self.url = settings.rpc_url
        self.client = client or httpx.Client(timeout=30, follow_redirects=False,
                                             auth=(settings.rpc_user,settings.rpc_password), trust_env=False)
        self.session_id = ''
        self.lock = threading.Lock()

    def call(self, method, arguments=None):
        with self.lock:
            for attempt in range(2):
                try:
                    response = self.client.post(self.url, json={'method':method,'arguments':arguments or {}},
                                                headers={'X-Transmission-Session-Id':self.session_id})
                except httpx.HTTPError:
                    raise ServiceError('Transmission 暂时无法连接。') from None
                if response.status_code == 409 and attempt == 0:
                    value = response.headers.get('X-Transmission-Session-Id')
                    if not value:
                        raise ServiceError('Transmission 没有返回会话标识。')
                    self.session_id = value
                    continue
                if response.status_code in (401,403):
                    raise ServiceError('Transmission 凭据无效、访问受限或登录已锁定，请管理员检查。')
                if response.status_code != 200:
                    raise ServiceError('Transmission 请求失败，请稍后重试。')
                try:
                    value = response.json()
                    if value['result'] != 'success':
                        raise ServiceError('Transmission 拒绝了任务操作。')
                    return value.get('arguments',{})
                except (KeyError,ValueError):
                    raise ServiceError('Transmission 返回了无效响应。') from None
            raise ServiceError('Transmission 会话握手失败。')

    def torrents(self, ids=None):
        args = {'fields':self.fields}
        if ids is not None:
            args['ids'] = ids
        return self.call('torrent-get',args).get('torrents',[])

    def owned(self, job, path):
        if job['torrent_id'] is None:
            return None
        rows = self.torrents([job['torrent_id']])
        row = rows[0] if rows else None
        if row and (row['downloadDir'] != str(path) or row['hashString'] != job['torrent_hash']):
            raise ServiceError('任务的服务器归属已改变，已停止操作。')
        return row
