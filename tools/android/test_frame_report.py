import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from frame_report import NS, summarize


class FrameReportTest(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / 'active').mkdir()
        (self.root / 'active/autobar.log').write_text('draw 10 0\nend 52 2520\n')

    def report(self, *batches):
        data = [dict(begin=begin, end=begin+0.01, values=rows) for begin,rows in batches]
        (self.root / 'present-1.txt').write_text('\n'.join(map(json.dumps,data)))
        return summarize(self.root,'安卓')

    def test_desired_is_not_assembly_time(self):
        # The desired time can follow readiness. Include only complete polls,
        # count each actual present once, and reject unfinished fences.
        points = [(p-1000,p,p-3000) for p in (NS,NS+16_667_000,NS+33_334_000)]
        result = self.report((10,[(1,10,1)]),(11,points[:2]),
                             (12,points[1:]+[(0,NS,0),(5,20,30),(1,2**63-1,1)]),
                             (52,[(0,4*NS,NS)]))
        self.assertEqual(result['n'],3)
        self.assertAlmostEqual(result['fps'],60,places=2)
        self.assertEqual(result['regular'],100)
        self.assertEqual(result['d'][0],0.003)

    def test_long_interval_in_fractional_tail(self):
        frames = [(0,p,p-1) for p in range(NS,2*NS+1,16_666_667)]
        result = self.report((10,[]),(11,frames),(12,[(0,2*NS+125_000_000,2*NS)]))
        self.assertEqual(result['full'],1)
        self.assertEqual(result['long'],1)
        self.assertEqual(result['over50'],1)
        self.assertEqual(sum(result['counts']),result['n']-1)

    def test_empty_history_is_not_a_zero_fps_run(self):
        with self.assertRaises(ValueError):
            self.report((10,[]),(11,[]),(12,[]))


if __name__=='__main__':
    unittest.main()
