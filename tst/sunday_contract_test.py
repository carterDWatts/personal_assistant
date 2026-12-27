"""Optional local contract test. SUNDAY_TEST_SOURCE points to a Sunday checkout."""
import asyncio
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

from engine import config
from engine.integrations import accounts, read_specs
from engine.tools import run


@unittest.skipUnless(os.environ.get('SUNDAY_TEST_SOURCE'), 'requires a Sunday source checkout')
class SundayContract(unittest.TestCase):
    def test_live_https_pull_against_temporary_store(self):
        with patch.object(sys, 'path', [os.environ['SUNDAY_TEST_SOURCE'], *sys.path]):
            from grocery import Store
            from web import make_server
            tmp = tempfile.TemporaryDirectory()
            self.addCleanup(tmp.cleanup)
            root = Path(tmp.name)
            certificate, keyfile = root / 'local.pem', root / 'local.key'
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                            '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
                            '-keyout', keyfile, '-out', certificate], check=True, capture_output=True)
            store = Store(root / 'fixture.sqlite')
            server = make_server(store, '127.0.0.1', 0, 'https://localhost', '', dev=True)
            self.addCleanup(server.server_close)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(certificate, keyfile)
            server.socket = context.wrap_socket(server.socket, server_side=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.shutdown)
            session = server.auth.login({'token': server.auth.issue('pair')}, 'pair')
            def manage(mode):
                return server.auth.bunny_access(session, {'mode': mode, 'account_id': 'owner'})
            name, base, path = accounts.PROVIDERS['sunday']
            local = base.replace('https://sunday.carterwatts.xyz', f'https://127.0.0.1:{server.server_port}')
            self.assertTrue(local.startswith('https://127.0.0.1:'))
            env = {'REQUESTS_CA_BUNDLE': str(certificate), 'NO_PROXY': '127.0.0.1'}
            saved = {}
            with (patch.object(config, 'ENV', 'test'), patch.dict(os.environ, env),
                  patch.dict(accounts.PROVIDERS, sunday=(name, local, path)),
                  patch.object(accounts, 'status', return_value={}),
                  patch.object(accounts.keyring, 'get_password', side_effect=lambda s, a: saved.get((s, a))),
                  patch.object(accounts.keyring, 'set_password', side_effect=lambda s, a, k: saved.update({(s, a): k}))):
                tools = {spec.name: spec for spec in read_specs()}
                def call(name, **args):
                    text, failed = asyncio.run(run(tools['sunday_' + name], args))
                    self.assertFalse(failed, text)
                    return json.loads(text)['data']
                def needs_connection():
                    text, failed = asyncio.run(run(tools['sunday_today'], {}))
                    self.assertTrue(failed)
                    self.assertEqual(json.loads(text)['connection_action'], 'sunday_connect')
                needs_connection()
                accounts.connect('sunday', manage('issue')['key'])
                self.assertEqual(call('today')['nutrition']['logged_calories'], 0)
                store.dispatch('food_log', {'request_id': 'synthetic', 'event_id': 'breakfast',
                               'description': 'Oats', 'calories': 355, 'protein_g': 12})
                self.assertEqual(call('today')['nutrition']['logged_calories'], 355)
                self.assertIn('daily_metrics', call('schema')['tables'])
                self.assertEqual(call('query', sql='SELECT sum(calories) FROM daily_metrics')['rows'], [[355]])
                self.assertTrue(asyncio.run(run(tools['sunday_query'], {'sql': 'DELETE FROM daily_metrics'}))[1])
                self.assertEqual(call('today')['nutrition']['logged_calories'], 355)
                replacement = manage('issue')['key']
                needs_connection()
                accounts.connect('sunday', replacement)
                self.assertEqual(call('today')['nutrition']['logged_calories'], 355)
                manage('revoke')
                needs_connection()
