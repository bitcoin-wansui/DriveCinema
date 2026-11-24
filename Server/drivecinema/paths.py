import hashlib
from pathlib import Path, PurePosixPath
from urllib.parse import parse_qs, urlparse
import base64
import re
from .rpc import ServiceError


def content_name(value):
    if not isinstance(value, str):
        return None
    value = re.sub(r'[\x00-\x1f\x7f]', ' ', value).strip()
    if not value or re.fullmatch(r'(?:[0-9a-fA-F]{40}|[A-Za-z2-7]{32})', value):
        return None
    return value[:512]


def source_name(kind, source):
    if kind == 'magnet':
        names = parse_qs(urlparse(source).query).get('dn', [])
        return next((name for value in names if (name := content_name(value))), '等待获取任务名称')
    try:
        info = bdecode(base64.b64decode(source, validate=True))[b'info']
        return content_name(info.get(b'name.utf-8', info[b'name']).decode('utf8')) or '等待获取任务名称'
    except (ValueError, KeyError, TypeError, UnicodeError, IndexError, RecursionError):
        return '等待获取任务名称'


def validate_paths(files):
    paths = []
    for file in files:
        name = file['name']
        if not isinstance(name,str) or not name or '\\' in name or '\x00' in name or name.startswith('/'):
            raise ServiceError('种子包含不安全的文件路径。')
        parts = name.split('/')
        if any(part in ('','.','..') for part in parts):
            raise ServiceError('种子包含不安全的文件路径。')
        if not isinstance(file.get('length'),int) or isinstance(file.get('length'),bool) or file['length'] < 0:
            raise ServiceError('种子文件长度无效。')
        paths.append(PurePosixPath(name))
    if not paths or len(paths) > 10000 or len(set(paths)) != len(paths):
        raise ServiceError('种子文件列表为空、重复或过大。')
    return paths


VIDEO_SUFFIXES = {'.mp4', '.mkv', '.mov', '.m4v', '.avi', '.ts', '.webm', '.wmv', '.flv'}

_METADATA_BRACKET_RE = re.compile(
    r'^(?:(?:19|20)\d{2}(?:[年.\-_/\s]*\d{1,2}月?(?:新?番)?)?|\d{1,2}月新?番|'
    r'国漫|日漫|美剧|日剧|韩剧|国产剧|英剧|番剧|动画|劇場版|剧场版|电影|连载|完结|'
    r'2160p|1080p|720p|480p|4k|x264|x265|hevc|avc|aac|flac|web-?dl|webrip|bdrip|bluray|remux|'
    r'10bit|8bit|hdr|dv|gb|big5|chs|cht|mp4|mkv|baha|bilibili|cr|nf|amzn|dsnp|'
    r'简繁.*|简日.*|双语.*|内封.*|内嵌.*|中字.*|国语.*|粤语.*|GB_.*|BIG5_.*|\d{3,4}[xX]\d{3,4})$',
    re.IGNORECASE,
)
_EPISODE_BRACKET_RE = re.compile(
    r'^(?:(?:S\d{1,2}[ ._-]*)?E(?:P)?[ ._-]*\d{1,4}(?:v\d+)?|'
    r'第\s*[0-9零〇一二两三四五六七八九十百]{1,6}\s*[集话話期回]|'
    r'\d{1,3}(?:v\d+)?(?:[ _.-]*(?:END|完))?)$',
    re.IGNORECASE,
)


