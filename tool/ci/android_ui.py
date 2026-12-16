"""Check the packaged ABIs and exercise the installed app through Android's UI."""

import argparse
import base64
import hashlib
import hmac
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import struct
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
import zipfile


PACKAGE = "com.matehfields.organessonium"
BOT_SECRET = "ORGANESSONIUM_CI_BOT_TOKEN"
GUILD_SECRET = "ORGANESSONIUM_CI_GUILD_ID"
RECOVERY_SECRET = "ORGANESSONIUM_CI_RECOVERY"
RECOVERY_PASSWORD = "ORGANESSONIUM_CI_RECOVERY_PASSWORD"
SETUP_PROMPT = "Configure the Discord connection to get started"
APK_ABIS = {
    "armeabi-v7a": (1, 40),
    "arm64-v8a": (2, 183),
    "x86_64": (2, 62),
}


class CheckError(Exception):
    pass


def verify_apk(path):
    libraries = {abi: set() for abi in APK_ABIS}
    with zipfile.ZipFile(path) as apk:
        for name in apk.namelist():
            parts = name.split("/")
            if len(parts) != 3 or parts[0] != "lib" or not name.endswith(".so"):
                continue
            _, abi, library = parts
            if abi not in libraries:
                raise CheckError(f"Unexpected APK architecture: {abi}")
            with apk.open(name) as binary:
                header = binary.read(20)
            if len(header) < 20 or header[:4] != b"\x7fELF" or header[5] != 1:
                raise CheckError(f"Invalid native library: {name}")
            elf_class, machine = APK_ABIS[abi]
            if header[4] != elf_class or struct.unpack_from("<H", header, 18)[0] != machine:
                raise CheckError(f"Native library built for another architecture: {name}")
            libraries[abi].add(library)
    required = set.union(*libraries.values()) | {"libapp.so", "libflutter.so"}
    for abi, names in libraries.items():
        missing = required - names
        if missing:
            raise CheckError(f"{abi} is missing native libraries: {', '.join(sorted(missing))}")
        print(f"{abi}: verified {len(names)} native libraries")


def labels(node):
    for attribute in ("text", "content-desc"):
        yield from (word.strip() for word in node.get(attribute, "").splitlines())


def rect(node):
    return tuple(map(int, re.findall(r"\d+", node.get("bounds", ""))))


def find(nodes, *names, within=None):
    expected = {name.casefold() for name in names}
    for node in nodes:
        if not any(label.casefold() in expected for label in labels(node)):
            continue
        x1, y1, x2, y2 = rect(node)
        if x1 >= x2 or y1 >= y2:
            continue
        if within and not (within[0] <= x1 < x2 <= within[2] and
                           within[1] <= y1 < y2 <= within[3]):
            continue
        return node
    return None


