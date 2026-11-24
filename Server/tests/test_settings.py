"""Regression tests for the queue setting missing from the deployed Settings class."""
import ast
from pathlib import Path

import pytest
from cryptography.fernet import Fernet

from drivecinema.settings import Settings


def test_default_queue_limit_is_fifteen(tmp_path):
    settings = Settings(data_dir=tmp_path/'state', download_dir=tmp_path/'downloads',
                        encryption_key=Fernet.generate_key().decode())
    assert settings.queued_per_user == 15
    assert settings.active_per_user == 2
    assert settings.active_global == 5
    assert settings.download_stall_seconds == 1800


@pytest.mark.parametrize('override, expected', [(None, 15), ('15', 15), ('23', 23)])
def test_environment_queue_limit(monkeypatch, override, expected):
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY', Fernet.generate_key().decode())
    if override is None:
        monkeypatch.delenv('QUEUED_PER_USER', raising=False)
    else:
        monkeypatch.setenv('QUEUED_PER_USER', override)
    assert Settings.environment().queued_per_user == expected


def test_api_and_worker_reference_defined_settings(tmp_path):
    settings = Settings(data_dir=tmp_path/'state', download_dir=tmp_path/'downloads',
                        encryption_key=Fernet.generate_key().decode())
    source_dir = Path(__file__).resolve().parents[1]/'drivecinema'
    missing = []
    for name in ['api.py', 'worker.py', 'jobs.py', 'nodes.py', 'quota.py', 'store.py', 'mcp.py']:
        for node in ast.walk(ast.parse((source_dir/name).read_text())):
            if not isinstance(node, ast.Attribute):
                continue
            value = node.value
            is_settings = isinstance(value, ast.Name) and value.id == 'settings'
            is_self_settings = (isinstance(value, ast.Attribute) and value.attr == 'settings'
                                and isinstance(value.value, ast.Name) and value.value.id == 'self')
            if (is_settings or is_self_settings) and not hasattr(settings, node.attr):
                missing.append(f'{name}:{node.lineno}: {node.attr}')
    assert not missing


def test_environment_active_global_can_route_new_jobs_to_nodes(monkeypatch):
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY', Fernet.generate_key().decode())
    monkeypatch.delenv('ACTIVE_GLOBAL', raising=False)
    assert Settings.environment().active_global == 5
    monkeypatch.setenv('ACTIVE_GLOBAL', '0')
    assert Settings.environment().active_global == 0


def test_environment_download_stall_timeout(monkeypatch):
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY', Fernet.generate_key().decode())
    monkeypatch.delenv('DOWNLOAD_STALL_SECONDS', raising=False)
    assert Settings.environment().download_stall_seconds == 1800
    monkeypatch.setenv('DOWNLOAD_STALL_SECONDS', '3600')
    assert Settings.environment().download_stall_seconds == 3600


def test_environment_seed_ratio_limit(monkeypatch):
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY', Fernet.generate_key().decode())
    monkeypatch.delenv('SEED_RATIO_LIMIT', raising=False)
    assert Settings.environment().seed_ratio_limit == 2
    monkeypatch.setenv('SEED_RATIO_LIMIT', '0')
    assert Settings.environment().seed_ratio_limit == 0


def test_encryption_key_can_come_from_a_file(monkeypatch, tmp_path):
    key = Fernet.generate_key().decode()
    (tmp_path/'encryption.key').write_text(key+'\n')
    monkeypatch.delenv('DRIVECINEMA_ENCRYPTION_KEY', raising=False)
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY_FILE', str(tmp_path/'encryption.key'))
    assert Settings.environment().encryption_key == key
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY', 'from-environment')
    assert Settings.environment().encryption_key == 'from-environment'
    monkeypatch.delenv('DRIVECINEMA_ENCRYPTION_KEY')
    monkeypatch.setenv('DRIVECINEMA_ENCRYPTION_KEY_FILE', str(tmp_path/'missing.key'))
    with pytest.raises(KeyError):
        Settings.environment()
