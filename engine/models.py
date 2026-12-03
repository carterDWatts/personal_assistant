"""Discover selectable models from the subscription harness on this host."""
import os
from engine import config
from engine.runtime.codex import CodexRuntime

async def available():
    result = []
    runtime = CodexRuntime()
    try:
        await runtime.open('Discover available models. No conversation.', [])
        page = await runtime.request('model/list', {'limit': 100})
        for model in page.get('data', []):
            slug = model['model']
            if model.get('hidden') or slug == 'gpt-6-astra':
                continue
            # The phone and watch persist this picker ID across Astra releases.
            selection = 'gpt-6-astra' if slug == config.ASTRA_MODEL else slug
            result.append({'id': 'codex/' + selection, 'runtime': 'codex',
                           'model': slug, 'name': model.get('displayName', slug)})
    except Exception as error:
        print(f'ChatGPT model discovery unavailable ({type(error).__name__}).', flush=True)
    finally:
        await runtime.close()
    if os.environ.get('CLAUDE_CODE_OAUTH_TOKEN'):
        for model in ('fable', 'sonnet', 'opus', 'haiku'):
            result.append({'id': 'claude-agent-sdk/' + model, 'runtime': 'claude-agent-sdk',
                           'model': model, 'name': 'Claude ' + model.title()})
    return result
