"""Launch only the installed TouchLab via Launch Services. No UI automation."""
import asyncio
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

# The single-use credentials stay inside the private session file, never argv.
SETTINGS = ('TOUCHLAB_MESH_FILE', 'TOUCHLAB_ORIGIN_PORT', 'TOUCHLAB_PROXY_PORT')


def arguments(bundle, env, output):
    command=['/usr/bin/open','-n','-W','--stdout',str(output),'--stderr','/dev/null']
    for name in SETTINGS:
        if name in env:
            command.extend(['--env', name+'='+env[name]])
    pace = env.get("TOUCHLAB_RELAY_VIDEO_BPS", "")
    if re.fullmatch(r"[1-9][0-9]{6,7}", pace) and int(pace) <= 30_000_000:
        command.extend(['--env', 'TOUCHLAB_RELAY_VIDEO_BPS='+pace])
    command.extend(['--env','TOUCHLAB_TRIAL_PARENT='+str(os.getpid()),str(bundle)])
    return command


async def launch(executable, env, *, register_by=None):
    bundle=Path.home()/'Applications/TouchLab.app'
    if Path(executable)!=bundle/'Contents/MacOS/TouchLab':
        raise RuntimeError('启动目标不是已安装的触界')
    info=plistlib.loads((bundle/'Contents/Info.plist').read_bytes())
    if info.get('CFBundleIdentifier')!='dev.leo.touchlab' or int(info['CFBundleVersion'])<26:
        raise RuntimeError('请先安装支持系统启动的触界 Mac v0.1.25 或更新版本')
    if subprocess.run(['pgrep','-x','TouchLab'],stdout=subprocess.DEVNULL).returncode==0:
        raise RuntimeError('请先退出已打开的触界，再启动组网会话')
    home=Path(env['TOUCHLAB_MESH_FILE']).parent
    output=home/'app-phases'
    lease=home/'app-lease'
    lease.touch(mode=0o600,exist_ok=False)
    proc=None
    try:
        with output.open('x+b') as reader:
            output.chmod(0o600)
            proc=await asyncio.create_subprocess_exec(*arguments(bundle,env,output),
                env={'PATH':'/usr/bin:/bin','HOME':str(Path.home())},start_new_session=True,
                stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            deadline=asyncio.get_running_loop().time()+15
            ready=False
            registered=False
            partial=b''
            while True:
                if not registered and register_by is not None and asyncio.get_running_loop().time() >= register_by:
                    print('TL_PHASE enrollment-expired',flush=True)
                    return 1
                # The file lives in the 0700 trial directory and is removed
                # when the session ends. Expose only our fixed status format.
                line=reader.readline()
                if line:
                    partial+=line
                    if partial.endswith(b'\n'):
                        if re.fullmatch(rb'TL_PHASE [a-zA-Z0-9 _-]{1,96}\n',partial):
                            if partial.startswith(b'TL_PHASE app-ready '): ready=True
                            if partial==b'TL_PHASE registered\n': registered=True
                            sys.stdout.buffer.write(partial)
                            sys.stdout.buffer.flush()
                        partial=b''
                    continue
                if proc.returncode is not None:
                    if not ready or proc.returncode:
                        raise RuntimeError('触界未能通过系统启动本轮联调')
                    return 0
                if not ready and asyncio.get_running_loop().time()>deadline:
                    raise RuntimeError('触界启动超时，请确认已打开新版')
                await asyncio.sleep(.1)
    finally:
        # Launch Services owns the application. Signal only this launch, not
        # another copy that the user might have started in the meantime.
        lease.unlink(missing_ok=True)
        if proc and proc.returncode is None:
            try:
                await asyncio.wait_for(proc.wait(),3)
            except asyncio.TimeoutError:
                if proc.returncode is None: proc.terminate()
                await proc.wait()
