#!/usr/bin/env python3
"""Install Meta's standard-library MCP in this trusted checkout only."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

REVISION = "0b53e63aa8f2d45127d1887e8a425dd5236e3bf5"
BASE = f"https://raw.githubusercontent.com/meta/meta-wearables-dat-ios/{REVISION}"
FILES = {
    "LICENSE": "80f43d18e6cddc805fe86e70fd1e24fec505cf74616bdcbd04ab9f02d76d53ea",
    "mockdevice_client.py": "e4d4c4350798af98f1101fd6e9e1ae97dc755dbf9d275207d530f7975556fe74",
    "mockdevice_mcp_server.py": "be574f66bc2368e3fa76d5f210ea0ae61fc6a46cb57acf7052257149b9ccca65",
    "mockdevice_routes.json": "6083836c5cbdee147109dac835664d3482b8395cdf63300a8f990dd988c21646",
    "target_resolver.py": "43b1cee33550756260bb9748e2ed109969aa51cdaf0d755490dd422386ba604c",
}
ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT / ".private" / f"mockdevice-{REVISION}"
CONFIG = ROOT / ".codex" / "config.toml"


def verify(path):
    if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest() != FILES[path.name]:
        raise SystemExit(f"Unexpected Meta file: {path.name}. Installation stopped.")


def install():
    if sys.version_info < (3, 8):
        raise SystemExit("Use Python 3.8 or newer.")
    if not DEST.exists():
        DEST.parent.mkdir(mode=0o700, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=DEST.parent) as folder:
            for name in FILES:
                source = "LICENSE" if name == "LICENSE" else f"plugins/mwdat-ios/mcp/mockdevice/{name}"
                path = Path(folder) / name
                subprocess.run(["curl", "-fsS", "--max-time", "30", "--retry", "2",
                                f"{BASE}/{source}", "-o", str(path)], check=True)
                verify(path)
            Path(folder).rename(DEST)
    for name in FILES:
        verify(DEST / name)
    args = ["-E", "-s", "-B", str(DEST / "mockdevice_mcp_server.py"), "--platform", "ios"]
    block = ("[mcp_servers.mockdevice]\n"
             f"command = {json.dumps(sys.executable)}\nargs = {json.dumps(args)}\n")
    CONFIG.parent.mkdir(mode=0o700, exist_ok=True)
    if CONFIG.is_symlink():
        raise SystemExit("Refusing to modify a symlinked Codex config.")
    old = CONFIG.read_text() if CONFIG.exists() else ""
    if block not in old:
        if "mockdevice" in old:
            raise SystemExit("Existing mockdevice configuration differs. Review it before replacing it.")
        with CONFIG.open("a") as config:
            config.write(("\n" if old else "") + block)
    print("Verified Meta MockDevice 1.2.0 and configured the project MCP. Open a fresh Codex thread.")


if __name__ == "__main__":
    install()