class Android:
    def __init__(self, serial):
        if not re.fullmatch(r"emulator-\d+", serial):
            raise CheckError("Use a disposable Android emulator and set ANDROID_SERIAL.")
        self.serial = serial
        self.env = {key: value for key, value in os.environ.items()
                    if key not in (BOT_SECRET, GUILD_SECRET, RECOVERY_SECRET, RECOVERY_PASSWORD)}

    def adb(self, *arguments, stdin=None, timeout=30, required=True):
        operation = arguments[0]
        if operation == "shell" and len(arguments) > 1:
            command = "stdin" if stdin is not None else str(arguments[1]).split(" ", 1)[0]
            operation = f"shell {command}"
        try:
            result = subprocess.run(
                ["adb", "-s", self.serial, *map(str, arguments)],
                env=self.env, input=stdin, capture_output=True, timeout=timeout,
            )
        except subprocess.TimeoutExpired:
            if not required:
                return b""
            raise CheckError(f"ADB timed out during {operation}.") from None
        if result.returncode and required:
            raise CheckError(f"ADB failed during {operation}.")
        return result.stdout if result.returncode == 0 else b""

    def nodes(self):
        raw = self.adb(
            "shell", "umask 077; ui=/data/local/tmp/org-ci-ui.xml; "
            "trap 'rm -f \"$ui\"' EXIT; "
            "rm -f \"$ui\" && uiautomator dump \"$ui\" >/dev/null && cat \"$ui\"",
            timeout=15, required=False,
        )
        try:
            return list(ET.fromstring(raw).iter("node"))
        except ET.ParseError:
            return []

    def wait(self, probe, stage, timeout=45):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = probe(self.nodes())
            if result is not None:
                return result
            time.sleep(0.4)
        raise CheckError(f"Android UI timed out during {stage}.")

    def label(self, *names, timeout=45):
        return self.wait(lambda nodes: find(nodes, *names), names[0], timeout)

    def press(self, node):
        x1, y1, x2, y2 = rect(node)
        self.adb("shell", "input", "tap", (x1 + x2) // 2, (y1 + y2) // 2)

    def tap(self, *names, timeout=45):
        self.press(self.label(*names, timeout=timeout))

    def key(self, key):
        self.adb("shell", "input", "keyevent", key)

    def write(self, value):
        # Credentials cross adb's stdin and stay out of commands and test logs.
        command = "input text " + shlex.quote(value.replace(" ", "%s")) + "\nexit\n"
        self.adb("shell", "-T", "sh", stdin=command.encode())

    def editor(self, *, native=False):
        return self.wait(
            lambda nodes: next(
                (node for node in nodes
                 if node.get("class") == "android.widget.EditText"
                 and (not native or node.get("password") == "true")),
                None,
            ),
            "text field",
        )

    def show_setup(self):
        self.key("KEYCODE_WAKEUP")
        self.adb("shell", "wm", "dismiss-keyguard")
        self.adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
        self.label(SETUP_PROMPT, timeout=90)

    def scroll_up_content(self):
        output = self.adb("shell", "wm", "size").decode()
        width, height = map(int, re.findall(r"(\d+)x(\d+)", output)[-1])
        self.adb("shell", "input", "swipe", width // 2, height * 4 // 5,
                 width // 2, height * 2 // 5, 450)

    def seek(self, name):
        for _ in range(5):
            node = find(self.nodes(), name)
            if node is not None:
                return node
            self.scroll_up_content()
        raise CheckError(f"Could not reach the {name} control.")

    def fill_channel_id(self, field, identifier):
        self.seek(field)

        def entry(nodes):
            label = find(nodes, field)
            if label is None:
                return None
            below = rect(label)[1]
            editors = [node for node in nodes if node.get("class") == "android.widget.EditText"
                       and rect(node)[1] >= below and rect(node)[1] < rect(node)[3]]
            return min(editors, key=lambda node: rect(node)[1], default=None)

        self.press(self.wait(entry, field))
        self.write(identifier)
        self.adb("shell", "input", "keyevent", "KEYCODE_BACK")

    def fill_bot_token(self, token):
        # Set and read the native editor in one instrumentation session.
        # The credential crosses stdin and is never part of an ADB argument.
        credential = "/data/local/tmp/org-ci-token-" + secrets.token_hex(8)
        self.tap("Show token")
        try:
            self.press(self.editor())
            self.adb("shell", "-T", f"umask 077; cat > {credential}", stdin=token.encode("ascii"))
            result = self.adb(
                "shell", "am", "instrument", "--user", "current", "-w", "-r",
                "-e", "input_path", credential,
                "com.matehfields.organessonium.ciinput/.TokenInput",
            ).decode()
            status = re.search(r"^INSTRUMENTATION_RESULT: token_input=([a-z_]+)\r?$",
                               result, re.MULTILINE)
            if status is None or status[1] != "verified":
                raise CheckError("Android could not set the exact bot credential (" +
                                 (status[1] if status else "instrumentation failed") + ").")
        finally:
            self.adb("shell", "rm", "-f", credential, required=False)
            self.key("KEYCODE_BACK")
            self.tap("Hide token")

    def connect(self, token, channels, recovery, password):
        self.show_setup()
        self.fill_bot_token(token)
        if channels:
            self.tap("Enter IDs manually")
            for label, channel in channels.items():
                self.fill_channel_id(label, channel)
        self.press(self.seek("Next"))
        self.label("Security")
        import_recovery(self, recovery, password)
        self.tap("Connect")
        deadline = time.monotonic() + 160
        while time.monotonic() < deadline:
            nodes = self.nodes()
            if find(nodes, "Transfers") is not None:
                return
            if find(nodes, "Invalid or expired token.") is not None:
                raise CheckError("The Android setup rejected the bot token.")
            if find(nodes, "No custom key is available.") is not None:
                raise CheckError("The Android setup could not load the imported recovery key.")
            if find(nodes, "I could not find the names, files, folders and serial channels.") is not None:
                raise CheckError("Android setup could not discover the four Discord storage channels.")
            notification = find(nodes, "Don\u2019t allow", "Don't allow")
            if notification is not None:
                self.press(notification)
            time.sleep(0.4)
        raise CheckError("The app did not open Files with the selected Discord channels.")


def smoke(device, apk):
    if device.adb("shell", "pm", "path", PACKAGE, required=False).strip():
        raise CheckError("The UI smoke check requires a fresh emulator without Organessonium.")
    device.adb("install", "--no-incremental", apk, timeout=120)
    device.adb("shell", "svc", "power", "stayon", "true")
    device.adb("shell", "settings", "put", "secure", "show_ime_with_hard_keyboard", "1")
    device.adb("shell", "cmd", "locale", "set-app-locales", PACKAGE, "--user", "0",
               "--locales", "en-US")
    device.show_setup()
    device.tap("Next")
    device.label("Required field")
    device.tap("Show token")
    device.press(device.editor())
    device.write("org-ci-editor")
    device.wait(lambda nodes: next((n for n in nodes if n.get("text") == "org-ci-editor"
                                    and n.get("class") == "android.widget.EditText"), None),
                "native editor input")
    device.key("KEYCODE_BACK")
    device.tap("Enter IDs manually")
    for index, field in enumerate(("Channel ID", "Forum ID", "Folders forum ID", "Serial channel ID")):
        device.fill_channel_id(field, str(100000000000000000 + index))
    device.press(device.seek("Next"))
    device.label("Security")
    if find(device.nodes(), "Standard") is not None:
        raise CheckError("The public APK exposes legacy Standard protection.")
    master = secrets.token_bytes(32)
    header = b"OEK1" + bytes((1, 32)) + master
    import_recovery(device, header + hmac.digest(master, header, "sha256"), "")
    device.tap("Back")
    device.seek("Next")
    device.adb("shell", "am", "force-stop", PACKAGE)
    device.show_setup()
    device.editor(native=True)
    print("Release UI: startup, native token and channel editors, custom key import and cold restart passed.")


def pick_downloads_file(device, name):
    def find_file(nodes):
        item = find(nodes, name)
        if item is not None:
            return item

        location = find(nodes, "Downloads", "Download")
        if location is None:
            location = find(nodes, "Show roots", "Show navigation drawer")
        if location is not None:
            device.press(location)
        return None

    device.press(device.wait(find_file, "the recovery file in Android Downloads"))


def import_recovery(device, recovery, password):
    if (recovery[:4], len(recovery)) not in {(b"OEK1", 70), (b"OEK2", 85)}:
        raise CheckError("The regression recovery has an unsupported format.")
    if recovery.startswith(b"OEK2") and not re.fullmatch(r"[A-Za-z0-9_.-]{8,256}", password):
        raise CheckError("Set the protected recovery password for the regression.")

    name = "organessonium-ci.organessonium-key"
    remote = "/sdcard/Download/" + name
    device.adb("shell", "mkdir", "-p", "/sdcard/Download")
    with tempfile.TemporaryDirectory(prefix="organessonium-ci-key-") as directory:
        keyfile = Path(directory, name)
        keyfile.write_bytes(recovery)
        try:
            device.adb("push", keyfile, remote)
            device.tap("Import key")
            pick_downloads_file(device, name)
            device.label("Cancel")
            if recovery.startswith(b"OEK2"):
                device.press(device.editor())
                device.write(password)
                device.key("KEYCODE_BACK")
            confirm = device.wait(
                lambda nodes: next((node for node in nodes
                                    if node.get("clickable") == "true"
                                    and node.get("enabled") == "true"
                                    and "Import key" in tuple(labels(node))), None),
                "recovery confirmation",
            )
            device.press(confirm)
            device.wait(
                lambda nodes: find(nodes, "Connect") if find(nodes, "Cancel") is None else None,
                "custom key installation",
            )
        finally:
            device.adb("shell", "rm", "-f", remote, required=False)


def discord_channels(token, guild_id):
    if not re.fullmatch(r"[A-Za-z0-9_.-]{24,160}", token):
        raise CheckError("Missing or invalid GitHub environment secret for the bot.")
    if guild_id and not re.fullmatch(r"\d{17,22}", guild_id):
        raise CheckError("The configured Discord server ID is invalid.")

    connection = http.client.HTTPSConnection("discord.com", timeout=20)

    def get(path):
        connection.request("GET", "/api/v10" + path, headers={
            "Authorization": "Bot " + token,
            "User-Agent": "DiscordBot (https://github.com/Matehfields/Organessonium-Mobile, Android CI)",
        })
        response = connection.getresponse()
        body = response.read()
        if response.status != 200:
            raise CheckError(f"Discord rejected the read-only setup check (HTTP {response.status}).")
        return json.loads(body)

    try:
        guilds = get("/users/@me/guilds?limit=200")
        eligible = [guild["id"] for guild in guilds if not guild_id or guild["id"] == guild_id]
        if len(eligible) != 1:
            raise CheckError("Set the Discord server secret if the bot belongs to multiple servers.")
        channels = get(f"/guilds/{eligible[0]}/channels")
    finally:
        connection.close()

    selected = {}
    specs = (
        ("names", 0, "Channel ID"),
        ("files", 15, "Forum ID"),
        ("folders", 15, "Folders forum ID"),
        ("serial", 0, "Serial channel ID"),
    )
    for name, kind, label in specs:
        matches = [c["id"] for c in channels if c["name"] == name and c["type"] == kind]
        if len(matches) != 1 or not re.fullmatch(r"\d{17,22}", matches[0]):
            raise CheckError(f"The selected server needs one {name} channel of the expected type.")
        selected[label] = matches[0]
    # The preflight above verifies the exact channels before Android discovers
    # them in a single server. Multiple servers still require explicit IDs.
    return selected if len(guilds) > 1 else None


def file_card(device, name):
    return device.wait(
        lambda nodes: next((n for n in nodes if name in tuple(labels(n))), None),
        "the file in the server folder", timeout=150,
    )


def pick_upload(device, name):
    device.tap("Add")
    device.tap("Upload file")
    pick_downloads_file(device, name)
    file_card(device, name)


def download(device, name, expected_digest):
    card = file_card(device, name)
    menu = device.wait(
        lambda nodes: find(nodes, "More options", within=rect(card)),
        "the file action menu",
    )
    device.press(menu)
    device.tap("Download")
    deadline = time.monotonic() + 150
    while time.monotonic() < deadline:
        files = device.adb("shell", f"find /sdcard/Download -type f -name {shlex.quote(name)}",
                           required=False).decode().splitlines()
        for path in files:
            if not path.startswith("/sdcard/Download/") or not path.endswith("/" + name):
                continue
            result = device.adb("shell", f"sha256sum {shlex.quote(path)}", required=False)
            if result.decode().split()[:1] == [expected_digest]:
                return
        time.sleep(1)
    raise CheckError("The exported download did not match the uploaded SHA-256.")


def install_token_editor(device):
    source = Path(__file__).resolve().parent / "android_token"
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ["ANDROID_SDK_ROOT"])
    tools = sdk / "build-tools" / "36.0.0"
    android = sdk / "platforms" / "android-36" / "android.jar"
    java = Path(os.environ["JAVA_HOME"]) / "bin"
    aapt = tools / ("aapt.exe" if os.name == "nt" else "aapt")

    def run(*args):
        subprocess.run(args, env=device.env, check=True, timeout=60)

    with tempfile.TemporaryDirectory(prefix="organessonium-ci-token-editor-") as directory:
        work = Path(directory)
        run(java / "javac", "--release", "8", "-classpath", android, "-d", work,
            source / "TokenInput.java")
        run(java / "java", "-cp", tools / "lib/d8.jar", "com.android.tools.r8.D8",
            "--lib", android, "--min-api", "24", "--output", work,
            work / "com/matehfields/organessonium/ciinput/TokenInput.class")
        unsigned = work / "unsigned.apk"
        run(aapt, "package", "-M", source / "AndroidManifest.xml", "-I", android, "-F", unsigned)
        with zipfile.ZipFile(unsigned, "a", compression=zipfile.ZIP_DEFLATED) as apk:
            apk.write(work / "classes.dex", "classes.dex")
        keystore = work / "disposable.jks"
        # This key signs only the temporary test helper.
        run(java / "keytool", "-genkeypair", "-keystore", keystore, "-storepass", "changeit",
            "-alias", "ci-input", "-keyalg", "RSA", "-keysize", "2048", "-validity", "1",
            "-dname", "CN=Organessonium CI Input")
        signed = work / "token-editor.apk"
        run(java / "java", "-jar", tools / "lib/apksigner.jar", "sign",
            "--ks", keystore, "--ks-pass", "pass:changeit", "--out", signed, unsigned)
        device.adb("install", "--user", "current", "--no-incremental", signed, timeout=120)


def discord_round_trip(device):
    token = os.environ.get(BOT_SECRET, "")
    channels = discord_channels(token, os.environ.get(GUILD_SECRET, ""))
    recovery = base64.b64decode(os.environ.get(RECOVERY_SECRET, ""), validate=True)
    if not recovery:
        raise CheckError("Set the custom recovery secret for the Discord regression.")
    password = os.environ.get(RECOVERY_PASSWORD, "")
    run_id = os.environ.get("GITHUB_RUN_ID", "")
    attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "")
    if not (run_id.isdecimal() and attempt.isdecimal()):
        raise CheckError("The real Discord check needs a GitHub Actions run ID.")

    folder = f"Android-CI-{run_id}-{attempt}"
    install_token_editor(device)
    device.connect(token, channels, recovery, password)
    print("Connected on the release app using the selected Discord channels.")
    device.tap("Add")
    device.tap("New folder")
    device.press(device.editor())
    device.write(folder)
    device.tap("Create")
    device.tap(folder, timeout=150)
    device.adb("shell", "mkdir", "-p", "/sdcard/Download")

    fixtures = {}
    with tempfile.TemporaryDirectory(prefix="organessonium-fixtures-") as directory:
        for index in (1, 2):
            name = f"org-ci-{run_id}-{attempt}-{index}.txt"
            content = (f"Organessonium Android CI round trip {run_id}/{attempt}/{index}\n"
                       .encode() * (16384 * index))
            local = Path(directory, name)
            local.write_bytes(content)
            fixtures[name] = hashlib.sha256(content).hexdigest()
            device.adb("push", local, "/sdcard/Download/" + name, timeout=60)
            device.adb("shell", "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                       "-d", "file:///sdcard/Download/" + name)
        for name in fixtures:
            pick_upload(device, name)
        for name in fixtures:
            device.adb("shell", "rm", "/sdcard/Download/" + name)
    print("Two real Discord uploads appeared in their destination folder.")

    # Signing out clears the upload cache. The next login must find the files remotely.
    device.key("KEYCODE_BACK")
    device.tap("Menu")
    device.tap("Sign out")
    dialog = device.wait(
        lambda nodes: next((n for n in nodes if "Sign out" in tuple(labels(n))
                            and n.get("clickable") == "true"), None),
        "sign-out confirmation",
    )
    device.press(dialog)
    deadline = time.monotonic() + 30
    while device.adb("shell", "pidof", PACKAGE, required=False).strip():
        if time.monotonic() >= deadline:
            raise CheckError("The app did not clear its data after sign-out.")
        time.sleep(0.5)

    device.connect(token, channels, recovery, password)
    device.tap(folder, timeout=150)
    for name, checksum in fixtures.items():
        download(device, name, checksum)
    print("Two real downloads matched SHA-256 after reconnection without the upload cache.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("check", choices=("abi", "smoke", "discord"))
    parser.add_argument("--apk", type=Path)
    options = parser.parse_args()
    try:
        if options.check in ("abi", "smoke") and options.apk is None:
            raise CheckError("Pass --apk with the release APK path.")
        if options.check == "abi":
            verify_apk(options.apk)
        else:
            device = Android(os.environ.get("ANDROID_SERIAL", ""))
            if options.check == "smoke":
                smoke(device, options.apk)
            else:
                discord_round_trip(device)
    except CheckError as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, RuntimeError, http.client.HTTPException,
            zipfile.BadZipFile, subprocess.SubprocessError) as error:
        print(f"Android CI failed ({type(error).__name__}).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
