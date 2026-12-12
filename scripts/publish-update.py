#!/usr/bin/env python3
"""Publish immutable versioned assets, then advance the signed Sparkle feed."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET

REPOSITORY = "wikivibe-dev/wikivibe-desktop"
FEED_TAG = "update-feed"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
TOOLS = Path("build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin")


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def release(tag):
    result = subprocess.run(["gh", "api", f"repos/{REPOSITORY}/releases/tags/{tag}"], capture_output=True, text=True)
    if result.returncode == 0:
        return json.loads(result.stdout)
    if "HTTP 404" in result.stderr:
        return None
    raise RuntimeError("Could not query release metadata; refusing to publish")


def version():
    source = Path("project.yml").read_text()
    build = re.search(r'^    CURRENT_PROJECT_VERSION: "([0-9]+)"$', source, re.M).group(1)
    marketing = re.search(r'^    MARKETING_VERSION: "([0-9.]+)"$', source, re.M).group(1)
    return build, marketing, f"v{marketing}-preview.{build}"


def download(tag, name, directory):
    directory.mkdir(parents=True, exist_ok=True)
    run("gh", "release", "download", tag, "--repo", REPOSITORY,
        "--pattern", name, "--dir", str(directory), "--clobber")
    return directory / name


def feed_version(path):
    versions = [int(node.text) for node in ET.parse(path).getroot().findall(f"./channel/item/{{{SPARKLE}}}version")]
    if not versions:
        raise RuntimeError("Update feed contains no version; refusing to replace it")
    return max(versions)


def current_feed_version():
    if release(FEED_TAG) is None:
        return 0
    return feed_version(download(FEED_TAG, "appcast.xml", Path("build/previous-feed")))


def plan():
    build, _, tag = version()
    previous = current_feed_version()
    existing = release(tag)
    publish = previous < int(build)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"publish={str(publish).lower()}\nbuild_required={str(publish and existing is None).lower()}\nbuild={build}\ntag={tag}\n")
    print(f"Build {build}; channel {previous}; {'publish/resume' if publish else 'already covered'}")


def verify(appcast, dmg, build, secret):
    run(str(TOOLS / "sign_update"), "--ed-key-file", "-", "--verify", str(appcast), input=secret + "\n", text=True)
    item = ET.parse(appcast).getroot().find("./channel/item")
    if item is None or item.findtext(f"{{{SPARKLE}}}version") != build:
        raise RuntimeError("Feed version does not match the requested build")
    enclosure = item.find("enclosure")
    signature = enclosure.get(f"{{{SPARKLE}}}edSignature") if enclosure is not None else None
    if not signature or int(enclosure.get("length", "0")) != dmg.stat().st_size:
        raise RuntimeError("Archive signature or length is missing/incorrect")
    _, _, tag = version()
    expected_url = f"https://github.com/{REPOSITORY}/releases/download/{tag}/{dmg.name}"
    if enclosure.get("url") != expected_url:
        raise RuntimeError("Feed points outside the versioned release")
    run(str(TOOLS / "sign_update"), "--ed-key-file", "-", "--verify", str(dmg), signature,
        input=secret + "\n", text=True)


def live_feed_url():
    """The feed GitHub actually serves, read back after an upload."""
    directory = Path("build/live-feed")
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir(parents=True)
    run("gh", "release", "download", FEED_TAG, "--repo", REPOSITORY,
        "--pattern", "appcast.xml", "--dir", str(directory), "--clobber")
    root = ET.parse(directory / "appcast.xml").getroot()
    item = root.find("./channel/item")
    enclosure = item.find("enclosure") if item is not None else None
    if item is None or enclosure is None:
        raise RuntimeError("Live update feed has no item or enclosure")
    return item.findtext(f"{{{SPARKLE}}}version"), enclosure.get("url")


def verify_live_feed(build, tag):
    """Refuse to finish while the published feed points somewhere else.

    A feed is only useful if every installed copy downloads the archive from
    the repository this app updates from. This caught the channel still naming
    the repository's pre-transfer path.
    """
    live_version, live_url = live_feed_url()
    expected = f"https://github.com/{REPOSITORY}/releases/download/{tag}/WikiVibe-preview{build}.dmg"
    if live_version != build:
        raise RuntimeError(f"Live feed serves build {live_version}, expected {build}")
    if live_url != expected:
        raise RuntimeError(f"Live feed points outside {REPOSITORY}: {live_url}")


def repair_feed():
    """Rebuild the signed appcast for the current build, without a new release.

    Only the `update-feed` asset is replaced; the versioned archive is downloaded
    and verified, never rebuilt or re-uploaded.
    """
    build, _, tag = version()
    secret = os.environ.pop("SPARKLE_PRIVATE_KEY")
    if len(base64.b64decode(secret, validate=True)) != 32:
        raise RuntimeError("Signing key must be an Ed25519 seed")
    if release(tag) is None:
        raise RuntimeError(f"Versioned release {tag} is missing; nothing to point the feed at")
    directory = Path("build/feed-repair")
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir(parents=True)
    dmg = download(tag, f"WikiVibe-preview{build}.dmg", directory)
    appcast = directory / "appcast.xml"
    run("bash", "scripts/developer-id.sh", "verify", str(dmg))
    # A fresh directory: generate_appcast would otherwise merge a copied feed
    # and keep the stale download URL it is meant to replace.
    run(str(TOOLS / "generate_appcast"), "--ed-key-file", "-", "--maximum-deltas", "0",
        "--maximum-versions", "1", "--download-url-prefix",
        f"https://github.com/{REPOSITORY}/releases/download/{tag}/",
        str(directory), input=secret + "\n", text=True)
    verify(appcast, dmg, build, secret)
    secret = None
    if release(FEED_TAG) is None:
        run("gh", "release", "create", FEED_TAG, str(appcast), "--repo", REPOSITORY,
            "--target", os.environ["GITHUB_SHA"], "--prerelease", "--title", "WikiVibe update channel",
            "--notes", "Signed Sparkle appcast. Updated only after a versioned release is available.")
    else:
        run("gh", "release", "upload", FEED_TAG, str(appcast), "--repo", REPOSITORY, "--clobber")
    verify_live_feed(build, tag)


def publish():
    build, marketing, tag = version()
    if current_feed_version() >= int(build):
        print("Channel already contains this build or newer; nothing to replace")
        return
    secret = os.environ.pop("SPARKLE_PRIVATE_KEY")
    if len(base64.b64decode(secret, validate=True)) != 32:
        raise RuntimeError("Signing key must be an Ed25519 seed")
    archives = Path("build/updates")
    existing = release(tag)
    dmg = archives / f"WikiVibe-preview{build}.dmg"
    appcast = archives / "appcast.xml"
    checksum = dmg.with_suffix(".dmg.sha256")
    if existing is None:
        if not dmg.is_file():
            raise RuntimeError("Built DMG is missing")
        run("bash", "scripts/developer-id.sh", "verify", str(dmg))
        # No key file or Keychain entry: Sparkle reads the seed through stdin.
        run(str(TOOLS / "generate_appcast"), "--ed-key-file", "-", "--maximum-deltas", "0",
            "--maximum-versions", "1", "--download-url-prefix",
            f"https://github.com/{REPOSITORY}/releases/download/{tag}/", str(archives), input=secret + "\n", text=True)
        verify(appcast, dmg, build, secret)
        checksum.write_text(f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {dmg.name}\n")
        notes = Path("build/update-notes.md")
        notes.write_text(f"WikiVibe {marketing}, build {build}.\n\n"
                         "Universal arm64/x86_64, macOS 15+. Signed Sparkle updates; choose Update in Settings. "
                         "Developer ID signed and notarized. The first upgrade from ad-hoc signing may require Keychain approval. Existing builds without an updater need one manual installation.\n\n"
                         f"Commit: {os.environ['GITHUB_SHA']}\n\nSHA-256: `{checksum.read_text().split()[0]}`\n")
        # A draft hides incomplete uploads. Existing versioned assets are never replaced.
        run("gh", "release", "create", tag, str(dmg), str(checksum), str(appcast),
            "--repo", REPOSITORY, "--target", os.environ["GITHUB_SHA"], "--prerelease", "--draft",
            "--title", f"WikiVibe Preview {build}", "--notes-file", str(notes))
    else:
        # Resume a failed feed publication using the original assets, never a rebuild.
        for name in (dmg.name, checksum.name, appcast.name):
            download(tag, name, archives)
        run("bash", "scripts/developer-id.sh", "verify", str(dmg))
        verify(appcast, dmg, build, secret)
        if checksum.read_text().split()[0] != hashlib.sha256(dmg.read_bytes()).hexdigest():
            raise RuntimeError("Original release checksum does not match its archive")
    secret = None
    if existing is None or existing.get("draft"):
        run("gh", "release", "edit", tag, "--repo", REPOSITORY, "--draft=false")
    # Advance the feed only after all versioned assets are public.
    if release(FEED_TAG) is None:
        run("gh", "release", "create", FEED_TAG, str(appcast), "--repo", REPOSITORY,
            "--target", os.environ["GITHUB_SHA"], "--prerelease", "--title", "WikiVibe update channel",
            "--notes", "Signed Sparkle appcast. Updated only after a versioned release is available.")
    else:
        run("gh", "release", "upload", FEED_TAG, str(appcast), "--repo", REPOSITORY, "--clobber")
    verify_live_feed(build, tag)


COMMANDS = {"plan": plan, "publish": publish, "repair-feed": repair_feed}

if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in COMMANDS:
        print(f"usage: {Path(sys.argv[0]).name} {{{'|'.join(COMMANDS)}}}", file=sys.stderr)
        sys.exit(2)
    COMMANDS[sys.argv[1]]()