def series_folder_name(raw):
    if not isinstance(raw, str):
        return None
    title = raw.strip()
    for suffix in VIDEO_SUFFIXES:
        if title.lower().endswith(suffix) and len(title) > len(suffix):
            title = title[:-len(suffix)]
            break
    leading_re = re.compile(r'^\s*(?:\[([^\]]+)\]|【([^】]+)】)\s*(?:★[^★]+★\s*)?')
    has_group = False
    extracted = []
    while match := leading_re.match(title):
        inside = (match.group(1) or match.group(2) or '').strip()
        remainder = title[match.end():]
        if not has_group:
            has_group = True
            title = remainder
            continue
        if _EPISODE_BRACKET_RE.match(inside):
            break
        if _METADATA_BRACKET_RE.match(inside):
            title = remainder
            continue
        if remainder.lstrip().startswith(('[', '【')):
            extracted.append(inside)
            title = remainder
            continue
        break
    if extracted:
        chosen = next((x for x in extracted if not _METADATA_BRACKET_RE.match(x)), extracted[0])
        title = f'{chosen} {title}'
    padded = f' {title} '
    ep_patterns = [
        (r'(?:^|[._\s\[\(（-]|(?<=[^A-Za-z0-9]))S\d{1,2}[ ._-]*E(?:P)?\d{1,4}(?:v\d+)?(?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))', padded),
        (r'(?:\b|[._\s-])\d{1,2}x\d{1,3}(?:v\d+)?(?:\b|[._\s-])', padded),
        (r'[._\s\[\(（-]*第\s*(?:[0-9]{1,4}|[零〇一二两三四五六七八九十百]{1,6})\s*[集话話期回](?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))', padded),
        (r'(?:^|[._\s\[\(（-]|(?<=[^A-Za-z0-9]))(?:EP[ ._-]*\d{1,4}|E\d{2,3})(?:v\d+)?(?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))', padded),
    ]
    matched_prefix = None
    for pattern, source in ep_patterns:
        if m := re.search(pattern, source, re.IGNORECASE):
            matched_prefix = source[:m.start()]
            break
    if matched_prefix is None and has_group:
        if m := re.search(r'\s+-\s+\d{1,4}(?:v\d+)?(?=\s|$|\[|【|\()', title, re.IGNORECASE):
            matched_prefix = title[:m.start()]
    if matched_prefix is None:
        if m := re.search(r'\s*(?:\[|【)(\d{1,3})(?:v\d+)?(?:[ _.-]*(?:END|完))?(?:\]|】)(?=\s*(?:\[|【|\(|$))', title, re.IGNORECASE):
            ep_num = int(m.group(1))
            if (has_group or m.start() > 0) and 1 <= ep_num <= 500 and ep_num not in (264, 265, 420, 444, 480, 720):
                matched_prefix = title[:m.start()]
    if matched_prefix is None:
        return None
    title = matched_prefix
    for season_pattern in (
        r'[._\s\[\(（-]*第\s*(?:[0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})\s*季(?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))',
        r'(?:^|[._\s\[\(（-])(?:Season[ ._-]*\d{1,2}|S\d{1,2})(?=$|[._\s\]\)）-])',
    ):
        if m := re.search(season_pattern, title, re.IGNORECASE):
            if title[:m.start()].strip(' ._[]()（）-'):
                title = title[:m.start()]
            break
    for m in re.finditer(r'(?:^|[ ._\[(（-])((?:19|20)\d{2})(?=$|[ ._\])）-])', title):
        if title[:m.start()].strip(' ._[]()（）-'):
            title = title[:m.start()]
            break
    if m := re.search(
        r'(?:^|[ ._\[-])(?:2160p|1080p|720p|480p|4k|bluray|blu-ray|bdrip|brrip|webrip|web-dl|hdtv|x264|x265|h[ .]?264|h[ .]?265|hevc|avc|remux|aac|dts)(?:$|[ ._\]-])',
        title,
        re.IGNORECASE,
    ):
        title = title[:m.start()]
    if ' / ' in title:
        primary = title.split(' / ', 1)[0].strip()
        if primary:
            title = primary
    title = title.replace('.', ' ').replace('_', ' ').strip(' []()（）【】-')
    title = ' '.join(title.split())
    title = re.sub(r'^([\u4e00-\u9fff]{2,})\s*[2-9]$', r'\1', title)
    title = title.replace('/', '_').replace('\\', '_').strip(' .')[:200]
    return title or None


def series_key(name):
    if not isinstance(name, str):
        return ''
    value = series_folder_name(name) or name
    if ' / ' in value:
        value = value.split(' / ', 1)[0].strip() or value
    value = re.sub(
        r'(?:[._\s\[\(（-]*第\s*[0-9零〇一二两三四五六七八九十]{1,3}\s*季|(?:\b|[._\s-])(?:Season[ ._-]*\d{1,2}|S\d{1,2})|(?<=[\u4e00-\u9fff]{2})\s*[2-9])\s*$',
        '',
        value,
        flags=re.IGNORECASE,
    )
    cleaned = ''.join(ch.lower() for ch in value if ch.isalnum())
    return cleaned or name.strip().lower()


