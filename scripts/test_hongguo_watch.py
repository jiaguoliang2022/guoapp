#!/usr/bin/env python3
"""红果断粮监控与兜底源版本比较的纯函数测试。

运行：python3 -m unittest scripts.test_hongguo_watch
或：  python3 scripts/test_hongguo_watch.py
"""
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from hongguo_upstream_watch import age_days, newest_apk, parse_time
from sync_hongguo_module import newer


class NewerTest(unittest.TestCase):
    def test_plain(self):
        self.assertTrue(newer("1.0.17", "1.0.16"))
        self.assertFalse(newer("1.0.16", "1.0.16"))
        self.assertFalse(newer("1.0.15", "1.0.16"))

    def test_fallback_suffix(self):
        # 兜底源 Mnyyds 实测版本带后缀，判不出新就喂不进通道。
        self.assertTrue(newer("1.0.18-DQ", "1.0.16"))
        self.assertFalse(newer("1.0.16-DQ", "1.0.16"))

    def test_unparseable(self):
        self.assertFalse(newer("latest", "1.0.16"))
        self.assertFalse(newer("1.0.17", "dev"))


class WatchTest(unittest.TestCase):
    def test_newest_apk_skips_tv_and_x86(self):
        releases = [
            {
                "tag_name": "pre",
                "assets": [
                    {"name": "a-tv.apk", "updated_at": "2026-12-23T00:00:00Z"},
                    {"name": "a-x86_64.apk", "updated_at": "2026-12-23T00:00:00Z"},
                    {"name": "a-arm64.apk", "updated_at": "2026-12-17T00:00:00Z"},
                    {"name": "a.dmg", "updated_at": "2026-12-23T00:00:00Z"},
                ],
            }
        ]
        found = newest_apk(releases)
        self.assertEqual(found[1], "a-arm64.apk")

    def test_age(self):
        now = datetime(2026, 12, 24, tzinfo=timezone.utc)
        updated = parse_time("2026-12-17T00:00:00Z")
        self.assertAlmostEqual(age_days(updated, now), 7.0)
        self.assertIsNone(parse_time("not-a-time"))
        self.assertGreater(age_days(now - timedelta(days=15), now), 14)


if __name__ == "__main__":
    unittest.main()
