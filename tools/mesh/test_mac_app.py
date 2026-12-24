"""Exercise the trial lifecycle without starting a GUI or contacting a server."""
import asyncio
import io
import plistlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import mac_app


class LaunchTest(unittest.IsolatedAsyncioTestCase):
    async def test_expired_enrollment_closes_only_its_own_launch(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bundle = root/'Applications/TouchLab.app'
            (bundle/'Contents').mkdir(parents=True)
            (bundle/'Contents/Info.plist').write_bytes(plistlib.dumps(
                dict(CFBundleIdentifier='dev.leo.touchlab', CFBundleVersion='26')))
            with patch.object(Path, 'home', return_value=root), \
                 patch.object(mac_app.subprocess, 'run', return_value=SimpleNamespace(returncode=1)), \
                 patch.object(asyncio, 'create_subprocess_exec', return_value=SimpleNamespace(returncode=0)), \
                 patch('builtins.print') as log:
                status = await mac_app.launch(bundle/'Contents/MacOS/TouchLab',
                    {'TOUCHLAB_MESH_FILE':str(root/'mesh-session')}, register_by=0)
                log.assert_called_once_with('TL_PHASE enrollment-expired', flush=True)
                self.assertEqual(status, 1)
                self.assertFalse((root/'app-lease').exists())

    def test_relay_rate_argument_is_bounded(self):
        for value in ('2800000', '999999', '30000001', '2800000 private'):
            args = mac_app.arguments(Path('/tmp/TouchLab.app'), {'TOUCHLAB_RELAY_VIDEO_BPS':value}, Path('/tmp/phases'))
            self.assertEqual('TOUCHLAB_RELAY_VIDEO_BPS='+value in args, value == '2800000')

    def test_only_private_file_and_ports(self):
        settings=dict(TOUCHLAB_MESH_FILE='/private/tmp/fake/mesh-session',
                      TOUCHLAB_PROXY_PORT='36000',TOUCHLAB_ORIGIN_PORT='36001',
                      TOUCHLAB_HOST_KEY='fake-host',TOUCHLAB_PAD_KEY='fake-pad',
                      HTTPS_PROXY='proxy-secret')
        args=mac_app.arguments(Path('/tmp/TouchLab.app'),settings,Path('/tmp/phases'))
        self.assertEqual(args[:3],['/usr/bin/open','-n','-W'])
        self.assertEqual(args[-1],'/tmp/TouchLab.app')
        self.assertEqual(args.count('--env'),4)
        for name in mac_app.SETTINGS:
            self.assertIn(name+'='+settings[name],args)
        for secret in ['fake-pad','fake-host','proxy-secret']:
            self.assertNotIn(secret,' '.join(args))

    async def test_scoped_cleanup(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            bundle=root/'Applications/TouchLab.app'
            (bundle/'Contents').mkdir(parents=True)
            (bundle/'Contents/Info.plist').write_bytes(plistlib.dumps(
                dict(CFBundleIdentifier='dev.leo.touchlab',CFBundleVersion='26')))
            lease=root/'app-lease'
            observed=asyncio.Event()
            output=io.BytesIO()
            class Process:
                returncode=None
                async def wait(self):
                    if lease.exists():
                        raise AssertionError('App should have been signalled first')
                    self.returncode=0
                    return 0
            async def startup(*args,**opts):
                self.assertTrue(lease.is_file())
                (root/'app-phases').write_bytes(b'not-in-report\nTL_PHASE app-ready screen-ok control-ok\n')
                observed.set()
                return Process()
            with patch.object(Path,'home',return_value=root), \
                 patch.object(mac_app.subprocess,'run',return_value=SimpleNamespace(returncode=1)), \
                 patch.object(asyncio,'create_subprocess_exec',side_effect=startup), \
                 patch.object(mac_app.sys,'stdout',SimpleNamespace(buffer=output)):
                task=asyncio.create_task(mac_app.launch(bundle/'Contents/MacOS/TouchLab',
                    {'TOUCHLAB_MESH_FILE':str(root/'mesh-session')}))
                await asyncio.wait_for(observed.wait(),1)
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await task
            self.assertEqual(output.getvalue(),b'TL_PHASE app-ready screen-ok control-ok\n')
            self.assertFalse(lease.exists())


if __name__=='__main__':
    unittest.main()
