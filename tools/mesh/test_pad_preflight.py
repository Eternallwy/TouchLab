"""Offline TLS peer with fragmented records. No adb, sockets or Internet."""
import asyncio
from pathlib import Path
import ssl
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import pad_preflight as probe


IP = "1.2.3.4"
HOST = "fixture.pinggy-free.link"


class PadPipe:
    """A fake adb subprocess with an in-memory TLS server on its other end."""
    def __init__(self, server, response=b'HTTP/1.1 200 OK\r\n\r\n'):
        self.stdin = self
        self.stdout = asyncio.StreamReader()
        self.incoming, self.outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
        self.peer = server.wrap_bio(self.incoming, self.outgoing, server_side=True)
        self.wire, self.request = bytearray(), bytearray()
        self.response = response
        self.closed = self.waited = False
        self.returncode = None
        self.started = asyncio.Event()

    def write(self, data):
        self.started.set()
        self.wire.extend(data)
        self.incoming.write(data)
        try:
            self.peer.do_handshake()
            self.request.extend(self.peer.read(2048))
            if self.response is not None:
                for part in (self.response[:7], self.response[7:]):
                    self.peer.write(part)
        except ssl.SSLWantReadError:
            pass
        while self.outgoing.pending:
            self.stdout.feed_data(self.outgoing.read(47))

    async def drain(self):
        pass

    def close(self):
        self.closed = True

    def kill(self):
        self.returncode = -9
        self.stdout.feed_eof()

    async def wait(self):
        self.waited = True
        return self.returncode


class PadPreflight(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as home:
            config = Path(home)/"fixture.cnf"
            config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n"
                              "[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:"+HOST+",IP:"+IP+"\n")
            subprocess.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes',
                            '-config',config,'-days','1','-keyout','server.key','-out','server.crt'],
                           cwd=home,check=True,capture_output=True,timeout=10)
            cls.server = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            cls.server.load_cert_chain(Path(home)/'server.crt', Path(home)/'server.key')
            cls.client = ssl.create_default_context(cafile=str(Path(home)/'server.crt'))

    async def test_pad_only_tls(self):
        pipe = PadPipe(self.server)
        with patch.object(asyncio, "create_subprocess_exec", return_value=pipe) as spawn:
            self.assertTrue(await probe.check(IP, HOST, self.client))
        args = spawn.await_args.args
        self.assertEqual(args[:4], ('adb','-d','shell','-T'))
        self.assertIn('23046RP50C', args[4])
        self.assertIn('liuqin', args[4])
        self.assertTrue(args[4].endswith('exec toybox nc -4 -n -w 5 -W 6 '+IP+' 443'))
        self.assertNotIn(HOST, args[4])
        self.assertEqual(pipe.request, probe._REQUEST)
        self.assertIn(b'GET /key?v=130 HTTP/1.1', pipe.request)
        self.assertNotIn(b'GET /key', pipe.wire)
        self.assertTrue(pipe.closed and pipe.waited)

    async def test_reject_invalid_routes_before_launch(self):
        with patch.object(asyncio, "create_subprocess_exec") as spawn:
            for address in ('127.0.0.1','10.1.2.3','100.64.0.1','224.0.0.1','::1',IP+';echo',None):
                self.assertFalse(await probe.check(address, HOST, self.client))
            for host in ('pinggy.io', HOST+'.example.com', 'a..pinggy.link', '-a.pinggy.io', None):
                self.assertFalse(await probe.check(IP, host, self.client))
            unverifying = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            unverifying.check_hostname = False
            self.assertFalse(await probe.check(IP, HOST, unverifying))
            spawn.assert_not_called()

    async def test_identity_and_status(self):
        for addr, name, ctx in ((IP, 'other.pinggy.io', self.client),
                                ('1.2.3.5', HOST, self.client),
                                (IP, HOST, ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT))):
            pipe = PadPipe(self.server)
            with patch.object(asyncio, "create_subprocess_exec", return_value=pipe):
                self.assertFalse(await probe.check(addr, name, ctx))
            self.assertFalse(pipe.request)
            self.assertTrue(pipe.closed and pipe.waited)
        for status in (b'HTTP/1.1 403 200 OK\r\n', b'HTTP/1.1 2000 OK\r\n', b'x'*1024):
            pipe = PadPipe(self.server, status)
            with patch.object(asyncio, "create_subprocess_exec", return_value=pipe):
                self.assertFalse(await probe.check(IP, HOST, self.client))
            self.assertTrue(pipe.closed and pipe.waited)

    async def test_self_hosted_ip(self):
        pipe = PadPipe(self.server)
        with patch.object(asyncio, "create_subprocess_exec", return_value=pipe) as spawn:
            self.assertTrue(await probe.check(IP, 'ip', self.client, 8443))
        self.assertIn(b'Host: 127.0.0.1:8443', pipe.request)
        self.assertTrue(spawn.await_args.args[-1].endswith('1.2.3.4 8443'))
        with patch.object(asyncio, "create_subprocess_exec") as spawn:
            for host, port in [('ip', 22), ('ip', 65536), (HOST, 8443), ('IP', 443), ('ip', '8443')]:
                self.assertFalse(await probe.check(IP, host, self.client, port))
            spawn.assert_not_called()

    async def test_stall_and_cancel(self):
        pipe = PadPipe(self.server, None)
        with patch.object(asyncio, "create_subprocess_exec", return_value=pipe), patch.object(probe, "_TIMEOUT", .05):
            self.assertFalse(await probe.check(IP, HOST, self.client))
        self.assertTrue(pipe.closed and pipe.waited)
        pipe = PadPipe(self.server, None)
        with patch.object(asyncio, "create_subprocess_exec", return_value=pipe):
            task = asyncio.create_task(probe.check(IP, HOST, self.client))
            await asyncio.wait_for(pipe.started.wait(), 1)
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertTrue(pipe.closed and pipe.waited)


if __name__ == '__main__':
    unittest.main()
