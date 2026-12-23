"""Exercise certificate selection without reading Keychain or signing code."""
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

source = Path(__file__).resolve().parents[1] / "signing.sh"
first, second = "A" * 40, "B" * 40
valid = f'  1) {first} "Apple Development: Example (TEST)"\n'
other = f'  2) {second} "Apple Development: Other (TEST)"\n'
distribution = f'  3) {second} "Apple Distribution: Example (TEST)"\n'

with TemporaryDirectory() as folder:
    home = Path(folder)
    script = home / "signing.sh"
    listing = "/usr/bin/security find-identity -v -p codesigning"
    text = source.read_text()
    assert text.count(listing) == 1
    script.write_text(text.replace(listing, """printf '%s' "$TEST_IDENTITIES" """))

    def run(*args, output=None, ids=valid, override=""):
        env = dict(HOME=folder, PATH="/usr/bin:/bin", TEST_IDENTITIES=ids,
                   TOUCHLAB_SIGN_IDENTITY=override)
        proc = subprocess.run(["/bin/bash", script, *args], env=env, text=True,
                              capture_output=True, check=False)
        if output is None:
            assert proc.returncode != 0 and not proc.stdout, proc
        else:
            assert proc.returncode == 0 and proc.stdout.strip().startswith(output), proc

    run(output="-")
    run(override="custom", output="custom")
    run("--configure", ids="")
    run("--configure", ids=distribution)
    run("--configure", ids=valid+other)
    run("--configure", ids=valid+distribution, output="已为")
    run(output=first)
    run(ids=other)
    run(override="-")
    run(override=second)
    run("--configure", second, ids=valid)
    run(output=first)
    run("--configure", second.lower(), ids=valid+other, output="已为")
    run(ids=valid+other, output=second)
    pin = home / "Library/Application Support/dev.leo.touchlab/apple-development.sha1"
    assert pin.stat().st_mode & 0o077 == 0
    pin.write_text("invalid\n")
    run()
    pin.unlink()
    pin.symlink_to(home / "missing")
    run()

print("PASS   签名选择、多个身份、证书不可用、拒绝回退、配置异常和指纹轮换")
