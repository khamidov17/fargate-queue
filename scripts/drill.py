"""Start a disposable native stack, kill a real lease owner, then interrupt Redis."""

import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from contextlib import ExitStack
from pathlib import Path

import psycopg
from redis import Redis

ROOT = Path(__file__).resolve().parents[1]


def eventually(probe, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = probe()
            if value:
                return value
        except (OSError, psycopg.OperationalError, ConnectionError):
            pass
        time.sleep(0.1)
    raise TimeoutError(f"Timed out in {probe.__name__} after {timeout}s")


def allocate_ports(count):
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for sock in sockets:
            sock.bind(("127.0.0.1", 0))
        return [sock.getsockname()[1] for sock in sockets]


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def drill(directory, stack):
    pg_port, redis_port, api_port = allocate_ports(3)
    db_url = f"postgresql://drill@127.0.0.1:{pg_port}/postgres"
    cache = Redis(host="127.0.0.1", port=redis_port)
    env = dict(
        os.environ,
        DATABASE_URL=db_url,
        REDIS_URL=f"redis://127.0.0.1:{redis_port}",
        RESULT_CACHE_ENABLED="true",
        API_TOKEN="local-drill",
        S3_BUCKET="",
        OTEL_EXPORTER_OTLP_ENDPOINT="",
        OTEL_EXPORTER_OTLP_TRACES_ENDPOINT="",
    )
    base = f"http://127.0.0.1:{api_port}"

    def start(name, args):
        log = stack.enter_context((directory / (name + ".log")).open("wb"))
        proc = subprocess.Popen(args, cwd=ROOT, env=env, stdout=log, stderr=log)
        stack.callback(stop, proc)
        return proc

    def request(path, data=None):
        body = json.dumps(data).encode() if data is not None else None
        req = urllib.request.Request(
            base + path, data=body, headers={"Content-Type": "application/json", "Authorization": "Bearer local-drill"}
        )
        with urllib.request.urlopen(req, timeout=5) as res:
            return json.load(res)

    bindir = (
        Path(os.environ["PG_BINDIR"])
        if "PG_BINDIR" in os.environ
        else Path(subprocess.check_output(["pg_config", "--bindir"], text=True).strip())
    )
    init = [
        str(bindir / "initdb"),
        "-D",
        str(directory / "pg"),
        "-U",
        "drill",
        "--auth=trust",
        "--no-locale",
        "-E",
        "UTF8",
    ]
    if "PG_SHAREDIR" in os.environ:
        init.extend(["-L", os.environ["PG_SHAREDIR"]])
    subprocess.run(init, stdout=subprocess.DEVNULL, check=True)
    start(
        "postgres",
        [
            str(bindir / "postgres"),
            "-D",
            str(directory / "pg"),
            "-p",
            str(pg_port),
            "-h",
            "127.0.0.1",
            "-c",
            "unix_socket_directories=",
        ],
    )
    redis_args = [
        shutil.which("redis-server") or "redis-server",
        "--port",
        str(redis_port),
        "--bind",
        "127.0.0.1",
        "--dir",
        str(directory),
        "--save",
        "",
        "--appendonly",
        "no",
    ]
    redis = start("redis", redis_args)
    conn = stack.enter_context(eventually(lambda: psycopg.connect(db_url, autocommit=True)))
    subprocess.run([sys.executable, "-m", "app.migrate"], cwd=ROOT, env=env, check=True)
    start("api", [sys.executable, "-m", "uvicorn", "app.api:app", "--host", "127.0.0.1", "--port", str(api_port)])
    eventually(lambda: request("/health/ready"))
    # Hold the first real completion transaction open after the lease has been committed.
    conn.execute("""
        CREATE TABLE drill_completions (job_id uuid);
        CREATE FUNCTION drill_gate() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF NEW.status = 'completed' AND OLD.status <> 'completed' THEN
            PERFORM pg_advisory_xact_lock(814502);
            INSERT INTO drill_completions VALUES (NEW.id);
          END IF;
          RETURN NEW;
        END $$;
        CREATE TRIGGER drill_gate BEFORE UPDATE ON jobs FOR EACH ROW EXECUTE FUNCTION drill_gate();
        SELECT pg_advisory_lock(814502)
    """)
    job = request("/jobs", {"text": "read twice read"})["id"]
    worker_args = [sys.executable, "-m", "app.worker"]
    owner = start("worker-original", worker_args)
    eventually(
        lambda: conn.execute(
            "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE wait_event='advisory' AND query LIKE 'UPDATE jobs SET result=%')"
        ).fetchone()[0]
    )
    assert conn.execute("SELECT status, attempts FROM jobs WHERE id=%s", (job,)).fetchone() == ("running", 1)
    started = time.monotonic()
    owner.kill()
    owner.wait()
    conn.execute("SELECT pg_advisory_unlock(814502)")
    start("worker-replacement", worker_args)
    print(
        f"First worker killed after its committed claim for {job}; waiting for the real 120-second lease.", flush=True
    )

    def recovered():
        row = conn.execute("SELECT status, attempts FROM jobs WHERE id=%s", (job,)).fetchone()
        return row == ("completed", 2)

    eventually(recovered, timeout=160)
    elapsed = round(time.monotonic() - started, 2)

    def completions():
        return conn.execute("SELECT count(*) FROM drill_completions WHERE job_id=%s", (job,)).fetchone()[0]

    assert completions() == 1
    result = request("/jobs/" + job)
    assert result["status"] == "completed" and result["result"]["words"] == 3
    key = f"jobs:v1:{job}"
    assert json.loads(cache.get(key)) == result
    stop(redis)
    assert redis.poll() is not None
    assert request("/jobs/" + job) == result
    start("redis-replacement", redis_args)
    eventually(lambda: tcp_ready(redis_port))
    assert cache.get(key) is None
    assert request("/jobs/" + job) == result
    assert json.loads(cache.get(key)) == result
    assert completions() == 1
    print(
        json.dumps(
            {
                "job_id": job,
                "recovery_seconds": elapsed,
                "attempts": 2,
                "committed_completions": 1,
                "redis_down_read": "passed",
                "empty_cache_repopulated": True,
            },
            indent=2,
        )
    )


def tcp_ready(port):
    with socket.create_connection(("127.0.0.1", port), timeout=1):
        return True


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Run without Python optimization so drill assertions execute")
    with tempfile.TemporaryDirectory(prefix="queue-drill-") as tmp, ExitStack() as stack:
        try:
            drill(Path(tmp), stack)
        except Exception:
            for log in sorted(Path(tmp).glob("*.log")):
                print(f"{log.name}: {log.read_text(errors='replace')[-3000:]}", file=sys.stderr)
            raise
