#!/usr/bin/env python3
"""Install a loopback Codex gateway and configure the installed Claude Code."""
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import secrets
import shutil
import subprocess
import tarfile
import tempfile
import time
import tomllib
import urllib.error
import urllib.request
import urllib.parse
from fix_context import configure_context


def write_private(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        os.chmod(f.name, 0o600)
        f.write(content.encode() if isinstance(content, str) else content)
    os.replace(f.name, path)


def main():
    os.umask(0o077)
    home = Path.home()
    root = home / '.local/share/claude-code-codex'
    auth_dir = root / 'auth'
    config = tomllib.loads((home / '.codex/config.toml').read_text())
    auth = json.loads((home / '.codex/auth.json').read_text())
    tokens = auth.get('tokens') or {}
    if platform.system() != 'Darwin' or not shutil.which('claude'):
        raise RuntimeError('Requires macOS and an installed Claude Code')
    if config.get('model_provider') not in (None, 'openai'):
        raise RuntimeError('Custom Codex provider requires separate gateway configuration')
    if not tokens.get('access_token') or not tokens.get('refresh_token'):
        raise RuntimeError('Run codex login first: ChatGPT authentication is required')
    model = config['model']
    effort = config.get('model_reasoning_effort', 'medium')
    settings_path = home / '.claude/settings.json'
    settings = json.loads(settings_path.read_text()) if settings_path.exists() else {}
    root.mkdir(parents=True, exist_ok=True)
    root.chmod(0o700)
    auth_dir.mkdir(exist_ok=True, mode=0o700)
    proxy = next((os.environ[k] for k in
                  ('HTTPS_PROXY', 'https_proxy', 'ALL_PROXY', 'all_proxy', 'HTTP_PROXY', 'http_proxy')
                  if os.environ.get(k)), '')
    if proxy:
        parsed_proxy = urllib.parse.urlsplit(proxy)
        if parsed_proxy.scheme not in ('socks5', 'socks5h', 'http', 'https') or not parsed_proxy.hostname:
            raise RuntimeError('Unsupported proxy URL in the environment')
        # CLIProxyAPI's SOCKS transport resolves destinations through the proxy.
        if proxy.startswith('socks5h://'):
            proxy = 'socks5://' + proxy[len('socks5h://'):]
        print(f'Upstream proxy: {parsed_proxy.scheme}://{parsed_proxy.hostname}:{parsed_proxy.port}')
    else:
        print('No proxy in environment. For a blocked direct connection, set ALL_PROXY before running.')

    # Pin the downloaded binary and verify it before execution.
    arch = {'arm64': 'aarch64', 'x86_64': 'amd64'}[platform.machine()]
    digests = {
        'aarch64': 'ce345e8aca90dc76620fedeffd4eb1b6114d6d407474c52df4eff038ab9c34a6',
        'amd64': 'e03306c2017953cb7b02324aa458af180da1c8c8615f6c2c762d6dcf81be2137',
    }
    url = ('https://github.com/router-for-me/CLIProxyAPI/releases/download/v8.1.8/'
           f'CLIProxyAPI_8.1.8_darwin_{arch}.tar.gz')
    binary = root / 'cli-proxy-api'
    if not binary.exists():
        print('Downloading CLIProxyAPI v8.1.8...', flush=True)
        with urllib.request.urlopen(url, timeout=120) as response:
            archive = response.read()
        if hashlib.sha256(archive).hexdigest() != digests[arch]:
            raise RuntimeError('Gateway checksum mismatch')
        import io
        with tarfile.open(fileobj=io.BytesIO(archive), mode='r:gz') as tar:
            members = [m for m in tar.getmembers()
                       if m.isfile() and Path(m.name).name.lower() in ('cli-proxy-api', 'cliproxyapi')]
            if len(members) != 1:
                raise RuntimeError('Unexpected gateway archive layout')
            write_private(binary, tar.extractfile(members[0]).read())
        binary.chmod(0o700)
    label = 'local.claude-code-codex'
    domain = f'gui/{os.getuid()}'
    # Stop the watcher before rewriting configuration or credentials.
    subprocess.run(['launchctl', 'bootout', f'{domain}/{label}'], capture_output=True)

    # Import the existing login without printing it or modifying Codex's files.
    claims = json.loads(base64.urlsafe_b64decode(tokens['access_token'].split('.')[1] + '==='))
    imported = {k: tokens[k] for k in ('id_token', 'access_token', 'refresh_token', 'account_id')
                if tokens.get(k)}
    imported.update(type='codex', last_refresh=auth.get('last_refresh'),
                    expired=datetime.datetime.fromtimestamp(
                        claims['exp'], datetime.timezone.utc).isoformat().replace('+00:00', 'Z'))
    identity = tokens.get('id_token', '')
    if identity:
        imported['email'] = json.loads(base64.urlsafe_b64decode(
            identity.split('.')[1] + '===')).get('email', '')
    # Preserve a gateway-refreshed login on repeated installs.
    credential = auth_dir / 'codex.json'
    if not credential.exists():
        write_private(credential, json.dumps(imported))
    key_file = root / 'gateway-key'
    key = key_file.read_text().strip() if key_file.exists() else secrets.token_urlsafe(32)
    write_private(key_file, key)
    gateway_config = {
        'config-version': 8,
        'server': {'host': '127.0.0.1', 'port': 18317},
        'oauth': {'auth-dir': str(auth_dir)},
        'access': {'api-keys': [key]},
        'routing': {'retry': {'request-retry': 2}},
        'management': {'allow-remote': False, 'secret-key': '', 'disable-control-panel': True},
        'requests': {'proxy-url': proxy,
                     'payload': {'override': [{'models': [{'name': model, 'protocol': 'codex'}],
                                               'params': {'reasoning.effort': effort}}]}},
    }
    # Block-style root lets the gateway safely append its generated server ID.
    write_private(root / 'config.yaml', '\n'.join(
        f'{json.dumps(k)}: {json.dumps(v)}' for k, v in gateway_config.items()) + '\n')
    plist = home / 'Library/LaunchAgents' / (label + '.plist')
    write_private(plist, plistlib.dumps({
        'Label': label, 'ProgramArguments': [str(binary), '-config', str(root / 'config.yaml')],
        'WorkingDirectory': str(root), 'RunAtLoad': True, 'KeepAlive': True,
        'StandardOutPath': str(root / 'gateway.log'),
        'StandardErrorPath': str(root / 'gateway-error.log'),
        'EnvironmentVariables': {k: v for k, v in os.environ.items()
                                 if k.lower() in ('http_proxy', 'https_proxy', 'all_proxy', 'no_proxy')},
    }))
    subprocess.run(['launchctl', 'bootstrap', domain, str(plist)], check=True)
    local = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for attempt in range(40):
        try:
            req = urllib.request.Request('http://127.0.0.1:18317/v1/models',
                                         headers={'Authorization': 'Bearer ' + key})
            with local.open(req, timeout=2) as response:
                json.load(response)
            break
        except (OSError, urllib.error.URLError):
            if attempt == 39:
                raise RuntimeError(f'Gateway did not start; see {root}/gateway-error.log')
            time.sleep(0.5)
    # Verify the full Anthropic -> Codex path before changing Claude's settings.
    print(f'Checking {model} through the gateway...', flush=True)
    req = urllib.request.Request('http://127.0.0.1:18317/v1/messages',
        data=json.dumps({'model': model, 'max_tokens': 128,
                         'messages': [{'role': 'user', 'content': 'Reply with OK.'}]}).encode(),
        headers={'Content-Type': 'application/json', 'x-api-key': key,
                 'anthropic-version': '2023-06-01'})
    try:
        with local.open(req, timeout=120) as response:
            result = json.load(response)
    except urllib.error.HTTPError as exc:
        raise RuntimeError(
            f'Gateway model check returned HTTP {exc.code}. '
            f'Upstream proxy {"is configured" if proxy else "is NOT configured"}. '
            f'See {root}/gateway.log. Claude settings were not changed.') from None
    if result.get('type') != 'message' or not result.get('content'):
        raise RuntimeError('Unexpected gateway response; Claude settings were not changed')
    if settings_path.exists():
        backup = settings_path.with_name('settings.json.before-codex-' + str(time.time_ns()))
        shutil.copy2(settings_path, backup)
    settings['model'] = model
    env = settings.setdefault('env', {})
    env.update(ANTHROPIC_BASE_URL='http://127.0.0.1:18317', ANTHROPIC_AUTH_TOKEN=key,
               ANTHROPIC_API_KEY='', ANTHROPIC_MODEL=model,
               ANTHROPIC_DEFAULT_OPUS_MODEL=model, ANTHROPIC_DEFAULT_SONNET_MODEL=model,
               ANTHROPIC_DEFAULT_HAIKU_MODEL=model, CLAUDE_CODE_SUBAGENT_MODEL=model,
               CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC='1')
    configure_context(settings, home)
    write_private(settings_path, json.dumps(settings, indent=2) + '\n')
    print(f'Configured Claude Code: {model}, reasoning={effort}. Start: claude')


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        # Do not print HTTP response bodies, which may contain credentials.
        raise SystemExit(f'Installation failed: {exc}') from None
