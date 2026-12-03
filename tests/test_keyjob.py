"""The key job script (scripts/litellm-keyjob.sh, the part that runs in the Cloud Run job),
run against a fake LiteLLM and a fake gcloud (Secret Manager in a file).

    uv run --no-project --with pytest pytest tests/test_keyjob.py
"""

import json
import os
import re
import secrets
import subprocess
import sys
import textwrap
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import pytest

SCRIPT = Path(__file__).parent.parent / "scripts" / "litellm-keyjob.sh"
MASTER = "sk-master-test"


def job_script() -> str:
    text = SCRIPT.read_text()
    return re.search(r"<<'JOB' \|\| true\n(.*?)\nJOB\n", text, re.S).group(1)


class FakeLiteLLM:
    """Keys by value; aliases must be unique (as in LiteLLM)."""

    def __init__(self) -> None:
        self.keys: dict[str, dict] = {}
        self.calls: list[str] = []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _send(self, code, body):
                data = json.dumps(body).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                url = urlparse(self.path)
                fake.calls.append(f"GET {url.path}")
                assert self.headers["Authorization"] == f"Bearer {MASTER}"
                key = parse_qs(url.query).get("key", [""])[0]
                if url.path == "/key/info" and key in fake.keys:
                    return self._send(200, {"key": key, "info": fake.keys[key]})
                return self._send(404, {"error": {"message": "key not found"}})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.calls.append(f"POST {self.path}")
                assert self.headers["Authorization"] == f"Bearer {MASTER}"
                if self.path == "/key/generate":
                    if any(k["key_alias"] == body["key_alias"] for k in fake.keys.values()):
                        msg = f"Key with alias '{body['key_alias']}' already exists."
                        return self._send(400, {"error": {"message": msg, "code": "400"}})
                    key = "sk-" + secrets.token_hex(8)
                    fake.keys[key] = {k: body[k] for k in ("key_alias", "models", "max_budget", "metadata")}
                    return self._send(200, {"key": key})
                if self.path == "/key/update":
                    info = fake.keys[body["key"]]
                    info.update({k: body[k] for k in ("models", "max_budget", "metadata")})
                    return self._send(200, {"key": body["key"], **info})
                if self.path == "/key/delete":
                    gone = [k for k, v in fake.keys.items()
                            if k in body.get("keys", []) or v["key_alias"] in body.get("key_aliases", [])]
                    for k in gone:
                        del fake.keys[k]
                    return self._send(200, {"deleted_keys": gone})
                return self._send(404, {})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"


@pytest.fixture
def world(tmp_path: Path):
    """A fake LiteLLM, a fake gcloud on PATH, and a runner for the job script."""
    litellm = FakeLiteLLM()
    secret_file = tmp_path / "secret"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gcloud = bin_dir / "gcloud"
    gcloud.write_text(textwrap.dedent(f"""\
        #!{sys.executable}
        import sys
        from pathlib import Path
        a, f = sys.argv[1:], Path({str(secret_file)!r})
        if a[0] == "info":
            print({sys.executable!r})
        elif a[:3] == ["secrets", "versions", "access"]:
            sys.exit(0 if f.exists() and not print(f.read_text(), end="") else 1)
        elif a[:3] == ["secrets", "versions", "add"]:
            f.write_text(sys.stdin.read())
        else:
            sys.exit("unexpected gcloud " + " ".join(a))
        """))
    gcloud.chmod(0o755)
    script = tmp_path / "job.sh"
    script.write_text(job_script())

    def run(budget="60", version="1", rotate="1", action="generate"):
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "ACTION": action,
               "KEY_ALIAS": "greeter2-dev", "SECRET": "litellm-key-greeter2-dev", "PROJECT": "p",
               "MODELS": "gemini-3.5-flash-sg", "BUDGET": budget, "KEY_VERSION": version,
               "ROTATE": rotate, "LITELLM_URL": litellm.url, "LITELLM_MASTER_KEY": MASTER}
        return subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)

    yield litellm, secret_file, run
    litellm.server.shutdown()


