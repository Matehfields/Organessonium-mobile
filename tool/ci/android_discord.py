"""Exercise encrypted Discord transfers through the installed Android app."""

import argparse
import base64
from contextlib import contextmanager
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
BOOTSTRAP_HELLO = b"organessonium-discord-ci-v3\n"
TEST_PACKAGE = f"{PACKAGE}.discordci"
TEST_ACTIVITY = f"{TEST_PACKAGE}/{PACKAGE}.MainActivity"
DOWNLOADS = "/sdcard/Download"
CHANNEL_TYPES = {"names": 0, "files": 15, "folders": 15, "serial": 0}


def configuration():
    token = os.environ.get("ORGANESSONIUM_CI_BOT_TOKEN", "")
    if not re.fullmatch(r"[A-Za-z0-9_.-]{24,160}", token):
        raise CheckError("Set the Discord test bot credential in the CI environment.")
    guild = os.environ.get("ORGANESSONIUM_CI_GUILD_ID", "")
    library_secret = os.environ.get("ORGANESSONIUM_CI_LIBRARY", "")
    explicit_channels = None
    if library_secret:
        library = json.loads(library_secret)
        if (not isinstance(library, dict) or not isinstance(library.get("guild"), str)
                or not re.fullmatch(r"\d{17,22}", library["guild"])):
            raise CheckError("The isolated test library must identify its Discord server.")
        if guild and library["guild"] != guild:
            raise CheckError("The isolated library and configured server do not match.")
        guild = library["guild"]
        explicit_channels = library.get("channels")
        if (not isinstance(explicit_channels, dict) or set(explicit_channels) != set(CHANNEL_TYPES)
                or not all(isinstance(value, str) and re.fullmatch(r"\d{17,22}", value)
                           for value in explicit_channels.values())
                or len(set(explicit_channels.values())) != len(CHANNEL_TYPES)):
            raise CheckError("The isolated library must specify four distinct Discord channel IDs.")
        recovery = library.get("recovery", "")
        password = library.get("password", "")
    else:
        recovery = os.environ.get("ORGANESSONIUM_CI_RECOVERY", "")
        password = os.environ.get("ORGANESSONIUM_CI_RECOVERY_PASSWORD", "")
    if not isinstance(recovery, str) or not isinstance(password, str):
        raise CheckError("The Discord regression recovery and password must be text.")
    raw = base64.b64decode(recovery, validate=True)
    if (raw[:4], len(raw)) not in {(b"OEK1", 70), (b"OEK2", 85)}:
        raise CheckError("Set the Discord regression recovery key in the CI environment.")
    if raw.startswith(b"OEK2") and not password:
        raise CheckError("Set the password for the protected regression recovery key.")
    return {
        "token": token,
        "recovery": recovery,
        "password": password,
        "channels": select_channels(token, guild, explicit_channels),
    }


def select_channels(token, guild_id, explicit_channels=None):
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
        field, value = ("name", name) if explicit_channels is None else ("id", explicit_channels[name])
        ids = [channel["id"] for channel in channels
               if channel["type"] == kind and channel[field] == value]
        if len(ids) != 1 or not re.fullmatch(r"\d{17,22}", ids[0]):
            raise CheckError(f"The Discord test server needs one {name} channel of the expected type.")
        selected[name] = ids[0]
    return selected


@contextmanager
def open_clean_session(device, config, phase, folder, folder_id=None):
    result = device.adb("shell", "pm", "clear", TEST_PACKAGE, timeout=60)
    if result.strip() != b"Success":
        raise CheckError(f"Android could not clear the app data before {phase}.")
    device.adb("shell", "pm", "grant", TEST_PACKAGE, "android.permission.POST_NOTIFICATIONS")
    device.adb("shell", "cmd", "locale", "set-app-locales", TEST_PACKAGE, "--user", "0",
               "--locales", "en-US")
    device.key("KEYCODE_WAKEUP")
    device.adb("shell", "wm", "dismiss-keyguard")

    def files_ui(nodes):
        notification = find(nodes, "Don\u2019t allow", "Don't allow")
        if notification is not None:
            device.press(notification)
            return None
        return find(nodes, "Back") if find(nodes, folder) is not None else None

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
                request = {**config, "folderName": folder, "folderId": folder_id}
                peer.sendall(json.dumps(request).encode("utf-8") + b"\n")
                status = reply.readline(128).decode("ascii", errors="replace").strip()
                ready = re.fullmatch(r"ready:([A-Za-z0-9_-]{1,64})", status)
                if not ready:
                    if not re.fullmatch(r"(configuration|recovery|authentication|folder_create|folder_read):\w+",
                                        status):
                        status = "missing status"
                    raise CheckError(f"App setup failed for {phase} ({status}).")
                if folder_id is not None and ready[1] != folder_id:
                    raise CheckError("Android opened a different folder after reconnecting.")
                device.wait(files_ui, f"displaying the verified Discord folder for {phase}", timeout=90)
                print(f"Authenticated and opened the verified Discord folder for {phase}.", flush=True)
                yield ready[1], peer, reply
        except TimeoutError:
            raise CheckError(f"The Discord test APK did not finish setup before {phase}.") from None
        finally:
            device.adb("reverse", "--remove", endpoint, required=False)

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
    with open_clean_session(device, config, "upload", folder) as (folder_id, peer, reply):
        fixtures = upload_fixtures(device, run)
        peer.sendall(json.dumps(list(fixtures)).encode("utf-8") + b"\n")
        peer.settimeout(100)
        try:
            status = reply.readline(128).decode("ascii", errors="replace").strip()
        except TimeoutError:
            raise CheckError("Timed out waiting for the remote folder serial to publish both uploads.") from None
        if status != "uploads_verified":
            reason = status if re.fullmatch(r"upload_index:\w+", status) else "missing status"
            raise CheckError(f"Could not verify both uploads in the remote folder serial ({reason}).")
        print("The remote folder serial contains both uploaded files.", flush=True)
    with open_clean_session(device, config, "download", folder, folder_id):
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
