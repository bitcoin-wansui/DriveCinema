"""MCP endpoint: an account's cloud downloads as tools for AI clients.

Streamable HTTP transport with plain JSON responses (every tool call is one request and one
answer, so no event stream is needed). Clients authenticate with a personal access token
(see ai_access). Tool names, descriptions and argument schemas come from mcp_tools.json; every
tool listed there must have a handler.
"""
import asyncio
import collections
import json
import re
import threading
import time
import uuid
from pathlib import Path
from urllib.parse import parse_qs, quote, urlparse
from fastapi import APIRouter, Header, Request
from fastapi.responses import JSONResponse, Response
from . import ai_access, jobs
from .paths import content_name
from .rpc import ServiceError

PROTOCOL_VERSIONS = ('2025-06-18', '2025-03-26', '2024-11-05')
CATALOG_PATH = Path(__file__).with_name('mcp_tools.json')
CALLS_PER_MINUTE = 60
RATE_LIMIT_SWEEP = 1000
INSTRUCTIONS = ('DriveCinema 云端下载：把 BT 资源下载到服务器并上传到用户的 Google Drive。'
                '先用 list_downloads 查看现有任务，避免重复添加；片源可以用其他工具（例如 TorrentClaw）查找。')


def server_tools():
    return json.loads(CATALOG_PATH.read_text(encoding='utf-8'))['tools']


# MARK: - Argument validation against the catalog's JSON Schema subset

class InvalidArguments(Exception):
    pass


_TYPES = {'string': str, 'integer': int, 'boolean': bool, 'object': dict}


def validate(schema, arguments):
    if not isinstance(arguments, dict):
        raise InvalidArguments('arguments 必须是对象。')
    properties = schema.get('properties', {})
    for name in schema.get('required', []):
        if name not in arguments:
            raise InvalidArguments(f'缺少 {name}。')
    for name, value in arguments.items():
        if name not in properties:
            if schema.get('additionalProperties', True) is False:
                raise InvalidArguments(f'不支持参数 {name}。')
            continue
        rule = properties[name]
        expected = _TYPES.get(rule.get('type'))
        # bool is an int in Python; keep the JSON types apart.
        if expected and (not isinstance(value, expected) or (expected is int and isinstance(value, bool))):
            raise InvalidArguments(f'{name} 应为 {rule["type"]}。')
        if 'enum' in rule and value not in rule['enum']:
            raise InvalidArguments(f'{name} 只能是 {"、".join(rule["enum"])}。')
        if 'minimum' in rule and value < rule['minimum']:
            raise InvalidArguments(f'{name} 不能小于 {rule["minimum"]}。')


# MARK: - Tools

def task_summary(job):
    """One download task as MCP tools report it."""
    uploading = job['state'] in ('uploading', 'uploaded')
    return dict(id=job['id'], name=job['name'], state=job['state'],
                progress=round(job['uploadProgress'] if uploading else job['downloadProgress'], 3),
                size_bytes=job['totalBytes'] or None, error=job['error'], info_hash=job.get('infoHash'))


def list_downloads(context, arguments):
    listing = jobs.listing(context.store, context.settings, context.rates, context.identity)
    usage = listing['quota']
    return dict(tasks=[task_summary(job) for job in listing['jobs']],
                quota=dict(monthly_used_bytes=usage['monthlyUsedBytes'], monthly_limit_bytes=usage['monthlyLimitBytes'],
                           task_limit_bytes=usage['taskLimitBytes']))


def add_download(context, arguments):
    magnet = (arguments.get('magnet') or '').strip()
    name = (arguments.get('name') or '').strip()
    if not magnet:
        info_hash = (arguments.get('info_hash') or '').strip().lower()
        if not re.fullmatch(r'[0-9a-f]{40}', info_hash):
            raise jobs.JobError(400, '请提供 magnet，或 40 位十六进制 info_hash。')
        magnet = f'magnet:?xt=urn:btih:{info_hash}' + (f'&dn={quote(name)}' if name else '')
    elif name:
        parsed = urlparse(magnet)
        has_dn = any(content_name(value) for value in parse_qs(parsed.query).get('dn', []))
        if parsed.scheme.lower() == 'magnet' and not has_dn:
            base, sep, frag = magnet.partition('#')
            joiner = '&' if parsed.query else '' if base.endswith('?') else '?'
            magnet = f'{base}{joiner}dn={quote(name)}{sep}{frag}'
    job = jobs.add(context.store, context.settings, context.identity, str(uuid.uuid4()), 'magnet', magnet, wakeup=context.wakeup)
    return task_summary(job)


def control_download(context, arguments):
    return task_summary(jobs.act(context.store, context.settings, context.rates, context.identity,
                                 arguments['task_id'], arguments['action'], wakeup=context.wakeup))


def remove_download(context, arguments):
    return task_summary(jobs.act(context.store, context.settings, context.rates, context.identity,
                                 arguments['task_id'], arguments['mode'], wakeup=context.wakeup))


