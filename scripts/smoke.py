"""Submit a job, verify its final report via HTTP, and check emitted metrics."""

import argparse
import json
import os
import time
import urllib.request


def request(path, expected=200, data=None):
    headers = {"Content-Type": "application/json"}
    if token := os.getenv("API_TOKEN"):
        headers["Authorization"] = f"Bearer {token}"
    body = None if data is None else json.dumps(data).encode()
    base = os.getenv("BASE_URL", "http://127.0.0.1:8080").rstrip("/")
    req = urllib.request.Request(base + path, data=body, headers=headers)
    with urllib.request.urlopen(req, timeout=5) as response:
        if response.status != expected:
            raise RuntimeError(f"{path} returned {response.status}, expected {expected}")
        return response.read()


def run(*, check_metrics):
    request("/health/ready")
    text = "Hello queue, hello worker."
    job = json.loads(request("/jobs", 202, {"text": text}))
    path = "/jobs/" + job["id"]
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        report = json.loads(request(path))
        if report["status"] == "completed":
            break
        if report["status"] == "failed":
            raise RuntimeError("Worker marked smoke job failed")
        time.sleep(0.2)
    else:
        raise TimeoutError("Worker did not complete the job in 30 seconds")
    result = report["result"]
    if (result["characters"], result["words"], result["unique_words"]) != (len(text), 4, 3):
        raise ValueError(f"Incorrect word counts: {result}")
    if json.loads(request(path)) != report:
        raise ValueError("Repeated result lookup changed the completed report")
    if check_metrics:
        metrics = request("/metrics")
        for metric in (b"queue_depth ", b"queue_http_requests_total{", b"queue_http_request_duration_seconds_bucket{"):
            if metric not in metrics:
                raise ValueError(f"Missing metric {metric.decode()}")
    print(f"Job {job['id']} completed. Word counts and repeated lookup passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--public", action="store_true", help="Test customer-facing routes through the ALB")
    run(check_metrics=not parser.parse_args().public)