def test_first_key_is_created_and_stored(world):
    litellm, secret_file, run = world
    result = run(budget="50")
    assert result.returncode == 0, result.stderr
    key = secret_file.read_text()
    assert litellm.keys[key]["max_budget"] == 50
    assert litellm.keys[key]["metadata"]["key_version"] == "1"
    assert "created" in result.stdout and key not in result.stdout  # the key is never printed


def test_budget_change_updates_the_same_key(world):
    litellm, secret_file, run = world
    run(budget="50")
    key = secret_file.read_text()
    result = run(budget="60")
    assert result.returncode == 0, result.stderr
    assert secret_file.read_text() == key  # same key value: the agent needs no restart
    assert list(litellm.keys) == [key]  # no second key
    assert litellm.keys[key]["max_budget"] == 60
    assert "updated in place" in result.stdout


def test_key_from_before_the_fix_counts_as_version_1(world):
    litellm, secret_file, run = world
    run(budget="50")
    key = secret_file.read_text()
    litellm.keys[key]["metadata"] = {"agent": "greeter2-dev", "managed_by": "terraform"}
    assert "updated in place" in run(budget="60").stdout
    assert list(litellm.keys) == [key]


def test_new_key_version_rotates(world):
    litellm, secret_file, run = world
    run(budget="50")
    old = secret_file.read_text()
    result = run(budget="50", version="2")
    assert result.returncode == 0, result.stderr
    new = secret_file.read_text()
    assert new != old
    assert list(litellm.keys) == [new]  # the old key is deleted
    assert litellm.keys[new]["metadata"]["key_version"] == "2"
    assert "deploy the agent again" in result.stdout


def test_orphan_alias_is_deleted_then_a_key_is_made(world):
    litellm, secret_file, run = world
    litellm.keys["sk-orphan"] = {"key_alias": "greeter2-dev", "models": [], "max_budget": 1,
                                 "metadata": {}}
    result = run()
    assert result.returncode == 0, result.stderr
    assert "sk-orphan" not in litellm.keys
    assert list(litellm.keys) == [secret_file.read_text()]


def test_no_rotate_leaves_an_existing_key_alone(world):
    litellm, secret_file, run = world
    run(budget="50")
    calls = len(litellm.calls)
    result = run(budget="99", rotate="0")
    assert "unchanged" in result.stdout
    assert len(litellm.calls) == calls  # LiteLLM not called


def test_a_refused_update_fails_the_job(world):
    litellm, secret_file, run = world
    run(budget="50")
    litellm.keys[secret_file.read_text()]["metadata"] = {"key_version": "1"}
    litellm.server.RequestHandlerClass.do_POST = lambda self: self._send(500, {"error": "down"})
    result = run(budget="60")
    assert result.returncode != 0
    assert "refused" in result.stderr + result.stdout


# ----- revoke (finding F1: a destroyed identity must not leave a valid key) -------------------


def test_revoke_deletes_the_key_in_the_secret(world):
    litellm, secret_file, run = world
    run(budget="50")
    result = run(action="revoke")
    assert result.returncode == 0, result.stderr
    assert litellm.keys == {}
    assert "revoked in LiteLLM: 1" in result.stdout


def test_revoke_without_a_secret_deletes_by_alias(world):
    litellm, secret_file, run = world
    run(budget="50")
    secret_file.unlink()  # the secret was destroyed before (the old greeter case)
    result = run(action="revoke")
    assert result.returncode == 0, result.stderr
    assert litellm.keys == {}


def test_revoke_with_nothing_to_delete_is_fine(world):
    litellm, secret_file, run = world
    result = run(action="revoke")
    assert result.returncode == 0, result.stderr
    assert "no key of greeter2-dev" in result.stdout
