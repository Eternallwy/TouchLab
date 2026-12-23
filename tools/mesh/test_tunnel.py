"""No public connections. Verify that the host-only route is single-purpose."""
import asyncio
import unittest
from contextlib import asynccontextmanager

from tunnel import LOOP, local_origin, relay_address, relay_keys


@asynccontextmanager
async def listener(handler):
    async with await asyncio.start_server(handler, LOOP, 0) as server:
        yield server.sockets[0].getsockname()[1]


class HostRoute(unittest.IsolatedAsyncioTestCase):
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
