"""Isolated fixture tests for mac/install.swift built with -D INSTALL_TEST.
Run from the project root with python3 mac/Tests/InstallTest.py. No real installs.
Fixtures use an auto-cleaned private /private/tmp root to avoid iCloud FinderInfo.
Test executable, code and logs stay in this private project test tree.
"""
import hashlib, os, plistlib, shutil, subprocess, tempfile
from pathlib import Path

proj = Path(__file__).resolve().parents[2]
base = proj / '.build' / 'mac' / 'install-tests'
base.mkdir(parents=True,exist_ok=True)
src = proj / 'mac/install.swift'
source = src.read_text()
assert '#if INSTALL_TEST' in source and 'TOUCHLAB_TEST_APPS' in source
assert '--in-place' in source
logs = Path(tempfile.mkdtemp(dir=base,prefix='trial-'))
scratch = tempfile.TemporaryDirectory(dir='/private/tmp',prefix='TouchLabInstallTest-')
root = Path(scratch.name)/'.build'/'cases'
root.mkdir(parents=True)
tmp = root/'tmp'
tmp.mkdir()
env = dict(os.environ, TMPDIR=str(tmp)+'/', SWIFT_MODULE_CACHE_PATH=str(base/'swift-cache'), CLANG_MODULE_CACHE_PATH=str(base/'swift-cache'))
compiler = ['/usr/bin/xcrun','swiftc','-swift-version','5','-target','arm64-apple-macosx15.0','-module-cache-path',str(base/'swift-cache'),'-D','INSTALL_TEST']
exe = logs/'check'
versioned = lambda v: 'TouchLab-0.1.%s.app'%v
archive = lambda v: proj/'dist'/('TouchLab-Mac-0.1.%s.zip'%v)
fixed = 'TouchLab.app'
def run(*cmd):
    subprocess.run(list(map(str,cmd)),cwd=root,env=(dict(env,TMPDIR='./tmp/') if cmd[0]=='/usr/bin/xcrun' else env),check=True,timeout=90)
print('test root',root,'logs',logs,flush=True)
run(*compiler,src,'-o',exe)
probe=logs/'postswap.swift'
anchor='    func confirm(_ url: URL) throws {'
assert source.count(anchor)==1
# Append a simulated failure after the original verification of the installed URL.
at=source.index('\n    }',source.index(anchor))
probe.write_text(source[:at]+'''
        #if INSTALL_TEST
        if url.lastPathComponent == "TouchLab.app" {
            throw InstallError("TEST-POSTSWAP-VERIFY")
        }
        #endif'''+source[at:])
rollbackexe=logs/'check-rollback'
run(*compiler,probe,'-o',rollbackexe)
raw = exe.read_bytes()+rollbackexe.read_bytes()
for s in (b'/usr/bin/open',b'NSRunningApplication',b'trashItemAtURL',b'/usr/bin/tccutil'):
    assert s not in raw, 'test binary may contain production side effects: '+str(s)
assert b'TOUCHLAB_TEST_APPS' in raw
def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
def tree(path):
    result={}
    for p in [path]+sorted(path.rglob('*')):
        k=str(p.relative_to(path))
        if p.is_symlink(): result[k]=('->',os.readlink(p))
        elif p.is_file():result[k]=(p.stat().st_mode&0o777,digest(p))
        elif p.is_dir():result[k]='directory'
        else:result[k]='missing'
    return result
def verify(p):
    run('/usr/bin/codesign','--verify','--deep','--strict',p)
def seed(v):
    folder=root/str(v); folder.mkdir()
    run('/usr/bin/ditto','-x','-k',archive(v),folder)
    path=folder/fixed
    verify(path)
    return path
def fixture(source,path):
    assert path.is_relative_to(root)
    shutil.copytree(source,path,symlinks=True,copy_function=shutil.copy)
    return path
def altered(path,**changes):
    info=path/'Contents/Info.plist'
    meta=plistlib.loads(info.read_bytes())
    meta.update(changes)
    info.write_bytes(plistlib.dumps(meta))
    run('/usr/bin/codesign','--force','--sign','-',path)
    verify(path)
    return path
def tamper(path):
    icon=path/'Contents/Resources/TouchLab.icns'
    assert icon.is_file()
    icon.write_bytes(icon.read_bytes()+b'invalid')
    return path
def packed(path,v,label):
    folder=root/label
    folder.mkdir()
    arm=folder/archive(v).name
    run('/usr/bin/ditto','-c','-k','--keepParent','--norsrc',path,arm)
    return arm
