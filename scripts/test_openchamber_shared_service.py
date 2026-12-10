#!/usr/bin/env python3
"""Run shared-service save, repair, and manual sync tests with a disposable OpenCode data store.

Usage: python3 scripts/test_openchamber_shared_service.py /absolute/path/to/opencode
Requires OpenCode 2.x and a running /Applications/OpenChamber.app. Its installed
helper runs a second, isolated copy of the actual desktop HTTP service.
"""
import base64
import contextlib
import http.client
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import urlsplit


@contextlib.contextmanager
def child(command, env, home):
    process = subprocess.Popen(command, env=env, cwd=home, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        yield process
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()


def wait_for(process, probe, description):
    deadline = time.monotonic() + 35
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"{description}: process exited ({process.returncode})")
        try:
            result = probe()
            if result:
                return result
        except (OSError, json.JSONDecodeError, http.client.HTTPException):
            pass
        time.sleep(0.1)
    raise RuntimeError(f"Timed out waiting for {description}")


def request(port, path, headers=None, body=None, *, awaiting_ready=False):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        connection.request("GET" if body is None else "POST", path,
                           None if body is None else json.dumps(body), headers or {})
        response = connection.getresponse()
        if awaiting_ready and response.status == 503:
            return None
        if response.status != 200:
            raise RuntimeError(f"{path}: HTTP {response.status}")
        return json.loads(response.read())
    finally:
        connection.close()


def test(cli, home):
    contents = Path("/Applications/OpenChamber.app/Contents")
    helper = contents / "Frameworks/OpenChamber Helper.app/Contents/MacOS/OpenChamber Helper"
    entry = contents / "Resources/app.asar/dist-bundle/service.mjs"
    desktop = home / "openchamber"
    desktop.mkdir()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        desktop_port = sock.getsockname()[1]
    (desktop / "settings.json").write_text(json.dumps({"useGlobalOpenCodeService": True,
        "desktopLocalPort": desktop_port, "opencodeBinary": str(cli)}))
    env = {"HOME": str(home), "PATH": f"{cli.parent}:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(home),
           "SHELL": "/bin/sh", "OPENCODE_CONFIG_PROJECT_DISABLE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
           "OPENCHAMBER_DATA_DIR": str(desktop),
           **{f"XDG_{key}_HOME": str(home / key.lower()) for key in ("STATE", "CACHE", "CONFIG", "DATA")}}
    # The user's live shared service may already own the default port.
    with child([cli, "serve", "--service", "--port", "0"], env, home) as daemon:
        record = wait_for(daemon, lambda: json.loads((home / "state/opencode/service.json").read_bytes()), "service registration")
        origin = urlsplit(record["url"])
        assert record["pid"] == daemon.pid and origin.hostname == "127.0.0.1"
        auth = base64.b64encode(("opencode:" + record["password"]).encode()).decode()
        headers = {"Authorization": "Basic " + auth, "Content-Type": "application/json"}
        info = wait_for(daemon, lambda: request(origin.port, "/api/info", headers, awaiting_ready=True),
                        "shared service to finish startup")
        assert info["pid"] == daemon.pid and info["version"] == record["version"]
        assert request(origin.port, "/api/credential", headers)["data"] == []
        marker = uuid.uuid4().hex
        request(origin.port, "/api/credential", headers, {"id": "cred_other_" + marker,
            "integrationID": "anthropic", "label": marker, "activate": True,
            "value": {"type": "key", "key": "fixture-only"}})
        claims = {"https://api.openai.com/auth": {"chatgpt_account_id": "workspace", "chatgpt_user_id": "user"},
                  "https://api.openai.com/profile": {"email": "studio@example.com"}, "exp": 4000000000}
        payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
        request(origin.port, "/api/credential", headers, {"id": "cred_" + marker, "integrationID": "openai",
            "label": marker, "activate": True, "value": {"type": "oauth", "methodID": "chatgpt-browser",
            "access": "fixture." + payload + ".sig", "refresh": "fixture-original",
            "expires": 4000000000000, "metadata": {"accountID": "workspace"}}})
        # A short userData path keeps the macOS Unix socket below sun_path's limit.
        profile = home / "ui"
        launch_file = home / "Library/Application Support/dev.openchamber.desktop/server-agent.json"
        launch_file.parent.mkdir(parents=True)
        launch_file.write_text(json.dumps({"settingsPath": str(desktop / "settings.json"),
            "userDataDir": str(profile), "env": {"XDG_STATE_HOME": env["XDG_STATE_HOME"]}}))
        desktop_env = {**env, "ELECTRON_RUN_AS_NODE": "1",
                       "OPENCHAMBER_SERVICE_USER_DATA": str(profile),
                       "OPENCHAMBER_SERVICE_SETTINGS_PATH": str(desktop / "settings.json"),
                       "OPENCHAMBER_SERVICE_RESOURCES_PATH": str(contents / "Resources"),
                       "OPENCHAMBER_SERVICE_DIST_DIR": str(contents / "Resources/web-dist"),
                       "OPENCHAMBER_SERVICE_OPENCODE_CWD": str(home), "OPENCHAMBER_SERVICE_KEEP_RUNNING": "1"}
        with child([helper, entry], desktop_env, home) as server:
            def attached():
                info = request(desktop_port, "/health")
                return (info.get("isOpenCodeReady") and info.get("openCodeAuthSource") == "shared-service"
                        and info.get("openCodePort") == origin.port)
            wait_for(server, attached, "OpenChamber attaching to the disposable shared service")
            test_env = {**os.environ, "TEST_RUNNER_SHARED_SERVICE_FIXTURE": marker,
                        "TEST_RUNNER_SHARED_SERVICE_HOME": str(home)}
            suites = ("OpenCodeSharedServiceTests", "OpenCodeOpenAIAuthServiceTests", "OpenCodeCredentialClientTests",
                      "OpenCodeV2Tests", "AppSignInRepairTests", "AppSignInRepairControllerTests",
                      "OpenChamberSyncPlannerTests", "OpenChamberSyncServiceTests", "OpenChamberSyncControllerTests")
            run = subprocess.run(["xcodebuild", "test", "-project", "CodexPlusBar.xcodeproj", "-scheme", "CodexPlusBar",
                "-destination", "platform=macOS,arch=arm64", "-derivedDataPath", "build/DerivedData/openchamber-discovery",
                "-parallel-testing-enabled", "NO", *["-only-testing:CodexPlusBarTests/" + suite for suite in suites]],
                cwd=Path(__file__).resolve().parents[1], env=test_env, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True, timeout=240)
            for line in run.stdout.splitlines():
                if any(word in line for word in ("Test run with", "recorded an issue", ": error:",
                                                 "Test saveAndRepairOnIsolatedSharedService() passed",
                                                 "Test refusesHelperForAnotherDesktopProfile() passed")):
                    print(line)
            if run.returncode or "Test saveAndRepairOnIsolatedSharedService() passed" not in run.stdout:
                raise RuntimeError("Shared-service integration test did not pass")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="codexbar-shared-", dir=os.environ.get("TMPDIR")) as directory:
        test(Path(sys.argv[1]).resolve(strict=True), Path(directory).resolve())
