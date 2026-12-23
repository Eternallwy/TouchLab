"""Check the temporary TLS entry over the Pad's network before issuing keys."""
import asyncio
from contextlib import suppress
import ipaddress
import re
import ssl


_HOST = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+"
                   r"(?:pinggy-free\.link|pinggy\.link|pinggy\.io)")
_REQUEST = b"GET /key?v=130 HTTP/1.1\r\nHost: 127.0.0.1:443\r\nConnection: close\r\n\r\n"
_TIMEOUT = 7.5


async def _probe(addr, hostname, tls, port):
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    conn = tls.wrap_bio(incoming, outgoing, server_hostname=addr if hostname=='ip' else hostname)
    # Guard the *same* USB shell that opens the socket against device changes.
    # addr is a canonical IPv4 literal. Neither SNI nor any key goes in argv.
    command = ('[ "$(getprop ro.product.model)" = 23046RP50C ] && '
               '[ "$(getprop ro.product.device)" = liuqin ] && '
               'exec toybox nc -4 -n -w 5 -W 6 ' + addr + ' ' + str(port))
    proc = await asyncio.create_subprocess_exec(
        'adb', '-d', 'shell', '-T', command, stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)

    async def flush():
        if outgoing.pending:
            proc.stdin.write(outgoing.read())
            await proc.stdin.drain()

    async def drive(operation, *args):
        # An SSLObject backed by MemoryBIO only blocks when it needs input.
        while True:
            try:
                result = operation(*args)
            except ssl.SSLWantReadError:
                await flush()
                data = await proc.stdout.read(16384)
                if not data:
                    raise EOFError
                incoming.write(data)
                continue
            await flush()
            return result

    try:
        await drive(conn.do_handshake)
        names = conn.getpeercert().get('subjectAltName', ())
        if ('IP Address', addr) not in names or (hostname!='ip' and ('DNS', hostname) not in names):
            return False
        request = _REQUEST.replace(b':443', b':'+str(port).encode())
        if await drive(conn.write, request) != len(request):
            return False
        line = bytearray()
        while len(line) < 1024:
            chunk = await drive(conn.read, 1024 - len(line))
            if not chunk:
                return False
            line.extend(chunk)
            status, end, _ = line.partition(b'\r\n')
            if end:
                return bool(re.fullmatch(rb'HTTP/1\.[01] 200(?: [ -~]*)?', status))
        return False
    finally:
        proc.stdin.close()
        if proc.returncode is None:
            with suppress(ProcessLookupError):
                proc.kill()
        # Drain any buffered bytes after killing adb. wait() alone can hang
        # if the subprocess pipe was paused at its high-water mark.
        await proc.stdout.read()
        await proc.wait()


async def check(addr, hostname, tls, port=443) -> bool:
    """Use only the session's certificate context. No registration or STUN."""
    if (not isinstance(addr, str) or not isinstance(hostname, str)
            or len(hostname) > 126 or type(port) is not int
            or (hostname!='ip' and (not _HOST.fullmatch(hostname) or port!=443))
            or (port!=443 and not 1024<=port<=65535)
            or not isinstance(tls, ssl.SSLContext)
            or not tls.check_hostname or tls.verify_mode != ssl.CERT_REQUIRED):
        return False
    try:
        ip = ipaddress.IPv4Address(addr)
        if str(ip) != addr or not ip.is_global or ip.is_multicast:
            return False
        return await asyncio.wait_for(_probe(addr, hostname, tls, port), _TIMEOUT)
    except (ValueError, OSError, EOFError, asyncio.TimeoutError):
        return False
