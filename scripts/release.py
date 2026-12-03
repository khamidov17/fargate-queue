"""Roll both ECS services forward or restore an exact, operator-selected revision pair."""

import argparse
import json
import os
import subprocess
import sys
import time

import smoke


def aws(*args):
    result = subprocess.run(
        ["aws", "--output", "json", "--no-cli-pager", "ecs", *args],
        check=True,
        capture_output=False,
        stdout=subprocess.PIPE,
        text=True,
    )
    return json.loads(result.stdout)


def services(cluster, names):
    response = aws("describe-services", "--cluster", cluster, "--services", *names)
    live = {item["serviceName"]: item for item in response["services"]}
    if response["failures"] or set(live) != set(names):
        raise RuntimeError("Could not resolve both ECS services")
    return live


def verify(cluster, revisions):
    deadline = time.monotonic() + 900
    while time.monotonic() < deadline:
        live = services(cluster, list(revisions))
        complete = True
        for name, arn in revisions.items():
            svc = live[name]
            primary = next(d for d in svc["deployments"] if d["status"] == "PRIMARY")
            if primary["taskDefinition"] != arn or primary.get("rolloutState") == "FAILED":
                raise RuntimeError(f"{name} rejected or rolled back {arn}")
            complete &= (
                len(svc["deployments"]) == 1
                and svc["desiredCount"] > 0
                and svc["runningCount"] == svc["desiredCount"]
                and primary.get("rolloutState") == "COMPLETED"
            )
        if complete:
            return
        time.sleep(10)
    raise RuntimeError("Timed out waiting for healthy service revisions")


def render(task, container, image):
    # Only registration inputs may be replayed from DescribeTaskDefinition.
    fields = (
        "family",
        "taskRoleArn",
        "executionRoleArn",
        "networkMode",
        "containerDefinitions",
        "volumes",
        "placementConstraints",
        "requiresCompatibilities",
        "cpu",
        "memory",
        "pidMode",
        "ipcMode",
        "proxyConfiguration",
        "inferenceAccelerators",
        "ephemeralStorage",
        "runtimePlatform",
        "enableFaultInjection",
    )
    body = {k: task[k] for k in fields if k in task}
    matches = [c for c in body["containerDefinitions"] if c["name"] == container]
    if len(matches) != 1:
        raise ValueError(f"Expected exactly one container named {container}")
    matches[0]["image"] = image
    return body


def migrate(cluster, image):
    """Run the one-off migration task to completion; raise if it does not exit 0.

    Migrations must stay backward compatible with the previous release (expand, then contract),
    because a rollback restores old services without undoing the schema.
    """
    family = os.environ.get("MIGRATE_TASK_FAMILY")
    if not family:
        return None
    task = aws("describe-task-definition", "--task-definition", family)["taskDefinition"]
    arn = task["taskDefinitionArn"]
    if image:
        arn = aws("register-task-definition", "--cli-input-json", json.dumps(render(task, "migrate", image)))[
            "taskDefinition"
        ]["taskDefinitionArn"]
    network = {
        "awsvpcConfiguration": {
            "subnets": os.environ["MIGRATE_SUBNETS"].split(","),
            "securityGroups": [os.environ["MIGRATE_SECURITY_GROUP"]],
            "assignPublicIp": "DISABLED",
        }
    }
    run = aws(
        "run-task",
        "--cluster",
        cluster,
        "--launch-type",
        "FARGATE",
        "--task-definition",
        arn,
        "--network-configuration",
        json.dumps(network),
    )
    if run.get("failures") or not run.get("tasks"):
        raise RuntimeError(f"Could not start the migration task: {run.get('failures')}")
    task_arn = run["tasks"][0]["taskArn"]
    deadline = time.monotonic() + 900
    while time.monotonic() < deadline:
        described = aws("describe-tasks", "--cluster", cluster, "--tasks", task_arn)["tasks"][0]
        if described["lastStatus"] == "STOPPED":
            codes = [c.get("exitCode") for c in described["containers"]]
            if codes != [0]:
                raise RuntimeError(f"Migration task failed: {described.get('stoppedReason')} exit codes {codes}")
            print("Migration task completed", flush=True)
            return task_arn
        time.sleep(10)
    raise RuntimeError("Timed out waiting for the migration task")


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--image")
    mode.add_argument("--rollback", nargs=2, metavar=("API_REVISION", "WORKER_REVISION"))
    args = parser.parse_args()
    env = os.environ
    if not env.get("BASE_URL", "").startswith("https://") or not env.get("API_TOKEN"):
        raise ValueError("Set the environment HTTPS BASE_URL and API_TOKEN before releasing")
    cluster = env["ECS_CLUSTER"]
    names = [env["API_SERVICE"], env["WORKER_SERVICE"]]
    containers = [env["API_CONTAINER"], env["WORKER_CONTAINER"]]
    if names[0] == names[1]:
        raise ValueError("Expected distinct service names")
    live = services(cluster, names)
    old = {name: live[name]["taskDefinition"] for name in names}
    print("Previous revisions for rollback:", json.dumps(old), flush=True)
    if "GITHUB_STEP_SUMMARY" in env:
        with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write("### Previous ECS revisions\n\n")
            for name, arn in old.items():
                summary.write(f"- {name}: `{arn}`\n")
    if not args.rollback:
        verify(cluster, old)
    targets = {}
    for i, name in enumerate(names):
        if args.rollback:
            arn = aws("describe-task-definition", "--task-definition", args.rollback[i])["taskDefinition"][
                "taskDefinitionArn"
            ]
            if arn.rsplit(":", 1)[0] != old[name].rsplit(":", 1)[0]:
                raise ValueError(f"Rollback revision has wrong account, region or family for {name}")
        else:
            task = aws("describe-task-definition", "--task-definition", old[name])["taskDefinition"]
            body = render(task, containers[i], args.image)
            arn = aws("register-task-definition", "--cli-input-json", json.dumps(body))["taskDefinition"][
                "taskDefinitionArn"
            ]
        targets[name] = arn

    if args.image:
        # The schema changes first; a failure here aborts before any service is touched.
        migrate(cluster, args.image)

    def rollout(revisions):
        for service, revision in revisions.items():
            # No --desired-count: Application Auto Scaling owns the running count.
            aws("update-service", "--cluster", cluster, "--service", service, "--task-definition", revision)
        verify(cluster, revisions)
        smoke.run(check_metrics=False)

    try:
        rollout(targets)
    except Exception:
        print("Release failed. Restoring the previous pair.", file=sys.stderr, flush=True)
        rollout(old)
        raise
    print("Verified healthy revisions:", json.dumps(targets))


if __name__ == "__main__":
    main()
