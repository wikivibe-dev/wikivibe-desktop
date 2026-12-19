"""User-local CLI installation, separate from AgentSetup preview and Apply."""

import os
import shlex
import shutil
import signal
import stat
import subprocess
import threading
import time

from client import AGENTS, GATEWAYS, ClientError
from i18n import tr

# Sources/Settings/WikiVibeAgentInstallation.swift. Display and run the same
# constants; never interpolate an agent ID, account data or a path into code.
COMMANDS = {
    'codex': 'npm install --global --prefix "$HOME/.local" @openai/codex',
    'omp': 'curl -fsSL https://omp.sh/install | sh -s -- --binary',
    'opencode': 'npm install --global --prefix "$HOME/.local" opencode-ai@1',
    'claude': 'curl -fsSL https://claude.ai/install.sh | bash',
    'pi': 'npm install --global --ignore-scripts --prefix "$HOME/.local" @earendil-works/pi-coding-agent',
    'qwen': 'npm install --global --prefix "$HOME/.local" @qwen-code/qwen-code',
    'droid': 'npm install --global --prefix "$HOME/.local" droid',
}
_SYSTEM_PATH = '/usr/local/bin:/usr/bin:/bin'


def _executable(home, agent):
    if agent not in COMMANDS:
        raise ValueError('Unknown agent')
    locations = [str(home / folder / 'bin') for folder in ('.local', '.omp', '.bun', '.opencode')]
    return shutil.which(agent, path=os.pathsep.join([*locations, _SYSTEM_PATH]))


def _run(args, home, cancel, timeout):
    if cancel.is_set():
        return
    env = {'HOME': str(home), 'PATH': _SYSTEM_PATH, 'LANG': 'C.UTF-8',
           'NPM_CONFIG_USERCONFIG': os.devnull, 'CURL_HOME': os.devnull}
    with subprocess.Popen(args, cwd=home, env=env, start_new_session=True,
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as proc:
        deadline = time.monotonic() + timeout
        while proc.poll() is None:
            if cancel.wait(0.1) or time.monotonic() >= deadline:
                # Stop the whole pipeline, not just its waiting shell.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                if cancel.is_set():
                    return
                raise TimeoutError
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, args)


def _check_home(home, agent):
    uid = os.geteuid()
    if not uid or not home.is_absolute() or os.pathsep in str(home):
        raise PermissionError
    folders = ['', '.local', '.local/bin']
    if COMMANDS[agent].startswith('npm '):
        folders.extend(('.local/lib', '.local/lib/node_modules'))
    elif agent == 'omp':
        folders.extend(('.omp', '.omp/bin'))
    for folder in folders:
        try:
            info = (home / folder).lstat()
        except FileNotFoundError:
            if folder:
                continue
            raise
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid or info.st_mode & 0o022:
            raise PermissionError


def _install(home, agent, existing, cancel):
    """Only a missing-agent confirmation authorizes a download."""
    command = COMMANDS[agent]
    try:
        _check_home(home, agent)
        binary = _executable(home, agent)
        if existing is None and binary is None:
            _run(['/bin/bash', '-o', 'pipefail', '-c', command], home, cancel, 600)
            if cancel.is_set():
                return
            binary = _executable(home, agent)
    except (OSError, subprocess.SubprocessError):
        raise ClientError(tr('Installation failed. Check your home directory, network and required tools, then retry.')) from None
    try:
        if not binary or (existing is not None and existing != binary):
            raise FileNotFoundError
        _run([binary, '--version'], home, cancel, 15)
    except (OSError, subprocess.SubprocessError):
        raise ClientError(tr('Could not verify the agent executable.')) from None