_BARE_EPISODE_PATTERNS = (
    re.compile(r'^(?:[\[\(（【]\s*)?S\d{1,2}[ ._-]*E(?:P)?\d{1,4}(?:v\d+)?(?=$|[._\s\]\)）】-]|(?=[^A-Za-z0-9]))', re.IGNORECASE),
    re.compile(r'^(?:[\[\(（【]\s*)?\d{1,2}x\d{1,3}(?:v\d+)?(?=$|[._\s\]\)）】-]|(?=[^A-Za-z0-9]))', re.IGNORECASE),
    re.compile(r'^(?:[\[\(（【]\s*)?第\s*(?:[0-9]{1,4}|[零〇一二两三四五六七八九十百]{1,6})\s*[集话話期回](?=$|[._\s\]\)）】-]|(?=[^A-Za-z0-9]))'),
    re.compile(r'^(?:[\[\(（【]\s*)?(?:EP[ ._-]*\d{1,4}|E\d{1,4})(?:v\d+)?(?=$|[._\s\]\)）】-]|(?=[^A-Za-z0-9]))', re.IGNORECASE),
)
_BARE_NUMBER_RE = re.compile(r'^(?:[\[\(（【]\s*)?(\d{1,3})(?:v\d+)?(?:[ _.-]*(?:END|完))?(?:\s*[\]\)）】])?(?=$|[._\s\[\(（【-])', re.IGNORECASE)


def _is_sample_video(path):
    if any(part.lower() in ('sample', 'samples') for part in path.parts[:-1]):
        return True
    stem = path.stem.strip()
    return bool(re.fullmatch(r'sample\d*', stem, re.IGNORECASE)
                or re.search(r'[._\s\[\(（-]sample\d*(?:[\]\)）])?$', stem, re.IGNORECASE))


def _is_bare_episode_name(raw):
    if not isinstance(raw, str):
        return False
    title = raw.strip()
    for suffix in VIDEO_SUFFIXES:
        if title.lower().endswith(suffix) and len(title) > len(suffix):
            title = title[:-len(suffix)].strip()
            break
    if any(pattern.match(title) for pattern in _BARE_EPISODE_PATTERNS):
        return True
    if match := _BARE_NUMBER_RE.match(title):
        ep_num = int(match.group(1))
        if 1 <= ep_num <= 500 and ep_num not in (264, 265, 420, 444, 480, 720):
            return True
    return False


def upload_plan(name, files):
    """Return (root_folder_name, relative_paths, is_series) for a torrent's files."""
    paths = validate_paths(files)
    roots = {p.parts[0] for p in paths}
    if len(roots) == 1 and all(len(p.parts) > 1 for p in paths):
        root = paths[0].parts[0]
        stripped = [PurePosixPath(*p.parts[1:]) for p in paths]
        series = series_folder_name(root)
        videos = [p for p in stripped if p.suffix.lower() in VIDEO_SUFFIXES]
        main_videos = [p for p in videos if not _is_sample_video(p)]
        if series and main_videos and all(series_folder_name(p.name) or _is_bare_episode_name(p.name) for p in main_videos):
            return series, stripped, True
        return root, stripped, False
    folder = PurePosixPath(paths[0]).stem if len(paths) == 1 else name
    folder = str(folder).replace('/','_').replace('\\','_').strip(' .')[:200] or '下载任务'
    series = series_folder_name(folder)
    if series:
        return series, paths, True
    return folder, paths, False


def folder_plan(name, files):
    root_name, relatives, _ = upload_plan(name, files)
    return root_name, relatives


def job_directory(settings, job):
    # Neither a client-supplied user ID nor a torrent name becomes a filesystem path.
    owner = hashlib.sha256(job['user_id'].encode()).hexdigest()[:32]
    if not re.fullmatch(r'[0-9a-f-]{36}', job['id']):
        raise ServiceError('任务标识无效。')
    return settings.download_dir / owner / job['id']


