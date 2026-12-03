#!/usr/bin/env python3
"""Declare the Codex model's cached context window in Claude Code settings."""
import json
import os
from pathlib import Path
import shutil
import tempfile
import time


def configure_context(settings, home):
    model = settings['model']
    cache = json.loads((home / '.codex/models_cache.json').read_text())
    entry = next((m for m in cache.get('models', []) if m.get('slug') == model), None)
    if not entry or not isinstance(entry.get('context_window'), int) or entry['context_window'] <= 0:
        raise RuntimeError(f'No context window found in Codex model cache for {model}')
    window = entry['context_window']
    settings.setdefault('env', {}).update(
        CLAUDE_CODE_MAX_CONTEXT_TOKENS=str(window),
        ANTHROPIC_CUSTOM_MODEL_OPTION=model,
        ANTHROPIC_CUSTOM_MODEL_OPTION_NAME=entry.get('display_name') or model,
    )
    return window


def main():
    home = Path.home()
    target = home / '.claude/settings.json'
    settings = json.loads(target.read_text())
    window = configure_context(settings, home)
    backup = target.with_name('settings.json.before-context-' + str(time.time_ns()))
    shutil.copy2(target, backup)
    backup.chmod(0o600)
    with tempfile.NamedTemporaryFile(dir=target.parent, mode='w', delete=False) as f:
        os.chmod(f.name, 0o600)
        json.dump(settings, f, indent=2)
        f.write('\n')
    os.replace(f.name, target)
    print(f'Configured {settings["model"]}: {window} context tokens. Restart Claude Code.')


if __name__ == '__main__':
    main()
