#!/usr/bin/env python3
"""Local fixtures. No device, WLAN listener or download; use cached Headscale."""
import asyncio
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import pwd
import re
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import headscale as lab
else:
    import headscale as lab


def node(home):
    text = (home/'derp.yaml').read_text()
    assert text.startswith('regions:\n  999: ')
    [only] = json.loads(text.split('999: ',1)[1])['nodes']
    return only


def child(mode):
    # Run this fixture exclusively on a loopback socket. Never consume a
    # real device's bootstrap file or send a packet to a non-local address.
    path = Path(os.environ['TOUCHLAB_MESH_FILE'])
    assert stat.S_IMODE(path.stat().st_mode)==0o600
    assert os.environ['HOME']==pwd.getpwuid(os.getuid()).pw_dir and os.environ['PATH']
    assert {k for k in os.environ if k.startswith('TOUCHLAB_')}=={
        'TOUCHLAB_CONTROL_URL','TOUCHLAB_MESH_FILE'}
    data = path.read_text()
    assert data.count('\n')==1 and data.endswith('\n')
    kind,control,mac,address_or_pin,a,b = data.strip().split(' ')
    assert (kind,mac)==(mode,lab.LOOP)
    assert a!=b and all(re.fullmatch(r'[A-Za-z0-9_-]{16,192}',s) for s in (a,b))
    config = node(path.parent)
    assert config['hostname']==config['ipv4']==lab.LOOP and config['stunport']==-1
    endpoint = mode.startswith('wan-')
    if endpoint:
        assert re.fullmatch('[0-9a-f]{64}',address_or_pin)
        assert 'sha256-raw:'+address_or_pin==config['certname']
        assert int(control)==config['derpport']
        assert os.environ['TOUCHLAB_CONTROL_URL']==f'https://127.0.0.1:{control}'
    else:
        assert address_or_pin=='127.0.0.2'
        assert os.environ['TOUCHLAB_CONTROL_URL']==f'http://127.0.0.1:{control}'
    tls = ssl.create_default_context(cafile=str(path.parent/'server.crt'))

    def request(headers):
        with socket.create_connection((lab.LOOP,config['derpport']),timeout=3) as raw:
            with tls.wrap_socket(raw,server_hostname=lab.LOOP) as s:
                pin = 'sha256-raw:'+hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest()
                assert pin==config['certname']
                s.sendall(headers+b'\r\n\r\n')
                return s.recv(4096)
    for route in (b'/health',b'/api/v1/node',b'/derp?to=/health',b'/key',b'/derp/../health'):
        assert request(b'GET '+route+b' HTTP/1.1\r\nHost: localhost\r\nUpgrade: DERP\r\nConnection: Upgrade').startswith(b'HTTP/1.1 403 ')
    for route in (b'/derp/probe',b'/derp/latency-check'):
        assert request(b'GET '+route+b' HTTP/1.1\r\nHost: localhost').startswith(b'HTTP/1.1 200 ')
    key = request(b'GET /key?v=130 HTTP/1.1\r\nHost: localhost')
    control = (b'POST /ts2021 HTTP/1.1\r\nHost: localhost\r\nConnection: upgrade\r\nContent-Length: 0'
               b'\r\nUpgrade: tailscale-control-protocol\r\nX-Tailscale-Handshake: dGVzdA==')
    # A disposable dummy handshake only verifies the HTTP upgrade. It is not
    # a registration and must never be counted as a connected node.
    if endpoint:
        assert key.startswith(b'HTTP/1.1 200 ')
        assert request(control).startswith(b'HTTP/1.1 101 ')
    else:
        assert key.startswith(b'HTTP/1.1 403 ')
        assert request(control).startswith(b'HTTP/1.1 403 ')
    headers = b'GET /derp HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: DERP'
    assert request(headers+b'\r\nContent-Length: 1').startswith(b'HTTP/1.1 403 ')
    assert request(headers+b'\r\nTransfer-Encoding: chunked').startswith(b'HTTP/1.1 403 ')
    response = request(headers)
    assert response.startswith(b'HTTP/1.1 101 ') and b'\r\nUpgrade: DERP\r\n' in response


