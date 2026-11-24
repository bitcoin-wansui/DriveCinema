"""Install one App service using the system's existing Transmission daemon.

Run as root after copying Server to /opt/drivecinema/app. This does not remove
existing torrents, mounted Drive files, or legacy services.
"""
import argparse
import grp
import json
import os
from pathlib import Path
import pwd
import secrets
import shutil
import subprocess


def run(*args):
    subprocess.run(args, check=True)


def directory(path, user, group, mode):
    path = Path(path)
    path.mkdir(parents=True, exist_ok=True)
    os.chown(path, pwd.getpwnam(user).pw_uid, grp.getgrnam(group).gr_gid)
    path.chmod(mode)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--oauth-json', required=True)
    parser.add_argument('--bind-address', default='172.27.0.1')
    parser.add_argument('--local-download-dir', default='/srv/pt/downloads/retry')
    parser.add_argument('--disable-incomplete-dir', action='store_true',
                        help='Only after existing unfinished downloads have been completed or moved.')
    args = parser.parse_args()
    if os.geteuid() != 0:
        raise SystemExit('Run installer as root.')
    credential = json.loads(Path(args.oauth_json).read_text())
    if not credential.get('web', {}).get('client_id') or not credential['web'].get('client_secret'):
        raise SystemExit('Web OAuth JSON required.')
    config = Path('/etc/transmission-daemon/settings.json')
    if not config.exists():
        raise SystemExit('Install the system transmission-daemon package first.')
    app = Path('/opt/drivecinema/app')
    try:
        pwd.getpwnam('drivecinema')
    except KeyError:
        run('useradd', '--system', '--user-group', '--home-dir', '/var/lib/drivecinema',
            '--shell', '/usr/sbin/nologin', 'drivecinema')
    directory('/var/lib/drivecinema', 'drivecinema', 'drivecinema', 0o700)
    directory('/srv/pt/downloads/drivecinema', 'drivecinema', 'debian-transmission', 0o2770)
    directory(args.local_download_dir, 'debian-transmission', 'debian-transmission', 0o2770)
    directory('/etc/drivecinema', 'root', 'drivecinema', 0o750)
    target = Path('/etc/drivecinema/google-web-client.json')
    target.write_text(json.dumps(credential))
    os.chown(target, 0, grp.getgrnam('drivecinema').gr_gid)
    target.chmod(0o640)
    venv = Path('/opt/drivecinema/venv')
    if not (venv/'bin/python').exists():
        run('/usr/bin/python3', '-m', 'venv', str(venv))
    run(str(venv/'bin/pip'), 'install', '--disable-pip-version-check', '-r', str(app/'requirements.txt'))
    env = Path('/etc/drivecinema.env')
    values = {}
    if env.exists():
        for line in env.read_text().splitlines():
            if '=' in line and not line.startswith('#'):
                key, value = line.split('=', 1)
                values[key] = value
    if not values.get('DRIVECINEMA_ENCRYPTION_KEY'):
        values['DRIVECINEMA_ENCRYPTION_KEY'] = subprocess.check_output([
            str(venv/'bin/python'), '-c',
            'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())'
        ], text=True).strip()
    values.setdefault('TRANSMISSION_RPC_PASSWORD', secrets.token_urlsafe(48))
    values.update(DRIVECINEMA_DATA_DIR='/var/lib/drivecinema',
                  DRIVECINEMA_DOWNLOAD_DIR='/srv/pt/downloads/drivecinema',
                  GOOGLE_OAUTH_FILE=str(target),
                  TRANSMISSION_RPC_URL='http://127.0.0.1:9091/transmission/rpc',
                  TRANSMISSION_RPC_USER='drivecinema',
                  DRIVECINEMA_BIND_ADDRESS=args.bind_address, SEED_RETENTION_HOURS='24')
    values.setdefault('MAX_TASK_BYTES', str(4*1024**3))
    values.setdefault('DISK_RESERVE_BYTES', str(1024**3))
    env.touch(mode=0o600)
    env.chmod(0o600)
    env.write_text('\n'.join(k+'='+v for k, v in values.items())+'\n')
    directory('/root/drivecinema-legacy-backup', 'root', 'root', 0o700)
    backup = Path('/root/drivecinema-legacy-backup/settings-before-app.json')
    run('systemctl', 'stop', 'transmission-daemon.service')
    try:
        if not backup.exists():
            shutil.copy2(config, backup)
            backup.chmod(0o600)
        transmission = json.loads(config.read_text())
        transmission.update({'rpc-enabled': True, 'rpc-bind-address': '127.0.0.1', 'rpc-port': 9091,
            'rpc-authentication-required': True, 'rpc-username': values['TRANSMISSION_RPC_USER'],
            'rpc-password': values['TRANSMISSION_RPC_PASSWORD'], 'rpc-whitelist-enabled': True,
            'rpc-whitelist': '127.0.0.1', 'rpc-host-whitelist-enabled': True,
            'rpc-host-whitelist': 'localhost,127.0.0.1', 'download-dir': args.local_download_dir,
            'download-queue-enabled': True, 'download-queue-size': 5, 'umask': 7})
        if args.disable_incomplete_dir:
            transmission['incomplete-dir-enabled'] = False
        config.write_text(json.dumps(transmission, indent=2)+'\n')
    finally:
        run('systemctl', 'start', 'transmission-daemon.service')
    obsolete = ('drivecinema-api', 'drivecinema-worker', 'drivecinema-transmission')
    for name in obsolete:
        unit = Path('/etc/systemd/system')/(name+'.service')
        if unit.exists():
            run('systemctl', 'disable', '--now', name+'.service')
            unit.unlink()
    shutil.copy2(app/'deploy/drivecinema.service', '/etc/systemd/system/drivecinema.service')
    run('systemctl', 'daemon-reload')
    run('systemctl', 'enable', 'transmission-daemon.service', 'drivecinema.service')
    run('systemctl', 'restart', 'drivecinema.service')
    print('Installed: existing transmission-daemon + one drivecinema.service.')


if __name__ == '__main__':
    main()
