"""Check the packaged ABIs and exercise the installed app through Android's UI."""

import argparse
import hmac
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
                    if not key.startswith("ORGANESSONIUM_CI_")}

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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("check", choices=("abi", "smoke"))
    parser.add_argument("--apk", type=Path, required=True)
    options = parser.parse_args()
    try:
        if options.check == "abi":
            verify_apk(options.apk)
        else:
            smoke(Android(os.environ.get("ANDROID_SERIAL", "")), options.apk)
    except CheckError as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, RuntimeError,
            zipfile.BadZipFile, subprocess.SubprocessError) as error:
        print(f"Android CI failed ({type(error).__name__}).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
