"""No public connections. Verify that the host-only route is single-purpose."""
import asyncio
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from contextlib import asynccontextmanager

from tunnel import BRIDGE, LOOP, local_origin, pad_check_command, relay_address, relay_command, relay_keys, relay_video_budget


@asynccontextmanager
async def listener(handler):
    async with await asyncio.start_server(handler, LOOP, 0) as server:
        yield server.sockets[0].getsockname()[1]


class HostRoute(unittest.IsolatedAsyncioTestCase):
    def test_burst_opt_in_only_for_self_hosted_pad_checks(self):
        for flag, enabled in [('1', True), ('0', False), ('yes', False)]:
            with patch.dict('os.environ', TOUCHLAB_PAD_BURST=flag):
                self.assertNotIn('--burst', pad_check_command(None))
                self.assertEqual('--burst' in pad_check_command('ops@1.2.3.4'), enabled)
        with patch.dict('os.environ', TOUCHLAB_PAD_BURST='6mbps'):
            self.assertNotIn('--burst-6mbps', pad_check_command(None))
            self.assertEqual(pad_check_command('ops@1.2.3.4')[-1], '--burst-6mbps')

    def test_video_budget_scoped_to_server(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = 'ops@1.2.3.4'
            profile = Path(tmp)/'rate'
            self.assertIsNone(relay_video_budget(target, 443, profile))
            profile.write_text(target+' 2800000\n')
            self.assertEqual(relay_video_budget(target, 443, profile), 2800000)
            self.assertIsNone(relay_video_budget(target, 8443, profile))
            self.assertIsNone(relay_video_budget('ops@4.3.2.1', 443, profile))
            for value in ['0','2800000 extra','+2800000','30000001','800000','280000０']:
                profile.write_text(target+' '+value)
                self.assertIsNone(relay_video_budget(target, 443, profile))

    def test_service_only_mode_cannot_silently_fall_back(self):
        for port, duration, udp in [(443, 900, False), (8443, 900, True), (443, 901, True)]:
            with self.assertRaises(RuntimeError):
                relay_command(port, 51234, duration, udp, True)
        for limit in (900, 115):
            command = relay_command(443, 51234, limit, True, True)
            self.assertIn('/run/touchlab-relay.sock', command)
            self.assertNotIn('class Relay', command)
            self.assertTrue(command.endswith(f'51234 {limit}'))

    async def test_ssh_bridge_closes_the_service_lease(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            target = str(Path(folder)/'relay.sock')
            closed = asyncio.Event()
            async def serve(reader, writer):
                try:
                    writer.write(await reader.readline())
                    await writer.drain()
                    if not await reader.read(1):
                        closed.set()
                finally:
                    writer.close()
            program = BRIDGE.replace('/run/touchlab-relay.sock', target)
            async with await asyncio.start_unix_server(serve, path=target):
                proc = await asyncio.create_subprocess_exec(
                    sys.executable, '-I', '-B', '-u', '-c', program, '51234', '115',
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
                try:
                    self.assertEqual(await asyncio.wait_for(proc.stdout.readline(), 3), b'51234 115\n')
                finally:
                    proc.stdin.close()
                    self.assertEqual(await asyncio.wait_for(proc.wait(), 3), 0)
                await asyncio.wait_for(closed.wait(), 2)

    def test_session_scoped_relay_keys(self):
        host, pad, pin = 'a'*32, 'b'*32, '0'*64
        record = relay_keys(host, pad, pin)
        self.assertEqual(record, (
            b'64e04b1459bb3b01268c9a1602749a003f972087074540643766b781b6d88c07 '
            b'e3738115c23663e4121fb20c0e7c0f26c668da4c978f1161ba0b647863e0fc8e\n'))
        self.assertEqual(relay_keys(pad, host, pin).split(), record.split()[::-1])
        self.assertFalse(set(record.split()) & set(relay_keys(host, pad, '1'*64).split()))
        for bad in ((host, host, pin), (host, pad, pin+'\n'), (host, pad, '')):
            with self.assertRaises(RuntimeError):
                relay_keys(*bad)

    def test_relay_address(self):
        for port in (443,1024,65535):
            self.assertEqual(relay_address('ops@1.2.3.4',port), ('1.2.3.4',port))
        for target,port in [('ops@10.0.0.2',443),('ops@224.0.0.1',443),('-t@1.2.3.4',443),
                            ('ops@1.2.3.4;echo',443),('ops@1.2.3.4',22),('ops@1.2.3.4',65536)]:
            with self.assertRaises(RuntimeError):
                relay_address(target, port)

    async def test_exact_target_only(self):
        accepted=[]
        async def fixture(reader,writer):
            accepted.append(True)
            try:
                data=await reader.read(32)
                writer.write(data)
                await writer.drain()
            finally:
                writer.close()

        endpoint=('192.0.2.3',12345)
        async with listener(fixture) as port:
            async def connect(r,w):
                await local_origin(r,w,endpoint,port)
            async with listener(connect) as proxy:
                async def request(line,valid=False):
                    r,w=await asyncio.open_connection(LOOP,proxy)
                    try:
                        w.write(line+b' HTTP/1.1\r\n\r\n')
                        await w.drain()
                        if valid:
                            self.assertIn(b' 200 ',await asyncio.wait_for(r.readuntil(b'\r\n\r\n'),1))
                            w.write(b'fixture')
                            await w.drain()
                            self.assertEqual(await asyncio.wait_for(r.readexactly(7),1),b'fixture')
                        else:
                            self.assertEqual(await asyncio.wait_for(r.read(),1),b'')
                    finally:
                        w.close()
                        await w.wait_closed()

                for line in (b'CONNECT 192.0.2.3:12346',b'CONNECT 127.0.0.1:12345',
                             b'CONNECT 192.0.2.3:12345@localhost',b'GET /'):
                    await request(line)
                self.assertEqual(accepted,[])
                await request(b'CONNECT 192.0.2.3:12345',True)
                self.assertEqual(accepted,[True])


if __name__=='__main__':
    unittest.main()