stock={v:seed(v) for v in [16,17,18]}
same=altered(fixture(stock[18],root/'other'/fixed),CFBundleDisplayName='Different but signed')
sleep=altered(fixture(stock[16],root/'sleep'/fixed),CFBundleIdentifier='dev.leo.touchlab.sleepcheck')
tampered=tamper(fixture(stock[18],root/'tampered'/fixed))
badarchive=packed(tampered,18,'broken')
signedother=packed(same,18,'other-zip')
mislabeled=root/'mislabeled'/archive(18).name
mislabeled.parent.mkdir(); shutil.copy(archive(17),mislabeled)
assert tree(stock[18]) != tree(same)
pass_count=fail_count=0
def case(label,initial,v=18,*,flags=(),expected=None,srczip=None,denied=False,unchanged=False):
    global pass_count,fail_count
    folder=root/label;folder.mkdir()
    apps=folder/'Applications';apps.mkdir()
    assert folder.is_relative_to(root) and not apps.is_symlink()
    for name,fixture_source in initial.items():
        dest=apps/name
        if fixture_source=='file':dest.write_text('known file')
        elif fixture_source=='folder':
            dest.mkdir();(dest/'marker').write_text('not an app')
        elif fixture_source=='link':
            other=fixture(stock[17],folder/'other.app')
            dest.symlink_to(other,target_is_directory=True)
        elif fixture_source=='dangling':dest.symlink_to(folder/'absent.app',target_is_directory=True)
        elif isinstance(fixture_source,int):fixture(stock[fixture_source],dest)
        else:fixture(fixture_source,dest)
    before=tree(folder)
    stage=dict(env,TOUCHLAB_TEST_APPS=str(apps))
    rollback=label=='post-swap-rollback'
    cmd=[rollbackexe if rollback else exe,*flags,srczip or archive(v)]
    p=subprocess.run(list(map(str,cmd)),cwd=folder,env=stage,capture_output=True,timeout=20,text=True)
    details=(p.stdout+p.stderr).strip()
    (logs/(label+'.log')).write_text(details)
    try:
        assert (p.returncode>0 if denied else p.returncode==0), ('exit',p.returncode)
        if rollback:assert 'TEST-POSTSWAP-VERIFY' in details, 'rollback failure hook not exercised'
        assert 'resource fork' not in details, 'iCloud metadata contamination'
        if denied or unchanged:
            assert before==tree(folder),'changed fixture after refusal or dry run'
        if expected is not None:
            observed=set(q.name for q in apps.iterdir())
            assert set(expected)==observed, ('unexpected contents',observed)
            old_versions=sorted(n for label0,n in initial.items() if label0 not in expected or expected[label0]!=n)
            trash=folder/'Trash'
            retired=[] if not trash.exists() else list(trash.iterdir())
            assert len(retired)==len(old_versions),'wrong number of retired copies'
            for old in old_versions:
                assert any(tree(t)==tree(stock[old]) for t in retired),'retired copy changed'
            for name,source in expected.items():
                path=apps/name
                if isinstance(source,int):source=stock[source]
                verify(path)
                assert tree(path)==tree(source),'bundle contents differ at '+str(path)
        assert not any(q.name.startswith('.TouchLabInstall-') for q in apps.iterdir()),'staging left behind'
    except AssertionError as err:
        fail_count+=1
        print('FAIL',label,err,details,flush=True)
    else:
        pass_count+=1;print('PASS',label,flush=True)
opt=('--in-place',)
case('default-first',{},expected={versioned(18):18})
case('fixed-first',{},flags=opt,expected={fixed:18})
case('existing-versioned',{versioned(16):16,versioned(17):17},expected={versioned(18):18})
case('migrate-older',{versioned(16):16,versioned(17):17},flags=opt,expected={fixed:18})
case('migrate-same',{versioned(18):18},flags=opt,expected={fixed:18})
case('fixed-automatic',{fixed:17},expected={fixed:18})
case('fixed-automatic-cleanup',{fixed:16,versioned(17):17},expected={fixed:18})
case('fixed-manual',{fixed:17},flags=opt,expected={fixed:18})
case('fixed-rerun',{fixed:18},expected={fixed:18},unchanged=True)
case('versioned-rerun',{versioned(18):18},expected={versioned(18):18},unchanged=True)
case('fixed-dry-run',{fixed:17},flags=('--dry-run',),unchanged=True)
case('migration-dry-run',{versioned(17):17},flags=('--dry-run','--in-place'),unchanged=True)
case('independent',{versioned(16):16,'TouchLab-Sleep.app':sleep,'CustomCopy.app':17},flags=opt,expected={fixed:18,'TouchLab-Sleep.app':sleep,'CustomCopy.app':17})
case('downgrade-fixed',{fixed:18},17,denied=True)
case('downgrade-versioned',{versioned(18):18},17,flags=opt,denied=True)
case('downgrade-mixed',{fixed:16,versioned(18):18},17,denied=True)
case('same-build-different-signed-fixed',{fixed:18},srczip=signedother,denied=True)
case('same-build-different-signed-migrate',{versioned(18):same},flags=opt,denied=True)
case('same-build-different-signed-versioned',{versioned(18):same},denied=True)
case('broken-incoming',{fixed:17},srczip=badarchive,denied=True)
case('wrong-archive-name',{fixed:16},srczip=mislabeled,denied=True)
case('broken-fixed-existing',{fixed:tampered},flags=opt,denied=True)
case('foreign-fixed',{fixed:sleep},flags=opt,denied=True)
for k in ['file','folder','link','dangling']:
    case('blocked-'+k,{fixed:k,versioned(17):17},flags=opt,denied=True)
case('broken-older-versioned',{versioned(17):tamper(fixture(stock[17],root/'broken17'/fixed))},flags=opt,denied=True)
case('post-swap-rollback',{fixed:17,versioned(16):16},flags=opt,denied=True)
scratch.cleanup()
print('SUMMARY',pass_count,'passed',fail_count,'failed',flush=True)
raise SystemExit(int(fail_count>0))
