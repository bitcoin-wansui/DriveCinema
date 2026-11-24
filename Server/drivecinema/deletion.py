"""Account deletion runs in the existing worker, after any upload has stopped."""
import time


def request_deletion(store, identity):
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        db.execute('INSERT OR IGNORE INTO account_deletions VALUES(?,?)', (identity, time.time()))
        db.execute('DELETE FROM sessions WHERE user_id=?', (identity,))
        db.execute('DELETE FROM ai_tokens WHERE user_id=?', (identity,))
        db.execute("UPDATE jobs SET state='cancelled',action=NULL,cleanup_at=NULL WHERE user_id=?", (identity,))


def pending_deletions(store):
    with store.connect() as db:
        return {row['user_id'] for row in db.execute('SELECT user_id FROM account_deletions')}


def process_deletions(worker):
    identities = pending_deletions(worker.store)
    # In-flight uploads observe cancelled state. Do not remove files/rows underneath them.
    if worker.upload_job is not None and not worker.upload_job.done():
        return identities
    for identity in identities:
        try:
            jobs = worker.store.jobs(identity)
            # A node removes its copy of a cancelled job and then releases it, or its lease expires.
            if any(job['node'] for job in jobs):
                continue
            for job in jobs:
                if not job["cleaned"]:
                    worker.cleanup(job)  # Strict RPC ownership and directory checks are retained.
                worker.rates.pop(job['id'], None)
            with worker.store.connect() as db:
                db.execute('BEGIN IMMEDIATE')
                for job in jobs:
                    db.execute('DELETE FROM uploads WHERE job_id=?', (job['id'],))
                    db.execute('DELETE FROM folders WHERE job_id=?', (job['id'],))
                for table in ('sessions', 'ai_tokens', 'jobs', 'quotas'):
                    db.execute(f'DELETE FROM {table} WHERE user_id=?', (identity,))
                db.execute('DELETE FROM users WHERE id=?', (identity,))
                db.execute('DELETE FROM account_deletions WHERE user_id=?', (identity,))
        except Exception:
            # Retry on the next tick; never report completion while cleanup is incomplete.
            continue
    return identities
