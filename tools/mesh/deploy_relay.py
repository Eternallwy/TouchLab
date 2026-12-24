"""Install the on-demand relay on the configured Beijing host over pinned SSH."""
import hashlib
import json
from pathlib import Path
import shlex
import subprocess

from tunnel import ROOT, ssh_options

HERE = Path(__file__).resolve().parent

# Fixed locations. Refuse foreign files, busy ports, or replacement of units
# that differ from our own. An upgrade atomically replaces only the worker.
INSTALL = r'''
from pathlib import Path
import hashlib, json, os, subprocess, sys, tempfile
root = Path('/opt/touchlab-relay')
units = Path('/etc/systemd/system')
listener = root / 'relay_listener.py'
service = units / 'touchlab-relay@.service'
control = units / 'touchlab-relay.socket'
def run(*args):
    return subprocess.check_output(args, text=True, timeout=15)
files = json.load(sys.stdin)
code, worker, socket = (part.encode('utf-8') for part in files)
compile(code, str(listener), 'exec')
if os.getuid() != 0 or sys.version_info < (3, 9):
    sys.exit('Need root and Python 3.9+')
for flag in ('-ltn', '-lun'):
    if run('ss', '-H', flag, 'sport = :443').strip():
        sys.exit('443 is busy, no changes made')
for path in (root, listener, control, service):
    if path.is_symlink():
        sys.exit('Unexpected symbolic link')
fresh = not any(path.exists() for path in (root, control, service))
if not fresh:
    if not (root.is_dir() and listener.is_file() and control.is_file() and service.is_file()
            and control.read_bytes() == socket and service.read_bytes() == worker
            and root.stat().st_uid == 0 and not (root.stat().st_mode & 0o022)):
        sys.exit('Existing installation differs, no changes made')
elif os.path.lexists('/run/touchlab-relay.sock'):
    sys.exit('Existing control socket')
def install(data):
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as f:
        f.write(data)
        os.fchmod(f.fileno(), 0o644)
    os.replace(f.name, listener)
if fresh:
    root.mkdir(mode=0o755)
    root.chmod(0o755)
    created = []
    enabling = False
    try:
        for path, data in ((service, worker), (control, socket)):
            with path.open('xb') as f:
                created.append(path)
                f.write(data)
                os.fchmod(f.fileno(), 0o644)
        install(code)
        run('systemd-analyze', 'verify', str(control), str(service))
        run('systemctl', 'daemon-reload')
        enabling = True
        run('systemctl', 'enable', '--now', control.name)
        run('systemctl', 'is-active', control.name)
    except Exception:
        if enabling:
            subprocess.run(['systemctl', 'disable', '--now', control.name])
        for path in created:
            path.unlink()
        listener.unlink(missing_ok=True)
        root.rmdir()
        run('systemctl', 'daemon-reload')
        raise
else:
    run('systemctl', 'is-active', control.name)
    if listener.read_bytes() != code:
        install(code)
print('active', hashlib.sha256(listener.read_bytes()).hexdigest())
'''


def main():
    config = ROOT / '.build/mesh/relay-target'
    if config.is_symlink() or not config.is_file() or config.stat().st_mode & 0o077:
        raise SystemExit('需要仅当前用户可读的 .build/mesh/relay-target')
    target = config.read_text().strip()
    files = [HERE / 'relay_listener.py', HERE / 'systemd/touchlab-relay@.service',
             HERE / 'systemd/touchlab-relay.socket']
    payload = [path.read_text() for path in files]
    expected = hashlib.sha256(payload[0].encode()).hexdigest()
    cmd = ['/usr/bin/ssh', *ssh_options(target), target,
           'exec /usr/bin/python3 -I -B -c ' + shlex.quote(INSTALL)]
    result = subprocess.run(cmd, input=json.dumps(payload), text=True, capture_output=True, timeout=75)
    if result.returncode or result.stdout.strip() != 'active ' + expected:
        # Keep account names and connection details out of test reports.
        print('\n'.join(line for line in result.stderr.splitlines()
                        if 'touchlab-relay' in line or '443 is busy' in line
                        or 'installation differs' in line or 'Error:' in line)[-900:])
        raise SystemExit('中继部署或校验失败')
    print('专用中继已就绪，控制套接字已启用，程序 SHA-256 校验通过', expected[:12])


if __name__ == '__main__':
    main()