HANDLERS = {'list_downloads': list_downloads, 'add_download': add_download,
            'control_download': control_download, 'remove_download': remove_download}


class Context:
    def __init__(self, store, settings, rates, identity, wakeup=None):
        self.store, self.settings, self.rates, self.identity, self.wakeup = store, settings, rates, identity, wakeup


# MARK: - JSON-RPC

class RpcError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code, self.message = code, message


def descriptor(tool):
    effect = tool['effect']
    return dict(name=tool['name'], title=tool['title'], description=tool['description'], inputSchema=tool['parameters'],
                annotations=dict(title=tool['title'], readOnlyHint=effect == 'read',
                                 destructiveHint=effect == 'destructive', openWorldHint=False))


def router(store, settings, rates, wakeup=None):
    tools = {tool['name']: tool for tool in server_tools()}
    if set(tools) != set(HANDLERS):
        raise RuntimeError(f'MCP tools and handlers differ: {sorted(set(tools) ^ set(HANDLERS))}')
    routes = APIRouter()
    recent = collections.defaultdict(collections.deque)
    lock = threading.Lock()

    def allow(identity):
        now = time.time()
        with lock:
            if len(recent) > RATE_LIMIT_SWEEP:
                for key in list(recent):
                    if not recent[key] or recent[key][-1] < now-60:
                        recent.pop(key, None)
            calls = recent[identity]
            while calls and calls[0] < now-60:
                calls.popleft()
            if len(calls) >= CALLS_PER_MINUTE:
                return False
            calls.append(now)
            return True

    def call_tool(context, params):
        name = params.get('name')
        tool = tools.get(name) if isinstance(name, str) else None
        if not tool:
            raise RpcError(-32602, f'未知工具：{name}')
        arguments = {} if params.get('arguments') is None else params.get('arguments')
        try:
            validate(tool['parameters'], arguments)
            result = HANDLERS[tool['name']](context, arguments)
        except (InvalidArguments, ServiceError) as error:
            return tool_error(str(error))
        except jobs.JobError as error:
            return tool_error(error.detail)
        return dict(content=[dict(type='text', text=json.dumps(result, ensure_ascii=False))], structuredContent=result, isError=False)

    def tool_error(message):
        return dict(content=[dict(type='text', text=message)], isError=True)

    def dispatch(context, method, params):
        if method == 'initialize':
            requested = params.get('protocolVersion')
            return dict(protocolVersion=requested if requested in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
                        capabilities=dict(tools=dict(listChanged=False)),
                        serverInfo=dict(name='drivecinema', title='DriveCinema 云端下载', version='1'),
                        instructions=INSTRUCTIONS)
        if method == 'ping':
            return {}
        if method == 'tools/list':
            return dict(tools=[descriptor(tool) for tool in tools.values()])
        if method == 'tools/call':
            if not allow(context.identity):
                raise RpcError(-32000, '调用过于频繁，请稍后再试。')
            return call_tool(context, params)
        raise RpcError(-32601, f'不支持的方法：{method}')

    @routes.post('/mcp')
    async def endpoint(request: Request, authorization: str | None = Header(default=None)):
        token = authorization[7:] if authorization and authorization.startswith('Bearer ') else ''
        identity = await asyncio.to_thread(ai_access.authenticate, store, token) if token else None
        if not identity:
            return JSONResponse(status_code=401, content={'error': 'invalid_token'},
                                headers={'WWW-Authenticate': 'Bearer realm="DriveCinema MCP"'})
        try:
            message = await request.json()
        except ValueError:
            return JSONResponse(rpc_error(None, -32700, '请求不是有效的 JSON。'))
        if not isinstance(message, dict) or message.get('jsonrpc') != '2.0' or not isinstance(message.get('method'), str):
            return JSONResponse(rpc_error(message.get('id') if isinstance(message, dict) else None, -32600, '无效的 JSON-RPC 请求。'))
        if 'id' not in message:
            return Response(status_code=202)  # Notifications such as notifications/initialized.
        raw_params = message.get('params')
        if raw_params is None:
            params = {}
        elif isinstance(raw_params, dict):
            params = raw_params
        else:
            return JSONResponse(rpc_error(message['id'], -32602, 'params 必须是对象。'))
        try:
            # Tools touch SQLite and the disk; keep them off the event loop.
            result = await asyncio.to_thread(dispatch, Context(store, settings, rates, identity, wakeup=wakeup), message['method'], params)
        except RpcError as error:
            return JSONResponse(rpc_error(message['id'], error.code, error.message))
        return JSONResponse({'jsonrpc': '2.0', 'id': message['id'], 'result': result})

    @routes.get('/mcp')
    def no_stream():
        # This server never pushes messages, so there is no event stream to open.
        return Response(status_code=405, headers={'Allow': 'POST'})

    return routes


def rpc_error(request_id, code, message):
    return {'jsonrpc': '2.0', 'id': request_id, 'error': {'code': code, 'message': message}}
