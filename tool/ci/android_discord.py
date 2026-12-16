"""Exercise encrypted Discord transfers through the installed Android app."""

import argparse
import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import tempfile
import time

from android_ui import Android, CheckError, PACKAGE, find, pick_downloads_file


BOOTSTRAP_PORT = 17682
BOOTSTRAP_HELLO = b"organessonium-discord-ci-v1\n"
TEST_PACKAGE = f"{PACKAGE}.discordci"
TEST_ACTIVITY = f"{TEST_PACKAGE}/{PACKAGE}.MainActivity"
DOWNLOADS = "/sdcard/Download"
CHANNEL_TYPES = {"names": 0, "files": 15, "folders": 15, "serial": 0}


def configuration():
    token = os.environ.get("ORGANESSONIUM_CI_BOT_TOKEN", "")
    recovery = os.environ.get("ORGANESSONIUM_CI_RECOVERY", "")
    password = os.environ.get("ORGANESSONIUM_CI_RECOVERY_PASSWORD", "")
    if not re.fullmatch(r"[A-Za-z0-9_.-]{24,160}", token):
        raise CheckError("Set the Discord test bot credential in the CI environment.")
    raw = base64.b64decode(recovery, validate=True)
    if (raw[:4], len(raw)) not in {(b"OEK1", 70), (b"OEK2", 85)}:
        raise CheckError("Set the Discord regression recovery key in the CI environment.")
    if raw.startswith(b"OEK2") and not password:
        raise CheckError("Set the password for the protected regression recovery key.")
    return {
        "token": token,
        "recovery": recovery,
        "password": password,
        "channels": select_channels(token, os.environ.get("ORGANESSONIUM_CI_GUILD_ID", "")),
    }


def select_channels(token, guild_id):
    if guild_id and not re.fullmatch(r"\d{17,22}", guild_id):
        raise CheckError("The Discord test server ID is invalid.")

    connection = http.client.HTTPSConnection("discord.com", timeout=20)

    def get(path):
        connection.request("GET", "/api/v10" + path, headers={
            "Authorization": "Bot " + token,
            "User-Agent": "DiscordBot (https://github.com/Matehfields/Organessonium-mobile, Android CI)",
        })
        response = connection.getresponse()
        body = response.read()
        if response.status != 200:
            raise CheckError(f"The Discord test server check returned HTTP {response.status}.")
        return json.loads(body)

    try:
        guilds = get("/users/@me/guilds?limit=200")
        eligible = [guild["id"] for guild in guilds if not guild_id or guild["id"] == guild_id]
        if len(eligible) != 1:
            raise CheckError("Select exactly one Discord test server for this bot.")
        channels = get(f"/guilds/{eligible[0]}/channels")
    finally:
        connection.close()

    selected = {}
    for name, kind in CHANNEL_TYPES.items():
        ids = [channel["id"] for channel in channels
               if channel["name"] == name and channel["type"] == kind]
        if len(ids) != 1 or not re.fullmatch(r"\d{17,22}", ids[0]):
            raise CheckError(f"The Discord test server needs one {name} channel of the expected type.")
        selected[name] = ids[0]
    return selected if len(guilds) > 1 else {}


def open_clean_session(device, config, phase):
    result = device.adb("shell", "pm", "clear", TEST_PACKAGE, timeout=60)
    if result.strip() != b"Success":
        raise CheckError(f"Android could not clear the app data before {phase}.")
    device.adb("shell", "cmd", "locale", "set-app-locales", TEST_PACKAGE, "--user", "0",
               "--locales", "en-US")
    device.key("KEYCODE_WAKEUP")
    device.adb("shell", "wm", "dismiss-keyguard")

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(60)
        endpoint = f"tcp:{BOOTSTRAP_PORT}"
        device.adb("reverse", endpoint, f"tcp:{listener.getsockname()[1]}")
        try:
            device.adb("shell", "am", "start", "-n", TEST_ACTIVITY)
            peer, _ = listener.accept()
            with peer, peer.makefile("rb") as reply:
                peer.settimeout(150)
                if reply.readline(128) != BOOTSTRAP_HELLO:
                    raise CheckError("The installed APK did not identify as the Discord test build.")
                peer.sendall(json.dumps(config).encode("utf-8") + b"\n")
                status = reply.readline(128).decode("ascii", errors="replace").strip()
                if status != "ready":
                    if not re.fullmatch(r"(configuration|recovery|authentication):\w+", status):
                        status = "missing status"
                    raise CheckError(f"App setup failed before {phase} ({status}).")
        except TimeoutError:
            raise CheckError(f"The Discord test APK did not finish setup before {phase}.") from None
        finally:
            device.adb("reverse", "--remove", endpoint, required=False)

    def files_ui(nodes):
        notification = find(nodes, "Don\u2019t allow", "Don't allow")
        if notification is not None:
            device.press(notification)
            return None
        return find(nodes, "Transfers")

    device.wait(files_ui, f"opening the app after Discord authentication for {phase}", timeout=90)
    print(f"Authenticated with Discord in a clean Android session for {phase}.", flush=True)


