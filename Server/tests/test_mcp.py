import threading
import time
import pytest
from drivecinema import ai_access, mcp
from drivecinema.worker import Worker
from test_service import MAGNET, magnet, service, settings  # noqa: F401  (fixtures)

@pytest.fixture
def ai(service):
    headers = service.login('alpha')
    created = service.client.post('/v1/ai-tokens', headers=headers, json={'label': 'Claude'})
    assert created.status_code == 201
    token = created.json()['token']
    sequence = iter(range(1, 1000))

    def rpc(method, params=None, bearer=token):
        body = {'jsonrpc': '2.0', 'id': next(sequence), 'method': method}
        if params is not None:
            body['params'] = params
        return service.client.post('/mcp', headers={'Authorization': 'Bearer '+bearer}, json=body)

    def call(name, arguments=None):
        response = rpc('tools/call', {'name': name, 'arguments': arguments or {}})
        assert response.status_code == 200, response.text
        return response.json()['result']

    service.rpc_call, service.tool, service.token, service.headers = rpc, call, token, headers
    return service


def test_handshake_lists_catalog_tools_with_effect_annotations(ai):
    init = ai.rpc_call('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 't', 'version': '1'}}).json()
    assert init['result']['protocolVersion'] == '2025-06-18'
    assert init['result']['capabilities'] == {'tools': {'listChanged': False}}
    notification = ai.client.post('/mcp', headers={'Authorization': 'Bearer '+ai.token},
                                  json={'jsonrpc': '2.0', 'method': 'notifications/initialized'})
    assert notification.status_code == 202
    tools = {tool['name']: tool for tool in ai.rpc_call('tools/list').json()['result']['tools']}
    assert list(tools) == ['list_downloads', 'add_download', 'control_download', 'remove_download']
    assert tools['list_downloads']['annotations']['readOnlyHint'] is True
    assert tools['remove_download']['annotations']['destructiveHint'] is True
    assert tools['control_download']['inputSchema']['required'] == ['task_id', 'action']
    assert ai.rpc_call('nope').json()['error']['code'] == -32601
    assert ai.client.get('/mcp').status_code == 405


def test_tools_drive_the_same_task_rules_as_the_app(ai):
    added = ai.tool('add_download', {'info_hash': 'A'*40, 'name': 'Naza S01E05'})
    task = added['structuredContent']
    assert added['isError'] is False and task['state'] == 'queued' and task['info_hash'] == 'a'*40
    assert task['name'] == 'Naza S01E05'
    # The same torrent is refused while it is active, through the shared service.
    again = ai.tool('add_download', {'magnet': MAGNET})
    assert again['isError'] is True and '已在云端下载列表中' in again['content'][0]['text']

    listed = ai.tool('list_downloads')['structuredContent']
    assert [t['id'] for t in listed['tasks']] == [task['id']]
    assert set(listed['quota']) == {'monthly_used_bytes', 'monthly_limit_bytes', 'task_limit_bytes'}
    # The app sees the task the AI added.
    assert ai.client.get('/v1/jobs', headers=ai.headers).json()['jobs'][0]['id'] == task['id']

    worker = Worker(ai.store, ai.rpc, ai.oauth, ai.factory)
    worker.tick()
    assert ai.tool('control_download', {'task_id': task['id'], 'action': 'pause'})['isError'] is False
    worker.tick()
    assert ai.store.job(task['id'])['state'] == 'paused'
    assert ai.tool('remove_download', {'task_id': task['id'], 'mode': 'delete'})['isError'] is False
    assert ai.tool('list_downloads')['structuredContent']['tasks'] == []
    worker.pool.shutdown()


def test_arguments_are_checked_against_the_catalog_schema(ai):
    for arguments, message in [({'task_id': 'x'}, '缺少 action'), ({'task_id': 'x', 'action': 'explode'}, 'action 只能是'),
                               ({'task_id': 1, 'action': 'pause'}, 'task_id 应为 string'),
                               ({'task_id': 'x', 'action': 'pause', 'extra': 1}, '不支持参数 extra')]:
        result = ai.tool('control_download', arguments)
        assert result['isError'] is True and message in result['content'][0]['text'], result
    assert ai.tool('control_download', {'task_id': 'missing', 'action': 'pause'})['content'][0]['text'] == '任务不存在。'
    assert ai.tool('add_download', {'info_hash': 'short'})['isError'] is True
    assert ai.rpc_call('tools/call', {'name': 'delete_everything'}).json()['error']['code'] == -32602


def test_tokens_are_scoped_revocable_and_never_stored_in_plaintext(ai):
    assert ai.rpc_call('tools/list', bearer='dcai_wrong').status_code == 401
    assert ai.client.post('/mcp', json={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}).status_code == 401
    # A token is not an App session, and an App session is not a token.
    assert ai.client.get('/v1/jobs', headers={'Authorization': 'Bearer '+ai.token}).status_code == 401
    assert ai.rpc_call('ping', bearer=ai.headers['Authorization'][7:]).status_code == 401
    assert ai.token.encode() not in ai.store.path.read_bytes()
    assert ai.rpc_call('ping').json()['result'] == {}

    listed = ai.client.get('/v1/ai-tokens', headers=ai.headers).json()
    assert listed['mcpPath'] == '/mcp' and listed['tokens'][0]['label'] == 'Claude' and listed['tokens'][0]['lastUsed']
    other = ai.login('beta')
    assert ai.client.post('/v1/ai-tokens/'+listed['tokens'][0]['id']+'/revoke', headers=other).status_code == 404
    assert ai.client.post('/v1/ai-tokens/'+listed['tokens'][0]['id']+'/revoke', headers=ai.headers).status_code == 200
    assert ai.rpc_call('ping').status_code == 401


def test_tokens_end_with_the_account_and_are_capped(ai):
    for _ in range(ai_access.MAX_PER_ACCOUNT-1):
        assert ai.client.post('/v1/ai-tokens', headers=ai.headers, json={}).status_code == 201
    assert ai.client.post('/v1/ai-tokens', headers=ai.headers, json={}).status_code == 429
    assert ai.client.post('/v1/account/delete', headers=ai.headers).status_code == 202
    assert ai.rpc_call('ping').status_code == 401


def test_each_account_sees_only_its_own_tasks(ai):
    task = ai.tool('add_download', {'magnet': magnet(9)})['structuredContent']
    beta = ai.client.post('/v1/ai-tokens', headers=ai.login('beta'), json={}).json()['token']
    response = ai.client.post('/mcp', headers={'Authorization': 'Bearer '+beta},
                              json={'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
                                    'params': {'name': 'remove_download', 'arguments': {'task_id': task['id'], 'mode': 'delete'}}})
    assert response.json()['result']['content'][0]['text'] == '任务不存在。'
    assert ai.store.job(task['id'])['deleted'] == 0


@pytest.mark.parametrize('bad_params', [[1], [], 'foo', 123, False])
def test_mcp_rejects_non_dict_params_with_invalid_params(ai, bad_params):
    response = ai.rpc_call('tools/call', bad_params)
    assert response.status_code == 200
    assert response.json()['error']['code'] == -32602


@pytest.mark.parametrize('bad_args', [[], '', 0, False])
def test_mcp_rejects_falsy_non_dict_arguments(ai, bad_args):
    response = ai.rpc_call('tools/call', {'name': 'list_downloads', 'arguments': bad_args})
    assert response.status_code == 200
    result = response.json()['result']
    assert result['isError'] is True and 'arguments 必须是对象' in result['content'][0]['text']


def test_mcp_rejects_unhashable_tool_name(ai):
    response = ai.rpc_call('tools/call', {'name': {'nested': 1}})
    assert response.status_code == 200
    assert response.json()['error']['code'] == -32602


def test_mcp_authenticates_off_event_loop(ai, monkeypatch):
    seen = []
    original = ai_access.authenticate
    def wrapped(store, token):
        seen.append(threading.current_thread().name)
        return original(store, token)
    monkeypatch.setattr(ai_access, 'authenticate', wrapped)
    # Run inside an asyncio-backed ASGI call so to_thread dispatches onto a worker thread.
    import asyncio
    import httpx
    async def run():
        loop_thread = threading.current_thread().name
        transport = httpx.ASGITransport(app=ai.client.app)
        async with httpx.AsyncClient(transport=transport, base_url='http://testserver') as client:
            resp = await client.post('/mcp', headers={'Authorization': 'Bearer '+ai.token},
                                     json={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'})
            assert resp.status_code == 200
            return loop_thread
    loop_thread = asyncio.run(run())
    assert seen and seen[0] != loop_thread


def test_ai_token_rejects_whitespace_label_and_deleting_account(ai):
    assert ai.client.post('/v1/ai-tokens', headers=ai.headers, json={'label': '   '}).status_code == 400
    with pytest.raises(ValueError):
        ai_access.create(ai.store, 'alpha', '   ')

    from drivecinema.deletion import request_deletion
    beta_headers = ai.login('beta')
    authenticate = ai.store.authenticate
    def racing_authenticate(token):
        identity = authenticate(token)
        if identity == 'beta':
            request_deletion(ai.store, identity)
        return identity
    ai.store.authenticate = racing_authenticate
    assert ai.client.post('/v1/ai-tokens', headers=beta_headers, json={'label': 'Late'}).status_code == 401
    assert ai_access.listing(ai.store, 'beta') == []


def test_mcp_add_download_preserves_name_when_magnet_lacks_dn(ai):
    added = ai.tool('add_download', {'magnet': magnet(7), 'name': '星际穿越 4K'})
    assert added['isError'] is False
    assert added['structuredContent']['name'] == '星际穿越 4K'
    with_dn = ai.tool('add_download', {'magnet': magnet(8)+'&dn=Original+Title', 'name': 'Ignored'})
    assert with_dn['isError'] is False
    assert with_dn['structuredContent']['name'] == 'Original Title'


def test_mcp_rate_limiter_evicts_stale_keys(ai, monkeypatch):
    now = [1000.0]
    monkeypatch.setattr(time, 'time', lambda: now[0])
    monkeypatch.setattr(mcp, 'RATE_LIMIT_SWEEP', 1)
    beta_token = ai.client.post('/v1/ai-tokens', headers=ai.login('beta'), json={'label': 'B'}).json()['token']
    gamma_token = ai.client.post('/v1/ai-tokens', headers=ai.login('gamma'), json={'label': 'G'}).json()['token']
    for token in (ai.token, beta_token):
        assert ai.rpc_call('tools/call', {'name': 'list_downloads', 'arguments': {}}, bearer=token).status_code == 200
    now[0] += 120.0
    # Calling with a third identity triggers sweep and evicts the two stale keys without error.
    assert ai.rpc_call('tools/call', {'name': 'list_downloads', 'arguments': {}}, bearer=gamma_token).status_code == 200
    # After 120s, alpha's window is also cleared and calls succeed again.
    assert ai.rpc_call('tools/call', {'name': 'list_downloads', 'arguments': {}}, bearer=ai.token).status_code == 200
