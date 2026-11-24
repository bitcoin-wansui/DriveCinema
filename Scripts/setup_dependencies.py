#!/usr/bin/env python3
"""Install the exact official VLC binary, with resumable parts and SHA-256 verification."""
import argparse
import concurrent.futures
import hashlib
import json
import pathlib
import shutil
import subprocess
import tarfile
import urllib.request

root = pathlib.Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--platform', choices=['ios', 'macos'], default='ios')
args = parser.parse_args()
name = 'VLCKit' if args.platform == 'macos' else 'MobileVLCKit'
vendor = root / ('Vendor/VLCKitMac' if args.platform == 'macos' else 'Vendor/VLCKit')
lock = json.loads((vendor / 'dependency.lock.json').read_text())
destination = vendor / f'{name}.xcframework'
if destination.exists():
    print(f'{name} already installed. Remove its XCFramework to reinstall.')
    raise SystemExit(0)
cache = root / ('.build/vlc-macos-download' if args.platform == 'macos' else '.build/vlc-download')
cache.mkdir(parents=True, exist_ok=True)
with urllib.request.urlopen(urllib.request.Request(lock['url'], method='HEAD'), timeout=30) as response:
    length = int(response.headers['Content-Length'])
chunk = 8 * 1024 * 1024
offsets = list(range(0, length, chunk))

def fetch(start):
    end = min(start + chunk, length) - 1
    path = cache / str(start)
    for attempt in range(16):
        have = path.stat().st_size if path.exists() else 0
        if have == end - start + 1:
            return
        if have > end - start + 1:
            raise RuntimeError('Invalid cached part. Remove .build/vlc-download and retry.')
        tail = cache / f'{start}.tail'
        headers = cache / f'{start}.headers'
        # Small requests survive unstable VPNs; completed bytes are kept across retries.
        request_end = min(end, start + have + 1024 * 1024 - 1)
        completed = subprocess.run(['curl', '--http1.1', '--silent', '--show-error', '--fail', '--location',
                        '--max-time', '120', '--range', f'{start + have}-{request_end}', '--dump-header', str(headers),
                        lock['url'], '--output', str(tail)])
        expected = request_end - start - have + 1
        header_text = headers.read_text().lower() if headers.exists() else ''
        valid_range = f'content-range: bytes {start + have}-{request_end}/{length}' in header_text
        if tail.exists() and 0 < tail.stat().st_size <= expected and valid_range:
            with path.open('ab') as output, tail.open('rb') as source:
                shutil.copyfileobj(source, output)
        elif completed.returncode == 0:
            raise RuntimeError('Server did not honor Range; no archive was installed.')
        tail.unlink(missing_ok=True)
    have = path.stat().st_size if path.exists() else 0
    if have != end - start + 1:
        raise RuntimeError('Download incomplete. Run this script again to resume.')

print(f'Downloading verified {name} {lock["version"]} ({length // 1024 // 1024} MiB)', flush=True)
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
    list(pool.map(fetch, offsets))
archive = cache / 'vlc.tar.xz'
digest = hashlib.sha256()
with archive.open('wb') as output:
    for start in offsets:
        with (cache / str(start)).open('rb') as source:
            while data := source.read(1024 * 1024):
                output.write(data)
                digest.update(data)
if digest.hexdigest() != lock['sha256']:
    raise RuntimeError('SHA-256 mismatch; archive was not installed. Remove .build/vlc-download and retry.')
extracted = cache / 'extracted'
extracted.mkdir(exist_ok=True)
with tarfile.open(archive) as source:
    for member in source.getmembers():
        if not (extracted / member.name).resolve().is_relative_to(extracted.resolve()):
            raise RuntimeError('Invalid archive path')
    # Trusted, hash-verified upstream archive; reject escaping paths on all Python versions.
    source.extractall(extracted)
framework = next(extracted.rglob(f'{name}.xcframework'))
shutil.move(str(framework), str(destination))
for license_path in extracted.rglob('COPYING.txt'):
    shutil.copy2(license_path, vendor / 'COPYING.txt')
    break
print('SHA-256 verified. XCFramework installed.', flush=True)
