#!/bin/bash
# Use Python's standard library to parse Xcode's JSON and plists on macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - "$@" <<'PY'
import argparse
import hashlib
import json
import plistlib
import re
import shutil
import ssl
import subprocess
import sys
from pathlib import Path


profiles = {
    "bluetooth": ("Bluetooth.plist", "Bluetooth.entitlements"),
    "wifi": ("Info.plist", "Camera.entitlements"),
    "aware": ("Aware.plist", "Aware.entitlements"),
}
parser = argparse.ArgumentParser(
    prog="scripts/install-iphone.sh",
    description="Sign, install and open Codex Display on a physical iPhone. Xcode may register the phone and create signing assets.",
    allow_abbrev=False,
)
parser.add_argument("--check", action="store_true", help="Check local prerequisites only. No provisioning, build or phone changes.")
parser.add_argument("--install-only", action="store_true", help="Install without bringing the app to the foreground.")
parser.add_argument("--mode", choices=profiles, default="bluetooth", help="Glasses transport. Default is bluetooth for Personal Team.")
parser.add_argument("--device", help="Select a specific iPhone by UDID or CoreDevice ID.")
parser.add_argument("--team", help="Apple development Team ID. Defaults to the only valid local signing team.")
parser.add_argument("--bundle-id", help="Override the project's bundle identifier for this build.")
args = parser.parse_args()
if args.device is not None and not args.device.strip():
    parser.error("Specify an iPhone UDID or CoreDevice ID.")
if args.team is not None and not re.fullmatch(r"[A-Z0-9]{10}", args.team):
    parser.error("Use the 10-character Team ID from your Apple developer account.")
if args.bundle_id is not None and not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", args.bundle_id):
    parser.error("Use a reverse-domain bundle identifier, for example com.example.codexdisplay.")


def query(*command, data=None):
    return subprocess.check_output(command, input=data).decode()


def signing_teams():
    # The suffix of a certificate's display name can be an individual ID.
    # Match valid identities to their public certificates and read the team OU.
    identities = query("security", "find-identity", "-v", "-p", "codesigning")
    valid = set(re.findall(r'([0-9A-F]{40})\s+"APPLE DEVELOPMENT:', identities.upper()))
    if not valid:
        return set()
    certificates = query("security", "find-certificate", "-a", "-c", "Apple Development:", "-p")
    teams = set()
    for pem in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", certificates, re.S):
        fingerprint = hashlib.sha1(ssl.PEM_cert_to_DER_cert(pem)).hexdigest().upper()
        if fingerprint not in valid:
            continue
        subject = query("openssl", "x509", "-noout", "-subject", "-nameopt", "multiline", data=pem.encode())
        match = re.search(r"organizationalUnitName\s*=\s*([A-Z0-9]{10})\b", subject)
        if match:
            teams.add(match.group(1))
    return teams


def status(value):
    # Some Xcode 27 enums use {"enabled": {}} instead of "enabled".
    if isinstance(value, dict):
        value = next(iter(value), None)
    return str(value or "unknown").lower()


def phones():
    raw = query("xcrun", "devicectl", "list", "devices", "--quiet", "--timeout", "15", "--json-output", "-")
    for item in json.loads(raw)["result"]["devices"]:
        props = item.get("properties", {})
        hardware = props.get("hardware") or item.get("hardwareProperties", {})
        family = hardware.get("productFamily") or hardware.get("deviceType")
        fidelity = hardware.get("fidelity") or hardware.get("reality")
        if status(family) != "iphone" or status(fidelity) != "physical":
            continue
        udid = hardware.get("udid")
        if args.device and args.device not in (udid, item.get("identifier")):
            continue
        connection = props.get("connection") or item.get("connectionProperties", {})
        legacy = item.get("deviceProperties", {})
        os_version = props.get("software", {}).get("osVersionNumber", legacy.get("osVersionNumber"))
        if isinstance(os_version, dict):
            os_version = os_version.get("stringValue")
        link = status(connection.get("state") or connection.get("tunnelState"))
        # A plugged-in phone may have no active CoreDevice tunnel yet.
        if link == "disconnected" and status(connection.get("transportType")) in ("wired", "usb"):
            link = "wired"
        yield {
            "udid": udid,
            "version": os_version or "unknown",
            "connection": link,
            "pairing": status(connection.get("pairingState")),
            "developer": status(props.get("state", {}).get("developerModeStatus") or legacy.get("developerModeStatus")),
        }