def install_controls(desktop, buttons):
    """Attach to the account actions row; Desktop owns busy sensitivity."""
    from gi.repository import Gtk

    button = Gtk.Button.new_with_label(tr('Install agent…'))
    buttons.pack_start(button, False, False, 0)

    def dialog(title):
        widget = Gtk.Dialog(title=title, transient_for=desktop.window, modal=True)
        widget.get_content_area().set_border_width(14)
        widget.get_content_area().set_spacing(10)
        widget.add_button(tr('Cancel'), Gtk.ResponseType.CANCEL)
        widget.set_default_response(Gtk.ResponseType.CANCEL)
        desktop.confirmation_open = True
        widget.connect('destroy', lambda _: setattr(desktop, 'confirmation_open', False))
        return widget

    def message(widget, text='', selectable=False):
        label = Gtk.Label(label=text, xalign=0, selectable=selectable)
        label.set_line_wrap(True)
        label.set_max_width_chars(58)
        widget.get_content_area().add(label)
        return label

    def offer(agent, key, gateway):
        title = tr('{agent} is installed.', agent=AGENTS[agent])
        desktop.status.set_text(title)

        def compatible():
            if (key is not None and desktop.selected_key() is key and key.supports(agent)
                    and 0 <= gateway < len(GATEWAYS) and desktop.gateway.get_active() == gateway):
                return True
            desktop.status.set_text(title + ' ' + tr('Select a compatible key and gateway, then choose Preview setup.'))
            return False

        if not compatible():
            return
        widget = dialog(title)
        message(widget, tr('Preview compatible models for {agent} only? Nothing is written until you choose Apply.',
                           agent=AGENTS[agent]))
        scope = tr('Team') if key.scope == 'team' else tr('Personal')
        message(widget, f'{tr("API key")}: {scope} · {key.name}\n{tr("Gateway")}: {GATEWAYS[gateway]}')
        widget.add_button(tr('Preview setup'), Gtk.ResponseType.ACCEPT)

        def respond(_, response):
            widget.destroy()
            if response == Gtk.ResponseType.ACCEPT and not desktop.busy and compatible():
                for identifier, check in desktop.agent_checks.items():
                    check.set_active(identifier == agent)
                # Fetch a fresh catalog and let AgentSetup filter models; only
                # the existing fingerprinted Apply can write the configuration.
                desktop.preview_agents(False)

        widget.connect('response', respond)
        widget.show_all()

    def start(agent, existing):
        key, gateway = desktop.selected_key(), desktop.gateway.get_active()
        cancel = threading.Event()
        text = tr('Installing or verifying {agent}…', agent=AGENTS[agent])
        progress = dialog(text)
        message(progress, text)

        def close(*_):
            cancel.set()
            progress.set_sensitive(False)
            return True

        progress.connect('response', close)
        progress.connect('delete-event', close)
        progress.show_all()

        def work():
            try:
                _install(desktop.home, agent, existing, cancel)
            except ClientError as error:
                return str(error)
            return None

        def finished(error):
            progress.destroy()
            if cancel.is_set():
                desktop.status.set_text(tr('Installation cancelled.'))
            elif error:
                desktop.status.set_text(error)
                choose(agent, error)
            else:
                offer(agent, key, gateway)

        desktop.start(work, text, finished)

    def choose(agent, error=None):
        widget = dialog(tr('Install agent…'))
        if error:
            message(widget, error)
        agents = Gtk.ComboBoxText()
        for identifier, name in AGENTS.items():
            agents.append(identifier, name)
        widget.get_content_area().add(agents)
        description = message(widget)
        command = message(widget, selectable=True)
        confirm = widget.add_button(tr('Install'), Gtk.ResponseType.ACCEPT)
        existing = None

        def update(combo):
            nonlocal existing
            selected = combo.get_active_id()
            existing = _executable(desktop.home, selected)
            if existing:
                description.set_text(tr('Already installed. Check the version without downloading again.'))
                command.set_text(shlex.join([existing, '--version']))
                confirm.set_label(tr('Verify'))
            else:
                tools = 'curl' if COMMANDS[selected].startswith('curl ') else 'Node.js, npm'
                description.set_text(tr('Run this third-party installer as your user, without the API key? Requires: {tools}.',
                                        tools=tools))
                command.set_text(COMMANDS[selected] + f'\n{selected} --version')
                confirm.set_label(tr('Install'))

        def respond(_, response):
            selected = agents.get_active_id()
            widget.destroy()
            if response == Gtk.ResponseType.ACCEPT and not desktop.busy:
                start(selected, existing)

        agents.connect('changed', update)
        agents.set_active_id(agent)
        widget.connect('response', respond)
        widget.show_all()

    def clicked(_):
        if not desktop.busy and not desktop.confirmation_open:
            selected = desktop.selected_agents()
            choose(selected[0] if selected else next(iter(AGENTS)))

    button.connect('clicked', clicked)
    return button