def disk_file(root, name):
    paths = validate_paths([{'name':name,'length':0}])
    path = root.joinpath(*paths[0].parts)
    current = root
    if root.is_symlink():
        raise ServiceError('下载目录包含符号链接。')
    for part in paths[0].parts:
        current = current / part
        if current.is_symlink():
            raise ServiceError('种子文件包含符号链接，不能上传。')
    if not path.resolve().is_relative_to(root.resolve()):
        raise ServiceError('种子文件超出任务目录。')
    return path


def magnet_hash(source):
    """Lowercase hex BitTorrent v1 info hash of a magnet link, or None."""
    for value in parse_qs(urlparse(source).query).get('xt', []):
        match = re.fullmatch(r'urn:btih:([0-9a-fA-F]{40}|[A-Za-z2-7]{32})', value)
        if match:
            digest = match.group(1)
            return digest.lower() if len(digest) == 40 else base64.b32decode(digest.upper()).hex()
    return None


def torrent_hash(source):
    """Lowercase hex BitTorrent v1 info hash of a base64 .torrent, or None."""
    try:
        data = base64.b64decode(source, validate=True)
        _, span = _bdecode_with_info(data)
        if span is None:
            return None
        return hashlib.sha1(data[span[0]:span[1]]).hexdigest()
    except (ValueError, KeyError, TypeError, IndexError, RecursionError):
        return None


def source_hash(kind, source):
    """Lowercase hex BitTorrent v1 info hash of a magnet or base64 .torrent, or None."""
    return magnet_hash(source) if kind == 'magnet' else torrent_hash(source) if kind == 'torrent' else None


def validate_source(kind, value):
    if kind == 'magnet':
        parsed = urlparse(value)
        if parsed.scheme.lower() != 'magnet' or not any(re.fullmatch(r'urn:btih:(?:[0-9a-fA-F]{40}|[A-Z2-7a-z2-7]{32})',x)
                                                       for x in parse_qs(parsed.query).get('xt',[])):
            raise ServiceError('请填写有效的 BT 磁力链接。')
        if len(value) > 16384:
            raise ServiceError('磁力链接过长。')
        return 0
    if kind != 'torrent':
        raise ServiceError('只支持磁力链接或 .torrent 文件。')
    try:
        data = base64.b64decode(value,validate=True)
        if len(data) > 2*1024**2:
            raise ValueError()
        metainfo = bdecode(data)
        info = metainfo[b'info']
        root_name = info[b'name'].decode('utf8')
        if '/' in root_name:
            raise ValueError()
        validate_paths([{'name':root_name,'length':0}])
        if b'files' in info:
            files = [{'name':'/'.join(p.decode('utf8') for p in x[b'path']), 'length':x[b'length']} for x in info[b'files']]
            validate_paths(files)
            return sum(x['length'] for x in files)
        name = info[b'name'].decode('utf8')
        validate_paths([{'name':name,'length':info[b'length']}])
        return info[b'length']
    except (ValueError,KeyError,TypeError,UnicodeError,IndexError,RecursionError):
        raise ServiceError('种子文件无效或超过 2 MiB。') from None


def _bdecode_with_info(data):
    info_span = [None]
    def parse(offset, depth=0):
        if depth > 30 or offset >= len(data):
            raise ValueError()
        char = data[offset:offset+1]
        if char == b'i':
            end = data.index(b'e',offset)
            return int(data[offset+1:end]), end+1
        if char in (b'l',b'd'):
            result = [] if char == b'l' else {}
            offset += 1
            while data[offset:offset+1] != b'e':
                item,offset = parse(offset,depth+1)
                if char == b'l':
                    result.append(item)
                else:
                    if not isinstance(item,bytes) or item in result:
                        raise ValueError()
                    val_start = offset
                    value,offset = parse(offset,depth+1)
                    if depth == 0 and item == b'info':
                        info_span[0] = (val_start, offset)
                    result[item] = value
            return result,offset+1
        end = data.index(b':',offset)
        size = int(data[offset:end])
        if size < 0 or end+1+size > len(data):
            raise ValueError()
        return data[end+1:end+1+size],end+1+size
    value,end = parse(0)
    if end != len(data) or not isinstance(value,dict):
        raise ValueError()
    return value, info_span[0]


def bdecode(data):
    return _bdecode_with_info(data)[0]
