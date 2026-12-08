#!/usr/bin/env python3
"""Replace the single installed stupidchat app, preserving its separate user data."""
import argparse
import os
import pathlib
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument("app", type=pathlib.Path)
args = parser.parse_args()
source = args.app.resolve()
with (source / "Contents/Info.plist").open("rb") as stream:
    info = plistlib.load(stream)
if info.get("CFBundleIdentifier") != "app.tiho.privatechat":
    parser.error("Expected the stupidchat Mac application")
subprocess.run(["codesign", "--verify", "--deep", "--strict", str(source)], check=True)
entitlements = subprocess.check_output(["codesign", "-d", "--entitlements", ":-", str(source)], stderr=subprocess.DEVNULL)
if not plistlib.loads(entitlements or b"<plist><dict/></plist>").get("keychain-access-groups") and info.get("StupidChatStorage") != "native-login-keychain":
    parser.error("The Mac build needs signed Keychain entitlements")
directory = pathlib.Path.home() / "Applications"
directory.mkdir(exist_ok=True)
destination = directory / "StupidChat.app"
staging = pathlib.Path(tempfile.mkdtemp(prefix=".stupidchat-update-", dir=directory))
try:
    candidate = staging / "StupidChat.app"
    subprocess.run(["ditto", str(source), str(candidate)], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(candidate)], check=True)
    for line in subprocess.check_output(["ps", "-axo", "pid=,command="], text=True).splitlines():
        if "/Contents/MacOS/StupidChat" in line:
            pid = int(line.strip().split(None, 1)[0])
            os.kill(pid, signal.SIGTERM)
    time.sleep(1)
    previous = None
    if destination.exists():
        trash = pathlib.Path.home() / ".Trash"
        trash.mkdir(exist_ok=True)
        previous = trash / ("stupidchat-previous-" + str(time.time_ns()) + ".app")
        destination.rename(previous)
    try:
        candidate.rename(destination)
    except OSError:
        if previous is not None:
            previous.rename(destination)
        raise
finally:
    shutil.rmtree(staging)
register = pathlib.Path("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
if register.exists():
    if source != destination:
        subprocess.run([str(register), "-u", str(source)], check=True)
    subprocess.run([str(register), "-f", str(destination)], check=True)
subprocess.run(["open", str(destination)], check=True)
print("Updated " + str(destination))
