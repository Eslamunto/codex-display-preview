"""Check a built Codex Display app before installation or distribution."""
import argparse
from pathlib import Path
import plistlib
import subprocess


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def verify(app, platform):
    settings = plistlib.loads((app / "Info.plist").read_bytes())
    require(settings.get("DTPlatformName") == platform, "Unexpected build platform.")
    require(settings.get("CFBundleDisplayName") == "Codex Display"
            and settings.get("CFBundleExecutable") == "CodexDisplay", "Unexpected app identity.")
    schemes = {s for item in settings.get("CFBundleURLTypes", []) for s in item.get("CFBundleURLSchemes", [])}
    require(schemes == {"codexdisplay", "codexvision"}
            and settings.get("MWDAT", {}).get("AppLinkURLScheme") == "codexdisplay://",
            "Unexpected app link configuration.")
    require(settings.get("MWDAT", {}).get("Analytics", {}).get("OptOut") is True,
            "DAT analytics and crash reporting must be disabled.")
    # Xcode injects the test bundle into the simulator host.
    name = settings["CFBundleExecutable"]
    binaries = [app / name, *app.glob("*.debug.dylib")]
    links = subprocess.check_output(["xcrun", "otool", "-L", *binaries], text=True)
    frameworks = app / "Frameworks"
    for product in ("MWDATCore", "MWDATCamera", "MWDATDisplay", "MWDATInputs", "WebRTC"):
        relative = f"{product}.framework/{product}"
        require((frameworks / relative).is_file() and f"/{relative} " in links,
                f"Missing or unlinked {product}.")

    mock = "MWDATMockDevice"
    clip = "SimulatedGlasses.mp4"
    if platform == "iphoneos":
        require(not any(app.rglob("*.xctest")), "Test bundle in the device app.")
        require(not any(app.rglob(clip)), "Synthetic glasses video in the device app.")
        require(not any(app.rglob(f"{mock}*.framework")), "Mock framework in the device app.")
        require(mock not in links, "Device executable links the mock framework.")
    else:
        require((app / clip).is_file(), "Simulator test video missing.")
        require((frameworks / f"{mock}.framework" / mock).is_file()
                and f"/{mock}.framework/{mock} " in links, "Simulator mock framework missing or unlinked.")
    print(f"Verified {platform} app, build {settings['CFBundleVersion']}, DAT opt-out, frameworks and fixtures.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=("iphoneos", "iphonesimulator"))
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    verify(args.app, args.platform)
