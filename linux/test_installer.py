import os
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import installer
from client import AccountKey, ClientError
from i18n import tr


class InstallerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix='home with spaces $() ')
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.bin = self.home / 'tools'
        self.bin.mkdir()
        # Isolate both tool and agent lookup: never use a real npm or network.
        self.enter_patch(patch.object(installer, '_SYSTEM_PATH', str(self.bin)))
        self.cancel = threading.Event()

    def enter_patch(self, context):
        self.addCleanup(context.stop)
        return context.start()

    def tool(self, name, script):
        path = self.bin / name
        path.write_text('#!/bin/sh\nset -eu\n' + script)
        path.chmod(0o700)
        return path

    def test_unsafe_target_and_root_never_launch(self):
        self.tool('npm', 'echo launched > launched')
        (self.home / '.local').symlink_to(self.bin)
        with self.assertRaises(ClientError):
            installer._install(self.home, 'pi', None, self.cancel)
        (self.home / '.local').unlink()
        with patch('installer.os.geteuid', return_value=0), self.assertRaises(ClientError):
            installer._install(self.home, 'pi', None, self.cancel)
        self.assertFalse((self.home / 'launched').exists())

    @patch('installer._check_home')  # Also exercise child processes in root-owned CI sandboxes.
    def test_missing_agent_failure_retry_version_and_no_redownload(self, _):
        self.tool('npm', 'exit 9')
        with self.assertRaises(ClientError):
            installer._install(self.home, 'pi', None, self.cancel)
        self.tool('npm', '''
[ "$#" -eq 6 ] && [ "$3" = --ignore-scripts ] && [ "$5" = "$HOME/.local" ] || exit 1
[ -z "${WIKIVIBE_API_KEY-}${NODE_OPTIONS-}" ]
/bin/mkdir -p "$5/bin"
echo installed >> "$HOME/log"
/bin/cp "$HOME/tools/version" "$5/bin/pi"
''')
        self.tool('version', '''
[ "$1" = --version ]
[ -z "${WIKIVIBE_API_KEY-}${NODE_OPTIONS-}" ]
echo checked >> "$HOME/log"
''')
        with patch.dict(os.environ, {'WIKIVIBE_API_KEY': 'fixture', 'NODE_OPTIONS': 'fixture'}):
            installer._install(self.home, 'pi', None, self.cancel)
            existing = installer._executable(self.home, 'pi')
            installer._install(self.home, 'pi', existing, self.cancel)
        self.assertEqual((self.home / 'log').read_text().splitlines(), ['installed', 'checked', 'checked'])
        Path(existing).unlink()
        with self.assertRaises(ClientError):
            installer._install(self.home, 'pi', existing, self.cancel)
        self.assertFalse(Path(existing).exists())  # Verify did not authorize reinstallation.

    @patch('installer._check_home')
    def test_missing_or_broken_executable_is_not_success(self, _):
        self.tool('npm', 'exit 0')
        with self.assertRaises(ClientError):
            installer._install(self.home, 'pi', None, self.cancel)
        bad = self.tool('pi', 'exit 3')
        with self.assertRaises(ClientError):
            installer._install(self.home, 'pi', str(bad), self.cancel)

    @patch('installer._check_home')
    def test_failed_download_is_not_masked_by_successful_shell(self, _):
        self.tool('curl', 'exit 22')
        self.tool('sh', 'exit 0')
        with self.assertRaises(ClientError) as error:
            installer._install(self.home, 'omp', None, self.cancel)
        self.assertIn(tr('Installation failed. Check your home directory, network and required tools, then retry.'),
                      str(error.exception))

    def test_timeout_and_unknown_agent_do_not_launch_a_followup(self):
        with self.assertRaises(TimeoutError):
            installer._run(['/bin/sleep', '5'], self.home, self.cancel, 0)
        with self.assertRaises(ValueError):
            installer._executable(self.home, '../tools/pi')

    def test_running_process_cancel_stops_before_next_step(self):
        class StopAfterLaunch(threading.Event):
            def wait(self, timeout):
                self.set()
                return True

        cancel = StopAfterLaunch()
        installer._run(['/bin/sh', '-c', '/bin/sleep 5; echo late > late'], self.home, cancel, 10)
        installer._run(['/bin/sh', '-c', 'echo next > next'], self.home, cancel, 10)
        self.assertTrue(cancel.is_set())
        self.assertFalse((self.home / 'late').exists())
        self.assertFalse((self.home / 'next').exists())


