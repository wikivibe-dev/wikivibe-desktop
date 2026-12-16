import hashlib
import os
import subprocess
import io
import json
import tempfile
import unittest
from pathlib import Path
from queue import Queue
from unittest.mock import Mock, patch

import updates


def response(releases, link=""):
    stream = io.BytesIO(json.dumps(releases).encode())
    stream.headers = {"Link": link}
    return stream


class ReleaseTests(unittest.TestCase):
    def test_debian_preview_and_stable_ordering(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with patch.object(updates, "__file__", str(root / "updates.py")):
                self.assertIsNone(updates.installed_version())
                (root / "version").write_text("0.10.0~preview.9\n")
                current = updates.installed_version()
                (root / "version").write_text("unknown")
                self.assertIsNone(updates.installed_version())
        key = updates.version_key(current)
        self.assertEqual(key, updates.version_key("0.10.0-preview.9"))
        self.assertGreater(key, updates.version_key("0.9.9"))
        self.assertLess(key, updates.version_key("0.10.0-preview.10"))
        self.assertLess(updates.version_key("0.10.0-preview.10"), updates.version_key("0.10.0"))
        self.assertLess(updates.version_key("0.10.0"), updates.version_key("0.10.1-preview.1"))

    @patch("updates.urllib.request.urlopen")
    def test_newest_linux_preview_across_pages_ignores_drafts_and_macos(self, fetch):
        first = [{"tag_name": "v9.0.0"}] * 100
        second = [
            {"tag_name": "update-feed"},
            {"tag_name": "linux-v8.0.0", "draft": True},
            {"tag_name": "linux-v0.1.0-preview.9", "prerelease": True},
        ]
        third = [
            {"tag_name": "linux-v0.1.0-preview.12", "prerelease": True},
            {"tag_name": "linux-v0.1.0-preview.11"},
        ]
        fetch.side_effect = [response(first), response(second, '<https://other.invalid/>; rel="next"'),
                             response(third)]
        self.assertEqual(updates.latest_linux_release(), "0.1.0-preview.12")
        for page, call in enumerate(fetch.call_args_list, 1):
            request, = call.args
            self.assertEqual(request.full_url, "https://api.github.com/repos/wikivibe-dev/wikivibe-desktop/"
                             f"releases?per_page=100&page={page}")
            self.assertFalse(request.has_header("Authorization"))
            self.assertFalse(request.has_header("Cookie"))

    @patch("updates.urllib.request.urlopen")
    def test_no_linux_release_does_not_offer_foreign_or_malformed_tags(self, fetch):
        tags = [None, 42, "v1.2.3", "macos-v1.2.3", "linux-v1.2", "linux-v1.2.3-preview.x",
                "linux-v1.2.3/../../other", "linux-v1.2.3?redirect=other", "linux-v1.2.3\n"]
        fetch.return_value = response([{"tag_name": tag} for tag in tags] + [None, {}])
        self.assertIsNone(updates.latest_linux_release())

    @patch("updates.urllib.request.urlopen")
    def test_truncated_result_never_reports_up_to_date(self, fetch):
        first = [{"tag_name": "linux-v0.1.0"}]
        fetch.side_effect = [response(first, '<https://api.github.com/>; rel="next"'),
                             response({"message": "Rate limit exceeded"})]
        with self.assertRaises(ValueError):
            updates.latest_linux_release()


class UpgradeTests(unittest.TestCase):
    def offer(self, suffix, body=b'package'):
        data = io.BytesIO(body)
        data.geturl = lambda: 'https://release-assets.githubusercontent.com/fixture'
        asset = dict(name='wikivibe-linux_0.1.0.preview.6_amd64' + suffix,
                     size=7, digest='sha256:' + hashlib.sha256(b'package').hexdigest())
        release = dict(tag_name='linux-v0.1.0-preview.6', assets=[asset])
        return patch('updates.urllib.request.urlopen', side_effect=[response(release), data])

    def test_appimage_rejects_corruption_and_replaces_only_verified_file(self):
        with tempfile.TemporaryDirectory() as folder:
            image = Path(folder) / 'My WikiVibe'
            image.write_bytes(b'original')
            image.chmod(0o700)
            for body in (b'changed', b'short', b'package!'):
                with self.offer('.AppImage', body), self.assertRaises(ValueError):
                    updates._upgrade('0.1.0-preview.5', '0.1.0-preview.6', image)
                self.assertEqual(image.read_bytes(), b'original')
            with self.offer('.AppImage'):
                launcher = updates._upgrade('0.1.0-preview.5', '0.1.0-preview.6', image)
            self.assertEqual(Path(launcher).read_bytes(), b'package')
            self.assertEqual(image.stat().st_mode & 0o777, 0o700)
            self.assertEqual(list(Path(folder).iterdir()), [image])

    def test_appimage_changed_during_download_is_not_overwritten_or_recreated(self):
        for action in ('replace', 'rewrite', 'remove', 'symlink'):
            with self.subTest(action=action), tempfile.TemporaryDirectory() as folder:
                image = Path(folder) / 'WikiVibe.AppImage'
                image.write_bytes(b'old')
                other = Path(folder) / 'other'
                other.write_bytes(b'manual install')

                def download(version, package):
                    package.write_bytes(b'new')
                    if action == 'replace':
                        other.replace(image)
                    elif action == 'rewrite':
                        image.write_bytes(b'manual install')
                    else:
                        image.unlink()
                        if action == 'symlink':
                            image.symlink_to(other)

                with patch('updates._download', side_effect=download), self.assertRaises(updates._ImageChanged):
                    updates._upgrade('0.1.0-preview.5', '0.1.0-preview.6', image)
                if action == 'remove':
                    self.assertFalse(image.exists())
                else:
                    self.assertEqual(image.read_bytes(), b'manual install')
                    self.assertEqual(image.is_symlink(), action == 'symlink')
                self.assertFalse(any(path.is_dir() for path in Path(folder).iterdir()))

    @patch('updates.subprocess.run')
    @patch('updates.subprocess.check_output')
    def test_deb_checks_identity_before_authorization_and_cleans_up_on_cancel(self, metadata, run):
        metadata.return_value = 'foreign-package'
        with self.offer('.deb'), self.assertRaises(ValueError):
            updates._upgrade('0.1.0-preview.5', '0.1.0-preview.6', None)
        run.assert_not_called()
        metadata.side_effect = ['wikivibe-linux', '0.1.0~preview.6', 'amd64']
        run.side_effect = subprocess.CalledProcessError(126, 'pkexec')
        with self.offer('.deb'), self.assertRaises(subprocess.CalledProcessError):
            updates._upgrade('0.1.0-preview.5', '0.1.0-preview.6', None)
        command, = run.call_args.args
        self.assertEqual(command[:3], ['/usr/bin/pkexec', '/usr/bin/apt-get', 'install'])
        self.assertFalse(command[-1].exists())

class UpdateNotificationTests(unittest.TestCase):
    def setUp(self):
        # Exercise the worker without requiring PyGObject or a running desktop session.
        self.desktop = Mock(home=Path.home())
        self.gi = Mock()
        self.start_patch(patch.dict("sys.modules", {"gi.repository": self.gi}))
        self.pending = Queue()
        self.gi.GLib.idle_add.side_effect = lambda *args: self.pending.put(args)
        self.button = self.gi.Gtk.Button.new_with_label.return_value
        self.link = self.gi.Gtk.LinkButton.new_with_label.return_value
        self.fetch = self.start_patch(patch("updates.urllib.request.urlopen"))
        self.start_patch(patch("updates.installed_version", return_value="0.1.0-preview.3"))

    def start_patch(self, context):
        self.addCleanup(context.stop)
        return context.start()

    def finish_check(self):
        callback, *args = self.pending.get(timeout=2)
        callback(*args)

    def test_only_newer_release_notifies_once(self):
        self.fetch.side_effect = [response([{"tag_name": tag}]) for tag in (
            "linux-v0.1.0-preview.2", "linux-v0.1.0-preview.3", "linux-v0.1.0", "linux-v0.1.0")]
        updates.install(self.desktop, Mock())
        self.finish_check()
        _, periodic_check, *args = self.gi.GLib.timeout_add_seconds.call_args.args
        periodic_check(*args)
        self.finish_check()
        self.desktop.send_notification.assert_not_called()
        for _ in range(2):
            periodic_check(*args)
            self.finish_check()
        self.desktop.send_notification.assert_called_once()
        self.link.set_uri.assert_called_with(
            "https://github.com/wikivibe-dev/wikivibe-desktop/releases/tag/linux-v0.1.0")

    def test_changed_appimage_after_launch_refuses_update_without_quitting(self):
        with tempfile.TemporaryDirectory() as folder:
            image = Path(folder) / 'WikiVibe.AppImage'
            image.write_bytes(b'old')
            self.desktop.busy = self.desktop.confirmation_open = False
            self.desktop.start.side_effect = lambda work, message, done: done(work())
            self.fetch.return_value = response([{"tag_name": "linux-v0.1.0-preview.6"}])
            with patch.dict(os.environ, APPDIR=str(Path(updates.__file__).resolve().parent), APPIMAGE=str(image)):
                updates.install(self.desktop, Mock())
                self.finish_check()
            upgrade = self.gi.Gtk.Button.return_value
            upgrade.show.assert_called_once()
            self.desktop.start.assert_not_called()
            newer = image.with_name('newer')
            newer.write_bytes(b'manual install')
            newer.replace(image)
            _, clicked = upgrade.connect.call_args.args
            clicked(upgrade)
            self.desktop.quit.assert_not_called()
            self.fetch.assert_called_once()
            self.desktop.status.set_text.assert_called_with(
                updates.tr("The AppImage moved or changed. Reopen WikiVibe from the current file."))
            self.assertEqual(image.read_bytes(), b'manual install')
            upgrade.set_sensitive.assert_called_with(True)

    def test_isolated_home_skips_automatic_checks_but_manual_retry_works(self):
        self.desktop.home = Path.home() / "smoke"
        self.fetch.side_effect = [TimeoutError(), response([{"tag_name": "linux-v0.2.0"}])]
        updates.install(self.desktop, Mock())
        self.gi.GLib.timeout_add_seconds.assert_not_called()
        self.fetch.assert_not_called()
        _, clicked = self.button.connect.call_args.args
        clicked(self.button)
        self.finish_check()
        self.button.set_sensitive.assert_called_with(True)
        clicked(self.button)
        self.finish_check()
        self.link.show.assert_called_once()
        self.desktop.send_notification.assert_not_called()
