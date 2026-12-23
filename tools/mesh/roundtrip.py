"""Two-channel opaque payload check. No desktop, display or injected input."""
from contextlib import ExitStack
from pathlib import Path
import os
import re
import secrets
import select
import socket
import subprocess as sp
import time

BINARY=Path(__file__).resolve().parents[2]/'.build/mesh/touchmesh-mac'


def udp():
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
    s.bind(('127.0.0.1',0))
    return s


def write_line(proc,line):
    proc.stdin.write((line+'\n').encode())
    proc.stdin.flush()


def take(proc,expected,timeout):
    if not select.select([proc.stdout],[],[],timeout)[0]:
        sys_exit('network helper timeout waiting for '+expected)
    line=proc.stdout.readline(160).decode().strip()
    if not line.startswith(expected):
        sys_exit('unexpected status '+(line if re.fullmatch(r'ERROR [a-z]+',line) else 'EOF'))
    return line


def sys_exit(message):
    raise SystemExit(message)


def shutdown(proc):
    if proc.poll() is None:
        try:
            write_line(proc,'STOP')
            proc.wait(timeout=3)
        except (BrokenPipeError,sp.TimeoutExpired):
            proc.kill()
            proc.wait()


def helper(stack,settings,name):
    proc=stack.enter_context(sp.Popen([BINARY],stdin=sp.PIPE,stdout=sp.PIPE,bufsize=0))
    stack.callback(shutdown,proc)
    write_line(proc,' '.join([name,*settings[:4],settings[4 if name=='host' else 5],*settings[6:]]))
    return proc


def udp_status(side,proc):
    label=take(proc,'UDP ',3)
    if label not in ('UDP 0','UDP 1'):
        sys_exit('invalid fast path state')
    print(side,label,flush=True)


def run(settings,phone=None):
    with ExitStack() as stack:
        lanes=[stack.enter_context(udp()) for _ in range(2)]
        mac=helper(stack,settings,'host')
        for op,s in zip(['CONTROL','VIDEO'],lanes):
            write_line(mac,op+' '+str(s.getsockname()[1]))
        take(mac,'UP',22)
        print('Mac registered',flush=True)
        if phone:
            from concurrent.futures import ThreadPoolExecutor
            pool=stack.enter_context(ThreadPoolExecutor(max_workers=1))
            line='|'.join(['TL4' if len(settings)>6 else 'TL3',*settings[:4],settings[5],*settings[6:],secrets.token_hex(16)])+'\n'
            android=pool.submit(phone,line.encode(),True)
        else:
            pad=helper(stack,settings,'pad')
            take(pad,'UP',22)
        if phone:
            deadline=time.monotonic()+49
            while not select.select([mac.stdout],[],[],0.25)[0] and time.monotonic()<deadline:
                if android.done():
                    return '',android.result()
        automatic = len(settings)==7 and settings[0]=='wan-auto'
        if automatic:
            for side,proc in [('Mac',mac)]+([] if phone else [('Probe',pad)]):
                label=take(proc,'DISCOVERY ',29)
                if label not in ('DISCOVERY 0 0','DISCOVERY 1 0','DISCOVERY 1 1'):
                    sys_exit('unexpected discovery result')
                print(side,label,flush=True)
                if settings[-1]=='udp':
                    udp_status(side,proc)
        take(mac,'READY 0 0',1 if phone else 29)
        print('Mac path ready',flush=True)
        if not phone:
            ports=list(map(int,take(pad,'READY ',30).split()[1:]))
            local=[stack.enter_context(udp()) for _ in range(2)]
            for s,p in zip(local,ports):
                s.connect(('127.0.0.1',p))
                s.settimeout(3)
            time.sleep(.1)
        counts=[0,0]
        expiry=time.monotonic()+42
        while time.monotonic()<expiry:
            if phone and android.done():break
            if not phone:
                marker=secrets.token_bytes(68)
                for sock in local:sock.send(marker)
            waiting=list(lanes)
            while waiting:
                readable=select.select(waiting,[],[],.1 if phone else 3)[0]
                if not readable and not phone: sys_exit('no traffic on a local lane')
                for s in readable:
                    data,src=s.recvfrom(1500)
                    idx=lanes.index(s)
                    if len(data)!=68 or src[0]!='127.0.0.1':continue
                    s.sendto(data+bytes(1120*idx),src)
                    counts[idx]+=1
                    waiting.remove(s)
                if phone:break
            if not phone:
                for i,s in enumerate(local):
                    if s.recv(1500)!=marker+bytes(1120*i):sys_exit('wrong response')
                if min(counts)>=10:break
        if phone:output=android.result(timeout=20)
        else:
            # Fast direct delivery may finish inside a one-second stats bucket.
            if automatic:time.sleep(1.2)
            shutdown(pad)
            output='NET_DONE control=10 video=10\n'+stats('PAD',pad)
        shutdown(mac)
        return stats('MAC',mac)+'\nPACKETS control=%d video=%d'%tuple(counts),output


def stats(side,proc):
    data=proc.stdout.read()
    lines=re.findall(rb'^STATS (\d+) (\d+) (\d+)$',data,re.M)
    if not lines:return ''
    paths=re.findall(rb'^UDPSTATS (\d+) (\d+) ([01])((?: [0-9]{1,12}){6})?$',data,re.M)
    if paths:
        udp,tcp,fast=map(int,paths[-1][:3])
        if len(paths)!=len(lines) or udp+tcp!=int(lines[-1][1]):
            sys_exit('inconsistent relay statistics')
        print(f'{side}_UDP udp={udp} tcp={tcp} fast={fast}',flush=True)
        if side=='PAD' and paths[-1][3]:
            print(('PAD_PROBE sent={} sendMaxMs={} writeMaxMs={} errors={} echoes={} echoMaxMs={}')
                  .format(*map(int,paths[-1][3].split())),flush=True)
    return side+'_MESH direct=%s relay=%s other=%s'%tuple(n.decode() for n in lines[-1])


if __name__=='__main__':
    settings=Path(os.environ['TOUCHLAB_MESH_FILE']).read_text().split()
    a,b=run(settings)
    print(a,b,sep='\n')
    from device import check_path
    for report,side in [(a,'MAC'),(b,'PAD')]:
        check_path(report,side,settings[0].removeprefix('wan-'))
