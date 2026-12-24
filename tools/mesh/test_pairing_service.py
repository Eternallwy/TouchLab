import asyncio
import json
import unittest

if __package__:
    from .pairing_service import Rooms, parse_request
else:
    from pairing_service import Rooms, parse_request

HOST = 'h'*43


class FakeRoom:
    def __init__(self):
        self.alive = True
        self.closed = 0

    async def start(self):
        await asyncio.sleep(0)
        return 'a'*64, 8444, 'x'*40, 'y'*40

    def healthy(self):
        return self.alive

    async def close(self):
        self.closed += 1
        self.alive = False


class Lifecycle(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.now = 0.
        self.rooms = Rooms(HOST, FakeRoom, lambda: self.now)

    async def call(self, op, code, data=None, token=HOST):
        status, result = await self.rooms.handle(op, token, {} if data is None else data)
        self.assertEqual(status, code)
        if code != 200:
            self.assertEqual(result, {})
        return result

    async def invite(self):
        self.created = await self.call('create', 200)
        self.room = {'room': self.created['room']}
        self.ticket = self.created['ticket']
        return self.rooms.backend

    async def test_claim_and_host_limits(self):
        await self.call('create', 401, token='0'*43)
        await self.call('create', 400, {'appKey':'secret'})
        backend = await self.invite()
        await self.call('create', 409)
        await self.call('activate',409,self.room)
        await self.call('renew',409,self.room)
        await self.call('claim',401,self.room,'0'*43)
        await self.call('claim',410,{'room':'z'*22},self.ticket)
        first, second = await asyncio.gather(*(
            self.rooms.handle('claim', self.ticket, self.room) for _ in range(2)))
        self.assertEqual(sorted((first[0],second[0])), [200,410])
        pad = dict([first,second])[200]
        self.assertNotEqual(pad['key'], self.created['key'])
        self.assertNotIn('ticket', pad)
        self.assertEqual((pad['ttl'],self.created['ttl']), (60,120))
        await self.call('renew',409,self.room)
        await self.call('activate',401,self.room,self.ticket)
        await self.call('activate',200,self.room)
        await self.call('activate',409,self.room)
        await self.call('renew',401,self.room,self.ticket)
        await self.call('end',401,self.room,self.ticket)
        self.now += 55
        self.assertEqual((await self.call('renew',200,self.room))['ttl'],60)
        await self.call('end',200,self.room)
        self.assertEqual(backend.closed,1)
        await self.call('renew',410,self.room)
        await self.call('claim',410,self.room,self.ticket)

    async def test_invite_and_request_deadlines(self):
        backend = await self.invite()
        self.now += 120
        await self.call('claim',410,self.room,self.ticket)
        self.assertEqual(backend.closed,1)
        old_room, old_ticket = self.room, self.ticket
        backend = await self.invite()
        await self.call('claim',410,old_room,old_ticket)
        self.now += 119
        await self.call('claim',200,self.room,self.ticket)
        await self.call('end',410,old_room)
        self.now += 60
        await self.call('activate',410,self.room)
        self.assertEqual(backend.closed,1)

    async def test_no_extension_past_room_deadline(self):
        backend = await self.invite()
        await self.call('claim',200,self.room,self.ticket)
        await self.call('activate',200,self.room)
        for delta in range(20,900,20):
            self.now = delta
            lease = await self.call('renew',200,self.room)
            self.assertEqual(lease['ttl'], min(60,900-delta))
        self.now += 20
        await self.rooms.sweep()
        self.assertEqual(backend.closed,1)
        self.assertIsNone(self.rooms.backend)

    async def test_cleanup_and_throttle(self):
        for _ in range(3):
            backend = await self.invite()
            backend.alive = False
            await self.rooms.sweep()
            self.assertEqual(backend.closed,1)
        await self.call('create',429)
        self.now += 10
        await self.invite()
        status = await self.call('status',200)
        self.assertEqual(status,dict(phase='invited', created=4, claimed=0, expired=3))
        await self.call('status',401,token=self.ticket)
        await self.rooms.close()

    async def test_no_double_reservations(self):
        results = await asyncio.gather(*(self.rooms.handle('create', HOST, {}) for _ in range(5)))
        self.assertEqual([code for code, _ in results], [200,409,409,409,409])
        await self.rooms.close()

    async def test_failed_provision_is_cleaned(self):
        backend = FakeRoom()
        async def fail():
            raise RuntimeError()
        backend.start = fail
        self.rooms.factory = lambda: backend
        with self.assertRaises(RuntimeError):
            await self.rooms.handle('create',HOST,{})
        self.assertEqual(backend.closed,1)
        self.assertIsNone(self.rooms.backend)

    async def test_strict_api_framing(self):
        async def parse(body, extra='', route='/v1/create'):
            reader = asyncio.StreamReader(limit=8192)
            reader.feed_data((f'POST {route} HTTP/1.1\r\nHost: localhost\r\n'
                              f'Content-Type: application/json\r\nAuthorization: Bearer {HOST}\r\n'
                              f'{extra}Content-Length: {len(body)}\r\n\r\n{body}').encode('ascii'))
            reader.feed_eof()
            return await parse_request(reader)
        self.assertEqual(await parse('{}'),('create',HOST,{}))
        for duplicate in ('Transfer-Encoding: chunked','Content-Length: 2','Authorization: Bearer abc',' Host: foo'):
            with self.assertRaises(ValueError):
                await parse('{}', duplicate+'\r\n')
        for body in ('{"a":1,"a":2}',json.dumps({'k':'x'*128}),'{""}'):
            with self.assertRaises(ValueError):
                await parse(body)
        with self.assertRaises(ValueError):
            await parse('{}',route='/v1/claim?ticket=private')
