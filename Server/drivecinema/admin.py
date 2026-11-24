"""Manage per-account download quotas on the server.

    python -m drivecinema.admin list
    python -m drivecinema.admin set <Google sub 或邮箱> [--task 8GiB|unlimited|default] [--monthly 50GiB|unlimited|default]
    python -m drivecinema.admin node-add <名称> [--slots 2]
    python -m drivecinema.admin node-list
    python -m drivecinema.admin node-remove <名称>

Run as root: it loads /etc/drivecinema.env and then switches to the drivecinema user
so SQLite files keep the service's ownership.
"""
import argparse
import os
import pwd
import time
from pathlib import Path
from .settings import Settings
from .store import Store
from . import nodes, quota


def load_environment(path):
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        if '=' in line and not line.lstrip().startswith('#'):
            key, value = line.split('=', 1)
            os.environ.setdefault(key.strip(), value.strip())


def drop_privileges(name='drivecinema'):
    if os.geteuid() != 0:
        return
    account = pwd.getpwnam(name)
    os.setgroups([])
    os.setgid(account.pw_gid)
    os.setuid(account.pw_uid)


def size(value):
    if value is None:
        return '不限'
    return f'{value/1024**3:.2f} GiB'


def stored(value):
    return 'default' if value is None else 'unlimited' if value == quota.UNLIMITED else size(value)


def show(store, settings):
    with store.connect() as db:
        users = db.execute('''SELECT users.id, users.email, quotas.task_bytes, quotas.monthly_bytes FROM users
                              LEFT JOIN quotas ON quotas.user_id=users.id ORDER BY users.created''').fetchall()
        print(f'默认：单任务 {size(settings.max_task_bytes)}，每月流量 {size(settings.monthly_traffic_bytes)}（{settings.quota_timezone} 自然月）')
        for row in users:
            limits = quota.limits(db, settings, row['id'])
            print(f"{row['id']}  {row['email'] or '(邮箱待下次授权记录)'}\n"
                  f"  单任务 {size(limits['task'])} [{stored(row['task_bytes'])}]  "
                  f"本月 {size(quota.used(db, settings, row['id']))} / {size(limits['monthly'])} [{stored(row['monthly_bytes'])}]")


def show_nodes(store):
    for row in nodes.listing(store):
        seen = time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(row['seen'])) if row['seen'] else '从未连接'
        print(f"{row['name']}  并行 {row['slots']}  持有任务 {row['held']}  最近连接 {seen}")


def main(argv=None):
    parser = argparse.ArgumentParser(prog='drivecinema.admin')
    parser.add_argument('--env', type=Path, default=Path('/etc/drivecinema.env'))
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('list')
    change = commands.add_parser('set')
    change.add_argument('account')
    change.add_argument('--task', help='单任务上限，如 8GiB / unlimited / default')
    change.add_argument('--monthly', help='每月下载流量，如 50GiB / unlimited / default')
    node = commands.add_parser('node-add')
    node.add_argument('name')
    node.add_argument('--slots', type=int, default=2, help='该节点同时处理的任务数')
    commands.add_parser('node-list')
    commands.add_parser('node-remove').add_argument('name')
    args = parser.parse_args(argv)
    load_environment(args.env)
    drop_privileges()
    settings = Settings.environment()
    store = Store(settings)
    if args.command == 'node-add':
        if args.slots < 1:
            parser.error('--slots 至少为 1。')
        token = nodes.add(store, args.name, args.slots)
        # Shown once; the database keeps only its hash.
        print(f'DRIVECINEMA_NODE_TOKEN={token}')
        return
    if args.command == 'node-remove':
        if not nodes.remove(store, args.name):
            raise SystemExit('找不到该节点。')
    if args.command in ('node-list', 'node-remove'):
        show_nodes(store)
        return
    if args.command == 'set':
        if args.task is None and args.monthly is None:
            parser.error('至少指定 --task 或 --monthly。')
        with store.connect() as db:
            row = db.execute('SELECT id FROM users WHERE id=? OR lower(email)=lower(?)', (args.account, args.account)).fetchall()
            if len(row) != 1:
                raise SystemExit('找不到唯一匹配的账号，请用 list 查看 Google sub。')
            user_id = row[0]['id']
            current = db.execute('SELECT task_bytes, monthly_bytes FROM quotas WHERE user_id=?', (user_id,)).fetchone()
        task = quota.parse_limit(args.task) if args.task is not None else (current['task_bytes'] if current else None)
        monthly = quota.parse_limit(args.monthly) if args.monthly is not None else (current['monthly_bytes'] if current else None)
        store.set_quota(user_id, task, monthly)
    show(store, settings)


if __name__ == '__main__':
    main()
