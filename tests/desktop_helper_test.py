"""Exercise all helper backends without sending notifications."""
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools/desktop_notify"))
import lera_notify


class HelperTest(unittest.TestCase):
    @patch.dict(os.environ, SystemRoot="C:\\Windows")
    @patch("subprocess.run")
    def test_delivery(self, run):
        text = '--option "quoted" $() <b>å & β</b>'
        for platform in ("linux", "darwin", "win32"):
            for audio in ("silent", "sound"):
                with self.subTest(platform=platform, audio=audio), patch.object(sys, "platform", platform):
                    run.reset_mock()
                    lera_notify.deliver("Livsfara · TELLS", text, audio)
                    run.assert_called_once()
                    args, kwargs = run.call_args
                    argv = args[0]
                    title = "Lera · Livsfara · TELLS"
                    self.assertFalse(kwargs.get("shell"))
                    if platform == "linux":
                        self.assertEqual(argv[-2], title)
                        self.assertEqual(argv[-3], "--")
                        self.assertIn("&lt;b&gt;å &amp; β", argv[-1])
                        self.assertEqual("suppress-sound:true" in argv[2], audio == "silent")
                    elif platform == "darwin":
                        self.assertEqual(argv[-3], title)
                        self.assertNotIn(text, kwargs["input"])
                        self.assertEqual(argv[-2:], [text, audio])
                    else:
                        self.assertEqual(kwargs["env"]["LERA_ALERT_TITLE"], title)
                        self.assertNotIn(text, " ".join(argv))
                        self.assertEqual(kwargs["env"]["LERA_ALERT_TEXT"], text)
                        self.assertEqual(kwargs["env"]["LERA_ALERT_AUDIO"], audio)


if __name__ == "__main__":
    unittest.main()
