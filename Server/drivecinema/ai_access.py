"""Personal access tokens that let an account's AI clients use the MCP endpoint.

A token is shown once when created and stored only as a SHA-256 hash. It grants what the
account's MCP tools can do (its cloud downloads) and nothing else: no Drive access and no
App session. Account deletion removes its tokens.
"""
import hashlib
import secrets
import time
import uuid

PREFIX = 'dcai_'
MAX_PER_ACCOUNT = 10


class TooManyTokens(Exception):
    pass


class AccountUnavailable(Exception):
    pass


def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()


def create(store, identity, label):
    cleaned = label.strip() if isinstance(label, str) else ''
    if not cleaned or len(cleaned) > 60:
        raise ValueError('令牌名称不能为空。')
    token = PREFIX + secrets.token_urlsafe(32)
    record = dict(id=str(uuid.uuid4()), label=cleaned, created=time.time(), lastUsed=None)
    with store.connect() as db:
        db.execute('BEGIN IMMEDIATE')
        if (not db.execute('SELECT 1 FROM users WHERE id=?', (identity,)).fetchone()
                or db.execute('SELECT 1 FROM account_deletions WHERE user_id=?', (identity,)).fetchone()):
            raise AccountUnavailable('账号已注销或正在删除。')
        if db.execute('SELECT COUNT(*) AS n FROM ai_tokens WHERE user_id=?', (identity,)).fetchone()['n'] >= MAX_PER_ACCOUNT:
            raise TooManyTokens(f'每个账号最多 {MAX_PER_ACCOUNT} 个访问令牌，请先撤销不用的令牌。')
        db.execute('INSERT INTO ai_tokens VALUES(?,?,?,?,?,NULL)', (record['id'], identity, digest(token), record['label'], record['created']))
    return {**record, 'token': token}


def listing(store, identity):
    with store.connect() as db:
        rows = db.execute('SELECT id,label,created,last_used FROM ai_tokens WHERE user_id=? ORDER BY created DESC', (identity,)).fetchall()
    return [dict(id=row['id'], label=row['label'], created=row['created'], lastUsed=row['last_used']) for row in rows]


def revoke(store, identity, token_id):
    with store.connect() as db:
        return db.execute('DELETE FROM ai_tokens WHERE id=? AND user_id=?', (token_id, identity)).rowcount == 1


def authenticate(store, token):
    """The account a token belongs to, or None. Accounts being deleted are refused."""
    if not token.startswith(PREFIX):
        return None
    with store.connect() as db:
        row = db.execute('''SELECT t.id, t.user_id FROM ai_tokens t JOIN users u ON u.id=t.user_id
                            WHERE t.hash=? AND NOT EXISTS(SELECT 1 FROM account_deletions d WHERE d.user_id=t.user_id)''',
                         (digest(token),)).fetchone()
        if row:
            db.execute('UPDATE ai_tokens SET last_used=? WHERE id=?', (time.time(), row['id']))
    return row['user_id'] if row else None
