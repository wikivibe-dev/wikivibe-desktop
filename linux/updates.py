"""Check public Linux releases and install a verified package on user request."""

import hashlib
import json
import os
import re
import stat
import subprocess
import tempfile
import threading
import urllib.request
from http.client import HTTPException
from pathlib import Path

from i18n import tr

_REPO = "wikivibe-dev/wikivibe-desktop"
_API = f"https://api.github.com/repos/{_REPO}/releases"
_TAG = f"https://github.com/{_REPO}/releases/tag/linux-v"
_VERSION = re.compile(r"([0-9]+)\.([0-9]+)\.([0-9]+)(?:-preview\.([0-9]+))?")
_PAGE_SIZE = 100
_MAX_PAGES = 10
_MAX_BYTES = 4 * 1024 * 1024


def version_key(version):
    """The Linux workflow publishes X.Y.Z-preview.N and X.Y.Z (after all previews)."""
    if not isinstance(version, str) or len(version) > 64:
        return None
    match = _VERSION.fullmatch(version)
    if not match:
        return None
    major, minor, patch, preview = match.groups()
    return int(major), int(minor), int(patch), preview is None, int(preview or 0)


def installed_version():
    try:
        debian = Path(__file__).with_name("version").read_text(encoding="ascii").strip()
    except (OSError, UnicodeError):
        return None
    version = debian.replace("~", "-", 1)
    return version if version_key(version) is not None else None