def open_folder(device, folder):
    device.tap(folder, timeout=150)
    device.label("Back", timeout=30)


def create_test_folder(device, folder):
    device.tap("Add")
    device.tap("New folder")
    device.press(device.editor())
    device.write(folder)
    device.wait(lambda nodes: next((node for node in nodes
                                    if node.get("class") == "android.widget.EditText"
                                    and node.get("text") == folder), None),
                "entering the test folder name")
    device.tap("Create")
    open_folder(device, folder)


def upload_fixtures(device, run):
    fixtures = {}
    device.adb("shell", "mkdir", "-p", DOWNLOADS)
    with tempfile.TemporaryDirectory(prefix="organessonium-discord-fixtures-") as directory:
        try:
            for index in (1, 2):
                name = f"org-ci-{run}-{index}.txt"
                data = (f"Organessonium real Discord round trip {run}/{index}\n".encode()
                        * (8192 * index))
                path = Path(directory, name)
                path.write_bytes(data)
                fixtures[name] = hashlib.sha256(data).hexdigest()
                remote = f"{DOWNLOADS}/{name}"
                device.adb("push", path, remote, timeout=60)
                device.adb("shell", "am", "broadcast", "-a",
                           "android.intent.action.MEDIA_SCANNER_SCAN_FILE", "-d", f"file://{remote}")
            for index, name in enumerate(fixtures, 1):
                device.tap("Add")
                device.tap("Upload file")
                pick_downloads_file(device, name)
                device.label(name, timeout=150)
                print(f"Upload {index} appeared in the Discord test folder.", flush=True)
        finally:
            for name in fixtures:
                device.adb("shell", "rm", "-f", f"{DOWNLOADS}/{name}")
    return fixtures


def download_fixture(device, name, expected_digest):
    device.label(name, timeout=150)

    def more_for_file(nodes):
        for parent in reversed(nodes):
            descendants = list(parent.iter("node"))
            if find(descendants, name) is None:
                continue
            actions = [node for node in descendants if find((node,), "More options") is not None]
            if len(actions) == 1:
                return actions[0]
        return None

    device.press(device.wait(more_for_file, "opening the file action menu"))
    device.tap("Download")

    deadline = time.monotonic() + 150
    while time.monotonic() < deadline:
        files = device.adb("shell", "find", DOWNLOADS, "-type", "f", "-name", name,
                           required=False).decode().splitlines()
        for path in files:
            if not path.startswith(DOWNLOADS + "/") or not path.endswith("/" + name):
                continue
            digest = device.adb("shell", "sha256sum", shlex.quote(path),
                                required=False).decode().split()
            if digest[:1] == [expected_digest]:
                return
        time.sleep(1)
    raise CheckError("The file exported to Downloads did not match the original SHA-256.")


def round_trip(device, apk, config, run):
    device.adb("install", "--no-incremental", "-r", apk, timeout=120)
    folder = f"Android-CI-{run}"
    open_clean_session(device, config, "upload")
    create_test_folder(device, folder)
    fixtures = upload_fixtures(device, run)
    open_clean_session(device, config, "download")
    open_folder(device, folder)
    for index, (name, checksum) in enumerate(fixtures.items(), 1):
        download_fixture(device, name, checksum)
        print(f"Download {index} matched the original SHA-256 after clearing app data.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", type=Path, required=True)
    args = parser.parse_args()
    try:
        run = os.environ.get("GITHUB_RUN_ID", "")
        attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "")
        if not (run.isdecimal() and attempt.isdecimal()):
            raise CheckError("Supply the run ID and attempt for unique Discord test files.")
        device = Android(os.environ.get("ANDROID_SERIAL", ""))
        round_trip(device, args.apk, configuration(), f"{run}-{attempt}")
    except CheckError as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, http.client.HTTPException, subprocess.SubprocessError) as error:
        print(f"Android Discord regression failed ({type(error).__name__}).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
