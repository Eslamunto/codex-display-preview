#!/usr/bin/env python3
"""Exercise the registered stdio server against Display Preview's synthetic threads."""
import json
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = "app.codexdisplay.preview"


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def check(udid, band):
    config = json.loads(subprocess.check_output(
        ["codex", "mcp", "get", "mockdevice", "--json"], cwd=ROOT))
    transport = config["transport"]
    require(config["enabled"] and transport["type"] == "stdio", "Enable the project MockDevice MCP.")
    with subprocess.Popen([transport["command"], *transport["args"]], cwd=ROOT,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
        def rpc(method, **params):
            request = dict(jsonrpc="2.0", method=method, params=params)
            if method != "notifications/initialized":
                request["id"] = 1
            proc.stdin.write(json.dumps(request) + "\n")
            proc.stdin.flush()
            if "id" in request:
                return json.loads(proc.stdout.readline())["result"]

        def call(name, **args):
            result = rpc("tools/call", name=name, arguments=args)
            require(not result.get("isError"), f"{name} failed. Check DAT, the simulator and the MCP version.")
            return json.loads(result["content"][0]["text"])

        def screen(expected):
            # DAT publishes the tree before the app's send callback finishes.
            # Wait for the same revision twice so a redraw cannot swallow input.
            revision = None
            for _ in range(50):
                data = call("mock_display_content")
                if data.get("decoded") and expected in json.dumps(data.get("tree")):
                    if revision is not None and data["revision"] == revision:
                        return data["tree"]["root"]["content"]["children"]
                    revision = data["revision"]
                else:
                    revision = None
                time.sleep(0.1)
            raise SystemExit("Missing expected sample card: " + expected)

        info = rpc("initialize", protocolVersion="2025-06-18", capabilities={},
                   clientInfo=dict(name="display-check", version="1"))
        require(info["serverInfo"]["name"] == "mockdevice", "Unexpected server.")
        rpc("notifications/initialized")
        tools = {t["name"] for t in rpc("tools/list")["tools"]}
        require({"mock_display_click", "mock_display_content", "mock_input_select"} <= tools,
                "Missing display or input tools.")
        target = call("mock_connect", bundle_id=BUNDLE, udid=udid, timeout_s=3)
        require(target["port"] == 9000 and target["health"]["status"] == "ok", "Wrong preview server.")
        require(len(call("mock_device_state")["pairedDevices"]) == 1, "Expected one simulated pair.")
        children = screen("Mac threads")
        if band:
            for action, expected in [("select", "Pack for Sunday"), ("nav", "Demo project"),
                                     ("select", "Aurora 42"), ("back", "Demo project"), ("back", "Mac threads")]:
                options = {"direction": "down"} if action == "nav" else {}
                call("mock_input_" + action, source="neuralBand", **options)
                screen(expected)
            print("PASS. MCP simulated Neural Band select, down, select, back and back.")
            return
        for button, expected in [("Open", "Pack for Sunday"), ("Next", "Demo project"),
                                 ("Open", "Aurora 42"), ("Back", "Demo project"), ("Prev", "Pack for Sunday"), ("Back", "Mac threads")]:
            controls = {child["title"]: child["identifier"] for group in children
                        if group.get("type") == "buttonGroup" for child in group["children"]}
            require(button in controls, "Choose Preview sample threads in Display Preview settings first.")
            print("Checking lens button " + button + " → " + expected, file=sys.stderr)
            call("mock_display_click", identifier=controls[button])
            children = screen(expected)
        print(f"PASS. Meta MCP {info['serverInfo']['version']}, {len(tools)} tools, one paired mock, "
              "Open → Next → Open → Aurora 42 → Back → Prev → Back.")


if __name__ == "__main__":
    check(sys.argv[1], "--band" in sys.argv)