def preflight():
    issues = []
    info, entitlements = profiles[args.mode]
    print(f"Glasses transport  {args.mode}  ({info}, {entitlements})")
    for name in (info, entitlements):
        if not (Path("ios/Config") / name).is_file():
            issues.append(f"Restore ios/Config/{name} before building.")
    if needs_bootstrap:
        print("First install will run scripts/bootstrap.sh to fetch dependencies and generate the Xcode project.")
        if not shutil.which("xcodegen"):
            issues.append("Install XcodeGen with brew install xcodegen.")
    team = args.team
    try:
        teams = signing_teams()
        if team is None and len(teams) == 1:
            team = teams.pop()
            print("Signing           One valid Apple Development team")
        elif team in teams:
            print("Signing           Selected team has a valid local identity")
        elif team:
            print("Signing           No matching local identity. Xcode must create one for the selected team.")
        elif teams:
            issues.append("Multiple signing teams found. Pass --team with the intended Apple Team ID.")
        else:
            issues.append("Add an Apple account in Xcode Settings and create an Apple Development certificate, or pass --team for automatic signing.")
    except subprocess.CalledProcessError:
        issues.append("Could not read public signing certificates. Check the login keychain and Apple account in Xcode.")

    phone = None
    try:
        choices = list(phones())
        links = ("connected", "available", "wired")
        reachable = [p for p in choices if p["connection"] in links]
        if len(choices) == 1:
            phone = choices[0]
        elif len(reachable) == 1:
            phone = reachable[0]
        elif choices:
            issues.append("More than one iPhone found. Use xcrun devicectl list devices and pass --device with the intended UDID.")
        else:
            issues.append("No matching physical iPhone. Connect it by USB, unlock it and pair it in Xcode.")
    except (subprocess.CalledProcessError, ValueError, KeyError):
        issues.append("Xcode could not list devices. Check xcode-select -p and open Xcode to finish setup.")
    if phone and phone["connection"] == "wired" and phone["pairing"] == "paired" and phone["udid"]:
        # Immediately after the Developer Mode reboot, list devices may report
        # the old value until CoreDevice establishes the first USB tunnel.
        subprocess.run([
            "xcrun", "devicectl", "device", "info", "details", "--device", phone["udid"],
            "--quiet", "--timeout", "20",
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            phone = next(p for p in phones() if p["udid"] == phone["udid"])
        except (StopIteration, subprocess.CalledProcessError, ValueError, KeyError):
            issues.append("Could not refresh the USB connection. Unlock the same iPhone and retry.")
    if phone:
        print(f"iPhone            iOS {phone['version']}, {phone['pairing']}, {phone['connection']}")
        print(f"Developer Mode    {phone['developer']} (last reported by Xcode)")
        if not phone["udid"] or phone["connection"] not in links:
            issues.append("Connect the iPhone by USB, unlock it and keep it connected to this Mac.")
        if phone["pairing"] != "paired":
            issues.append("Complete pairing in Xcode and accept Trust on the iPhone.")
        if phone["developer"] != "enabled":
            issues.append("On the iPhone, open Settings → Privacy & Security → Developer Mode. Turn it on, restart and confirm Enable.")
        version = re.match(r"(\d+)\.(\d+)", phone["version"])
        required = (26, 5) if args.mode == "aware" else (17, 2)
        if version and tuple(map(int, version.groups())) < required:
            issues.append(f"This mode requires iOS {required[0]}.{required[1]} or later.")
    if issues:
        for issue in issues:
            print(f"  • {issue}")
        sys.exit(1)
    return phone["udid"], team


project = Path("ios/CodexDisplay.xcodeproj")
needs_bootstrap = not all(p.exists() for p in (
    project / "project.pbxproj",
    Path("ios/Frameworks/MetaWearablesDAT/Package.swift"),
    Path("ios/Frameworks/WebRTC.xcframework/Info.plist"),
))
for tool in ("xcrun", "xcodebuild", "security", "openssl"):
    if not shutil.which(tool):
        sys.exit(f"Missing {tool}. Run this on a Mac with Xcode installed.")
udid, team = preflight()
if args.check:
    print("Preflight passed. Provisioning and account access are checked only during installation.")
    sys.exit(0)

if needs_bootstrap:
    if subprocess.call(["scripts/bootstrap.sh"]):
        sys.exit("Dependency setup failed. Resolve the errors above and retry.")
info, entitlements = profiles[args.mode]
derived = Path(f"ios/DerivedData/install-{args.mode}").resolve()
build = [
    "xcodebuild", "-quiet", "-project", project, "-scheme", "CodexDisplay", "-configuration", "Debug",
    "-destination", f"platform=iOS,id={udid}", "-derivedDataPath", derived,
    "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
    "CODE_SIGN_STYLE=Automatic", f"DEVELOPMENT_TEAM={team}",
    f"INFOPLIST_FILE=Config/{info}", f"CODE_SIGN_ENTITLEMENTS=Config/{entitlements}",
]
if args.bundle_id:
    build.append(f"PRODUCT_BUNDLE_IDENTIFIER={args.bundle_id}")
print("Building with automatic signing. Xcode may register this iPhone and create signing assets.", flush=True)
if subprocess.call(build + ["build"]):
    sys.exit("Build failed. Check Xcode account access, try a unique --bundle-id if needed, and use --mode bluetooth for Personal Team.")
app = derived / "Build/Products/Debug-iphoneos/CodexDisplay.app"
with (app / "Info.plist").open("rb") as source:
    built = plistlib.load(source)
bundle_id = built["CFBundleIdentifier"]
if built.get("MWDAT", {}).get("TeamID") != team or (args.bundle_id and args.bundle_id != bundle_id):
    sys.exit("The built app's team or bundle ID differs from the requested settings. Installation stopped.")
if subprocess.call([sys.executable, "-B", "scripts/check_ios_bundle.py", "iphoneos", app]):
    sys.exit("Device bundle check failed. Check the Xcode build settings before installing.")
if subprocess.call(["xcrun", "devicectl", "device", "install", "app", "--device", udid, app]):
    sys.exit("Installation failed. Keep the iPhone unlocked and check the signing and pairing messages above.")
if args.install_only:
    print("Codex Display installed. Open the app on the iPhone when ready.")
    sys.exit(0)
if subprocess.call(["xcrun", "devicectl", "device", "process", "launch", "--device", udid, bundle_id]):
    sys.exit("Installed. Unlock the iPhone and open Codex Display manually. If prompted, trust your development profile in Settings → General → VPN & Device Management.")
print("Codex Display launched. Choose a camera on the iPhone when ready.")
PY