class ConsentTests(unittest.TestCase):
    """Drive the GTK callbacks without a display, downloads or real credentials."""

    def setUp(self):
        self.desktop = Mock(busy=False, confirmation_open=False, home=Path('/fixture'))
        self.desktop.selected_agents.return_value = ['pi', 'codex']
        self.desktop.agent_checks = {'pi': Mock(), 'codex': Mock()}
        self.desktop.gateway.get_active.return_value = 0
        self.desktop.selected_key.return_value = AccountKey(1, 'personal', 'fixture-key', ['openai_responses'])
        self.desktop.start.side_effect = lambda work, _, done: done(work())
        self.gtk = Mock()
        self.widgets = []

        def dialog(**kwargs):
            widget = Mock()
            widget.callbacks = {}
            widget.connect.side_effect = widget.callbacks.__setitem__
            widget.destroy.side_effect = lambda: widget.callbacks['destroy'](widget)
            self.widgets.append(widget)
            return widget

        self.gtk.Dialog.side_effect = dialog
        combo = self.gtk.ComboBoxText.return_value
        combo.get_active_id.return_value = 'pi'
        combo.set_active_id.side_effect = lambda _: combo.connect.call_args.args[1](combo)
        with patch.dict('sys.modules', {'gi.repository': Mock(Gtk=self.gtk)}):
            button = installer.install_controls(self.desktop, Mock())
        self.click = button.connect.call_args.args[1]
        self.accept = self.gtk.ResponseType.ACCEPT
        self.cancel = self.gtk.ResponseType.CANCEL
        lookup = patch.object(installer, '_executable', return_value=None)
        self.addCleanup(lookup.stop)
        lookup.start()
        install = patch.object(installer, '_install', return_value=None)
        self.addCleanup(install.stop)
        self.install = install.start()

    def respond(self, response):
        widget = self.widgets[-1]
        widget.callbacks['response'](widget, response)

    def test_cancel_and_retry_need_separate_consent_for_install_and_preview(self):
        self.click(None)
        self.respond(self.cancel)
        self.install.assert_not_called()
        self.assertFalse(self.desktop.confirmation_open)
        self.install.side_effect = [ClientError('failure'), None]
        self.click(None)
        self.respond(self.accept)
        self.install.assert_called_once()
        self.desktop.preview_agents.assert_not_called()
        self.respond(self.accept)  # Retry.
        self.desktop.preview_agents.assert_not_called()
        self.respond(self.cancel)  # Decline preview.
        self.desktop.preview_agents.assert_not_called()
        self.desktop.agent_checks['codex'].set_active.assert_not_called()

    def test_accept_preview_targets_only_the_installed_agent(self):
        self.click(None)
        self.respond(self.accept)
        self.respond(self.accept)
        self.desktop.agent_checks['pi'].set_active.assert_called_once_with(True)
        self.desktop.agent_checks['codex'].set_active.assert_called_once_with(False)
        self.desktop.preview_agents.assert_called_once_with(False)

    def test_stale_choice_and_incompatible_key_never_start_setup(self):
        self.click(None)
        self.respond(self.accept)
        self.desktop.gateway.get_active.return_value = 1
        self.respond(self.accept)
        self.desktop.preview_agents.assert_not_called()
        self.desktop.selected_key.return_value = AccountKey(2, 'other', 'fixture-key', ['anthropic_messages'])
        self.click(None)
        self.respond(self.accept)
        self.assertFalse(self.desktop.confirmation_open)
        self.desktop.preview_agents.assert_not_called()

    def test_changed_key_cannot_receive_another_keys_preview(self):
        self.click(None)
        self.respond(self.accept)
        self.desktop.selected_key.return_value = AccountKey(1, 'personal', 'replacement', None, 'team')
        self.respond(self.accept)
        self.desktop.preview_agents.assert_not_called()

    def test_late_success_after_cancel_does_not_offer_setup(self):
        self.install.side_effect = lambda *_: self.respond(self.cancel)
        self.click(None)
        self.respond(self.accept)
        self.assertFalse(self.desktop.confirmation_open)
        self.desktop.status.set_text.assert_called_with(tr('Installation cancelled.'))
        self.desktop.preview_agents.assert_not_called()
