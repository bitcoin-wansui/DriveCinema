"""Per-account download limits.

The quotas table stores overrides per Google account: NULL uses the server default,
-1 means unlimited, other values are byte limits. Monthly traffic counts download
bytes of tasks created in the calendar month of `Settings.quota_timezone`.
"""
import re
import time
from datetime import datetime
from zoneinfo import ZoneInfo

UNLIMITED = -1
# Tasks that are expected to download their full size; failed / cancelled ones only count what arrived.
COMMITTED = ('queued','adding','downloading','paused','uploading','uploaded')
UNITS = {'': 1, 'b': 1, 'k': 1024, 'kb': 1024, 'kib': 1024, 'm': 1024**2, 'mb': 1024**2, 'mib': 1024**2,
         'g': 1024**3, 'gb': 1024**3, 'gib': 1024**3, 't': 1024**4, 'tb': 1024**4, 'tib': 1024**4}


def parse_limit(text):
    """'default' -> None (server default), 'unlimited' -> UNLIMITED, '20GiB' -> bytes."""
    value = text.strip().lower()
    if value == 'default':
        return None
    if value in ('unlimited', 'none', 'inf'):
        return UNLIMITED
    match = re.fullmatch(r'(\d+(?:\.\d+)?)\s*([a-z]*)', value)
    if not match or match.group(2) not in UNITS:
        raise ValueError(f'无法识别的大小：{text}')
    return int(float(match.group(1)) * UNITS[match.group(2)])


def period(settings, at=None):
    zone = ZoneInfo(settings.quota_timezone)
    moment = datetime.fromtimestamp(time.time() if at is None else at, zone)
    start = moment.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    end = start.replace(year=start.year+1, month=1) if start.month == 12 else start.replace(month=start.month+1)
    return start.timestamp(), end.timestamp()


def _billed_downloaded(job):
    prior = job['prior_downloaded'] if 'prior_downloaded' in job.keys() else 0
    return max(job['downloaded'], prior or 0)


def charge(job):
    downloaded = _billed_downloaded(job)
    return max(job['total'], downloaded) if job['state'] in COMMITTED else downloaded


def limits(db, settings, user_id):
    row = db.execute('SELECT task_bytes, monthly_bytes FROM quotas WHERE user_id=?', (user_id,)).fetchone()
    def resolve(value, default):
        if value is None:
            return default
        return None if value == UNLIMITED else value
    return {'task': resolve(row['task_bytes'] if row else None, settings.max_task_bytes),
            'monthly': resolve(row['monthly_bytes'] if row else None, settings.monthly_traffic_bytes)}


def used(db, settings, user_id, at=None, exclude=None):
    start, end = period(settings, at)
    rows = db.execute('SELECT state,total,downloaded,prior_downloaded FROM jobs WHERE user_id=? AND created>=? AND created<? AND id IS NOT ?',
                      (user_id, start, end, exclude)).fetchall()
    return sum(charge(row) for row in rows)


def over_monthly(db, settings, user_id, job):
    """Whether committing `job` to its full size exceeds its month's traffic quota."""
    limit = limits(db, settings, user_id)['monthly']
    billed = _billed_downloaded(job)
    needed = max(job['total'], billed)
    if limit is None or needed <= billed:
        return False
    return used(db, settings, user_id, job['created'], exclude=job['id']) + needed > limit


def violation(db, settings, job, total, downloaded):
    """The message to stop `job` with once its real size is known, or None."""
    task = limits(db, settings, job['user_id'])['task']
    if total <= 0 or (task is not None and total > task):
        return '任务超过此账号的单任务上限，已暂停。'
    if not job['quota_checked'] and over_monthly(db, settings, job['user_id'], {**job, 'total': total, 'downloaded': downloaded}):
        return '本月下载流量配额不足，已暂停。'
    return None


def summary(db, settings, user_id):
    values = limits(db, settings, user_id)
    start, end = period(settings)
    return {'taskLimitBytes': values['task'], 'monthlyLimitBytes': values['monthly'],
            'monthlyUsedBytes': used(db, settings, user_id), 'periodStart': start, 'periodEnd': end}