class LocalOnly(unittest.IsolatedAsyncioTestCase):
    async def test_control_trace_counts_only(self):
        # The two in-memory streams model a completed control upgrade. Close
        # the remote end first and verify the trace does not include payloads.
        client=asyncio.StreamReader()
        backend=asyncio.StreamReader()
        client.feed_data(b'POST /ts2021 HTTP/1.1\r\nConnection: Upgrade\r\n'
                         b'Upgrade: tailscale-control-protocol\r\n'
                         b'X-Tailscale-Handshake: SEARCHME\r\n\r\nclientdata')
        backend.feed_data(b'HTTP/1.1 101 Switching Protocols\r\n'
                          b'Upgrade: tailscale-control-protocol\r\n\r\nserverdata')
        class Sink:
            def __init__(self):
                self.data=bytearray()
            def write(self,data):
                self.data.extend(data)
            async def drain(self):
                if self.data.endswith(b'serverdata'):
                    client.feed_eof()
            def close(self):
                pass
        reply,send=Sink(),Sink()
        trace=io.StringIO()
        with patch.object(lab.asyncio,'open_connection',return_value=(backend,send)), redirect_stdout(trace):
            await asyncio.wait_for(lab.bridge(client,reply,10001,None,filtered=True,endpoint=True,trace=True),1)
        self.assertTrue(send.data.endswith(b'clientdata'))
        self.assertTrue(reply.data.endswith(b'serverdata'))
        self.assertRegex(trace.getvalue(),r'^WAN_REQUEST control\nWAN_UPGRADE control\nWAN_STREAM_END control remote ms \d+ in 10 out 10\n$')

    async def test_synthetic_relay_pacing(self):
        data=bytes(range(256))*21
        stream=asyncio.StreamReader()
        stream.feed_data(data)
        stream.feed_eof()
        sent=bytearray()
        times=[]
        loop=asyncio.get_running_loop()
        class Sink:
            def write(self,buf):
                sent.extend(buf)
                times.append((loop.time(),len(sent)))
            async def drain(self):
                pass
        start=loop.time()
        await lab.paced_pump(stream,Sink(),125000)
        self.assertEqual(sent,data)
        self.assertGreaterEqual(len(times),3)
        for when,total in times:
            self.assertGreaterEqual(when-start,total/125000-0.004)

    def test_addresses(self):
        for addr in ('10.9.8.7','172.31.255.1','192.168.1.2'):
            self.assertEqual(lab.device_args(addr,'10.1.1.1','direct')[0],addr)
        for addr in ('127.0.0.1','172.32.1.1','100.64.0.1','172.15.255.1','169.254.1.1',
                     '0.0.0.0','localhost','::1','10.1.1.1','192.0.2.3'):
            with self.assertRaises((RuntimeError,ValueError)):
                lab.device_args(addr,'10.1.1.1','relay')
            with self.assertRaises((RuntimeError,ValueError)):
                lab.device_args('10.1.1.1',addr,'relay')
            with self.assertRaises((RuntimeError,ValueError)):
                lab.device_args('10.1.1.1',addr,'auto',endpoint=True)
        with self.assertRaises(RuntimeError):
            lab.device_args('10.1.1.1','10.1.1.2','other')
        with self.assertRaises(RuntimeError):
            lab.device_args('10.1.1.1','10.1.1.2','auto')
        for mode in ('auto','direct','relay'):
            self.assertEqual(lab.device_args('10.1.1.1','10.1.1.2',mode,endpoint=True)[2],'wan-'+mode)

    async def test_auto_map(self):
        loop=asyncio.get_running_loop()
        loop.slow_callback_duration=3
        with patch.object(loop,'getaddrinfo',return_value=[
                (0,0,0,'',('127.0.0.1',3478)),(0,0,0,'',('162.159.207.0',3478))]):
            self.assertEqual(await lab.discover_stun(),'162.159.207.0')
        with patch.object(loop,'getaddrinfo',side_effect=socket.gaierror()):
            self.assertIsNone(await lab.discover_stun())
        for ip in ('127.0.0.1','10.0.0.5','::1','162.159.2.3:3478','141.101.128.1'):
            self.assertFalse(lab.allowed_stun(ip))
        with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp:
            home=Path(tmp)
            for addr in (None,'162.159.207.0'):
                lab.settings(home,('192.0.2.2',443),endpoint=True,hostname='trial.x.pinggy-free.link',stun_ipv4=addr)
                nodes=json.loads((home/'derp.yaml').read_text().split('999: ',1)[1])['nodes']
                self.assertEqual(nodes[0]['stunport'],-1)
                self.assertEqual(len(nodes),1+int(bool(addr)))
                if addr:
                    self.assertEqual(nodes[1],dict(name='999stun',regionid=999,hostname='stun.cloudflare.com',
                                     ipv4=addr,ipv6='none',stunport=3478,stunonly=True))

    def test_self_hosted_ip_map(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp:
            home = Path(tmp)
            lab.settings(home,('1.2.3.4',8443),endpoint=True,hostname='ip')
            entry=node(home)
            self.assertEqual((entry['hostname'],entry['ipv4'],entry['derpport']),('1.2.3.4','1.2.3.4',8443))
            cert=subprocess.check_output(['/usr/bin/openssl','x509','-in',home/'server.crt','-text','-noout'],text=True)
            self.assertIn('IP Address:1.2.3.4',cert)
            self.assertNotIn('DNS:ip',cert)

    def test_advertised_map(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp:
            home = Path(tmp)
            _,_,port,stun = lab.settings(home,('192.168.1.2',12345),endpoint=True)
            entry = node(home)
            self.assertEqual((entry['hostname'],entry['ipv4'],entry['ipv6'],entry['derpport'],
                              entry['regionid'],entry['stunport']),
                             ('192.168.1.2','192.168.1.2','none',12345,999,-1))
            config = json.loads((home/'config.yaml').read_text())
            self.assertEqual(config['server_url'],'https://192.168.1.2:12345')
            self.assertEqual(config['listen_addr'],f'127.0.0.1:{port}')
            self.assertEqual(config['derp']['server']['stun_listen_addr'],f'127.0.0.1:{stun}')
            self.assertEqual(config['derp']['urls'],[])
            cert = subprocess.check_output(['/usr/bin/openssl','x509','-in',home/'server.crt',
                                            '-text','-noout'],text=True)
            self.assertIn('IP Address:192.168.1.2',cert)

    async def test_unapproved_peer_rejected_before_tls(self):
        # Both ends remain on loopback. Only substitute the peer address that
        # the accept call reports to the listener.
        loop = asyncio.get_running_loop()
        loop.slow_callback_duration=3
        accept = loop.sock_accept
        async def unapproved(sock):
            client,peer = await accept(sock)
            return client,('127.0.0.3',peer[1])
        with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp, socket.socket() as front:
            front.bind((lab.LOOP,0))
            front.setblocking(False)
            home = Path(tmp)
            _,tls,port,_ = lab.settings(home,front.getsockname(),endpoint=True)
            with patch.object(loop,'sock_accept',unapproved):
                async with lab.derp_listener(front,'127.0.0.2',home,port,tls,endpoint=True):
                    reader,writer = await asyncio.open_connection(*front.getsockname())
                    try:
                        self.assertEqual(await asyncio.wait_for(reader.read(1),1),b'')
                    finally:
                        writer.close()
                        await writer.wait_closed()

    async def test_loopback(self):
        # The local Headscale CLI setup can take longer than the default
        # 100 ms debug threshold of IsolatedAsyncioTestCase.
        asyncio.get_running_loop().slow_callback_duration=3
        for mode in ('direct','relay','wan-direct','wan-relay','wan-auto'):
            with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp, socket.socket() as front:
                front.setblocking(False)
                front.bind((lab.LOOP,0))
                address = front.getsockname()
                cmd = [sys.executable,'-B',__file__,'--fixture',mode]
                rc = await lab.run(lab.binary(),Path(tmp),cmd,False,(lab.LOOP,'127.0.0.2',mode),front)
                self.assertEqual(rc,0)
            self.assertFalse(Path(tmp).exists())
            with socket.socket() as sock:
                sock.settimeout(1)
                self.assertNotEqual(sock.connect_ex(address),0)


if __name__=='__main__':
    os.umask(0o077)
    if sys.argv[1:2]==['--fixture']:
        child(sys.argv[2])
    else:
        unittest.main()
