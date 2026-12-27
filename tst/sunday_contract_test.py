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
from engine.integrations import read_specs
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
            env = {'ASSISTANT_TEST_SUNDAY_ORIGIN': 'https://127.0.0.1:' + str(server.server_port),
                   'ASSISTANT_TEST_SUNDAY_READ_KEY': manage('issue')['key'], 'SSL_CERT_FILE': str(certificate),
                   'NO_PROXY': '127.0.0.1'}
            with patch.object(config, 'ENV', 'test'), patch.dict(os.environ, env):
                tools = {spec.name: spec for spec in read_specs()}
                def call(name, **args):
                    text, failed = asyncio.run(run(tools['sunday_' + name], args))
                    self.assertFalse(failed, text)
                    return json.loads(text)['data']
                self.assertEqual(call('today')['nutrition']['logged_calories'], 0)
                store.dispatch('food_log', {'request_id': 'synthetic', 'event_id': 'breakfast',
                               'description': 'Oats', 'calories': 355, 'protein_g': 12})
                self.assertEqual(call('today')['nutrition']['logged_calories'], 355)
                self.assertIn('daily_metrics', call('schema')['tables'])
                self.assertEqual(call('query', sql='SELECT sum(calories) FROM daily_metrics')['rows'], [[355]])
                self.assertTrue(asyncio.run(run(tools['sunday_query'], {'sql': 'DELETE FROM daily_metrics'}))[1])
                self.assertEqual(call('today')['nutrition']['logged_calories'], 355)
                manage('revoke')
                self.assertTrue(asyncio.run(run(tools['sunday_today'], {}))[1])