def latest_linux_release():
    # /latest excludes previews and the newest release in this repo may be for macOS.
    best = best_key = None
    for page in range(1, _MAX_PAGES + 1):
        request = urllib.request.Request(
            f"{_API}?per_page={_PAGE_SIZE}&page={page}",
            headers={"Accept": "application/vnd.github+json", "User-Agent": "WikiVibe-Linux"},
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            data = response.read(_MAX_BYTES + 1)
            if len(data) > _MAX_BYTES:
                raise ValueError("Oversized release list")
            releases = json.loads(data)
            if not isinstance(releases, list):
                raise ValueError("Invalid release list")
            # Never follow arbitrary URLs from the response, even for pagination.
            links = response.headers.get("Link")
            more = 'rel="next"' in links if links else len(releases) == _PAGE_SIZE
        for release in releases:
            if not isinstance(release, dict) or release.get("draft"):
                continue
            tag = release.get("tag_name")
            if not isinstance(tag, str) or not tag.startswith("linux-v"):
                continue
            version = tag.removeprefix("linux-v")
            key = version_key(version)
            if key is not None and (best_key is None or key > best_key):
                best, best_key = version, key
        if not more:
            return best
    raise ValueError("Incomplete release list")


def _download(version, package):
    # GitHub normalizes '~' to '.' in published asset names. Use its API digest,
    # not a checksum file fetched from the same download redirect.
    tag = 'linux-v' + version
    name = f'wikivibe-linux_{version.replace("-", ".")}_amd64{package.suffix}'
    with urllib.request.urlopen(f'{_API}/tags/{tag}', timeout=15) as response:
        data = response.read(_MAX_BYTES + 1)
    if len(data) > _MAX_BYTES:
        raise ValueError('Oversized release')
    release = json.loads(data)
    if not isinstance(release, dict) or release.get('tag_name') != tag or release.get('draft'):
        raise ValueError('Unexpected release')
    asset, = (a for a in release['assets'] if isinstance(a, dict) and a.get('name') == name)
    size = asset['size']
    if type(size) is not int or not 0 < size <= 256 * 1024 * 1024:
        raise ValueError('Invalid package size')
    digest = hashlib.sha256()
    url = f'https://github.com/{_REPO}/releases/download/{tag}/{name}'
    with urllib.request.urlopen(url, timeout=30) as source, package.open('xb') as target:
        if not source.geturl().startswith('https://'):
            raise ValueError('Insecure download')
        while chunk := source.read(256 * 1024):
            size -= len(chunk)
            if size < 0:
                raise ValueError('Oversized package')
            digest.update(chunk)
            target.write(chunk)
        if size or asset['digest'] != 'sha256:' + digest.hexdigest():
            raise ValueError('Invalid package digest')
        target.flush()
        os.fsync(target.fileno())


class _ImageChanged(ValueError):
    """The running AppImage no longer matches the file at its startup path."""


def _check_image(image, original=None):
    try:
        current = image.lstat()
    except OSError as exc:
        raise _ImageChanged from exc
    if not stat.S_ISREG(current.st_mode):
        raise _ImageChanged
    if original is not None and (
        not os.path.samestat(current, original)
        or current.st_size != original.st_size
        or current.st_mtime_ns != original.st_mtime_ns
        or current.st_ctime_ns != original.st_ctime_ns
        or current.st_mode != original.st_mode
    ):
        raise _ImageChanged
    return current


def _upgrade(current, version, image, original=None):
    if version_key(version) <= version_key(current):
        raise ValueError('Not an upgrade')
    if image:
        original = _check_image(image, original)
    # Stage beside the running AppImage so replacement is a single rename.
    with tempfile.TemporaryDirectory(dir=image.parent if image else '/tmp') as directory:
        package = Path(directory) / ('update.AppImage' if image else 'update.deb')
        _download(version, package)
        if image:
            # Keep private installations private. Never copy special or shared write bits.
            package.chmod((original.st_mode & 0o755) | 0o100)
            _check_image(image, original)
            os.replace(package, image)
            return str(image)
        expected = ('wikivibe-linux', version.replace('-', '~'), 'amd64')
        for field, value in zip(('Package', 'Version', 'Architecture'), expected):
            actual = subprocess.check_output(['/usr/bin/dpkg-deb', '-f', package, field], text=True)
            if actual.strip() != value:
                raise ValueError('Unexpected package metadata')
        subprocess.run(['/usr/bin/pkexec', '/usr/bin/apt-get', 'install', '--no-remove', '-y', package],
                       check=True)
        return '/usr/bin/wikivibe-linux'


def _appimage():
    appdir = os.environ.get('APPDIR')
    image = os.environ.get('APPIMAGE')
    if appdir and image and Path(__file__).resolve().is_relative_to(Path(appdir).resolve()):
        try:
            path = Path(image).resolve(strict=True)
            return path, _check_image(path)
        except (OSError, RuntimeError, _ImageChanged):
            pass
    return None, None


def install(desktop, header):
    """Attach an independent update check to the GTK 3 account window."""
    from gi.repository import Gio, GLib, Gtk

    menu = Gtk.MenuButton()
    menu.set_label(tr("Updates"))
    header.pack_start(menu)
    popover = Gtk.Popover.new(menu)
    menu.set_popover(popover)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, margin=12)
    popover.add(box)
    current = installed_version()
    if current is None:
        box.add(Gtk.Label(label=tr("Installed version unavailable.")))
        box.show_all()
        return

    box.add(Gtk.Label(label=tr("Installed: {version}", version=current), xalign=0))
    status = Gtk.Label(xalign=0)
    status.set_line_wrap(True)
    status.set_max_width_chars(40)
    box.add(status)
    link = Gtk.LinkButton.new_with_label(_TAG + current, tr("View release on GitHub"))
    link.set_no_show_all(True)
    box.add(link)
    button = Gtk.Button.new_with_label(tr("Check for updates"))
    box.add(button)
    upgrade = Gtk.Button(label=tr("Update and restart"))
    upgrade.set_no_show_all(True)
    upgrade.get_style_context().add_class("suggested-action")
    box.add(upgrade)
    image, original = _appimage()
    supported = image is not None or Path(__file__).resolve().parent == Path('/usr/lib/wikivibe-linux')
    box.show_all()
    last_update = None

    def apply(_):
        if desktop.busy or desktop.confirmation_open:
            status.set_text(tr("Wait for the current operation to finish."))
            return
        version = last_update
        button.set_sensitive(False)
        upgrade.set_sensitive(False)
        message = tr("Downloading and installing WikiVibe {version}...", version=version)
        status.set_text(message)

        def work():
            try:
                return _upgrade(current, version, image, original), None
            except _ImageChanged:
                return None, tr("The AppImage moved or changed. Reopen WikiVibe from the current file.")
            except (OSError, HTTPException, ValueError, KeyError, TypeError, RecursionError, subprocess.SubprocessError):
                return None, tr("Update cancelled or failed. Retry or install from GitHub.")

        def completed(result):
            launcher, error = result
            if launcher:
                desktop.restart = launcher
                desktop.quit()
                return
            button.set_sensitive(True)
            upgrade.set_sensitive(True)
            status.set_text(error)
            desktop.status.set_text(error)

        desktop.start(work, message, completed)

    upgrade.connect('clicked', apply)

    def finished(latest, failed, automatic):
        nonlocal last_update
        button.set_sensitive(True)
        if failed:
            status.set_text(tr("Could not check for updates. Try again later."))
            return
        if latest is None or version_key(latest) <= version_key(current):
            status.set_text(tr("No Linux releases found.") if latest is None else tr("WikiVibe is up to date."))
            link.hide()
            upgrade.hide()
            menu.get_style_context().remove_class("suggested-action")
            return
        message = tr("WikiVibe {version} is available for Linux.", version=latest)
        status.set_text(message)
        link.set_uri(_TAG + latest)
        link.show()
        if supported:
            upgrade.show()
        menu.get_style_context().add_class("suggested-action")
        if automatic and latest != last_update:
            notification = Gio.Notification.new("WikiVibe")
            notification.set_body(message)
            desktop.send_notification("linux-update", notification)
        last_update = latest

    def worker(automatic):
        try:
            latest = latest_linux_release()
        except (OSError, HTTPException, ValueError, RecursionError):
            GLib.idle_add(finished, None, True, automatic)
        else:
            GLib.idle_add(finished, latest, False, automatic)

    def check(automatic):
        # Do not compete with session restore for Desktop.start's account busy flag.
        if button.get_sensitive():
            button.set_sensitive(False)
            upgrade.hide()
            status.set_text(tr("Checking for updates..."))
            threading.Thread(target=worker, args=(automatic,), daemon=True).start()
        return GLib.SOURCE_CONTINUE

    button.connect("clicked", lambda _: check(False))
    if desktop.home == Path.home():
        check(True)
        GLib.timeout_add_seconds(24 * 60 * 60, check, True)
