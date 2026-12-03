import copy
import os
import sys
import unittest
from unittest.mock import patch

import release


class ReleaseTests(unittest.TestCase):
    def test_render_preserves_sidecar_and_omits_read_only_fields(self):
        original = {
            "family": "api",
            "revision": 4,
            "cpu": "256",
            "containerDefinitions": [{"name": "api", "image": "old"}, {"name": "telemetry", "image": "keep"}],
        }
        result = release.render(copy.deepcopy(original), "api", "new")
        self.assertNotIn("revision", result)
        self.assertEqual([c["image"] for c in result["containerDefinitions"]], ["new", "keep"])

    def test_failed_second_update_restores_both_services(self):
        env = dict(
            ECS_CLUSTER="cluster",
            API_SERVICE="api",
            WORKER_SERVICE="worker",
            API_CONTAINER="api",
            WORKER_CONTAINER="worker",
            BASE_URL="https://queue.invalid",
            API_TOKEN="test",
        )
        calls = []

        def mock_aws(operation, *args):
            if operation == "describe-task-definition":
                return {"taskDefinition": {"taskDefinitionArn": args[-1]}}
            if operation == "update-service":
                calls.append(args[-1])
                if args[-1] == "worker:1":
                    raise RuntimeError("injected failure")
            return {}

        live = {name: {"taskDefinition": name + ":2"} for name in ("api", "worker")}
        with (
            patch.dict(os.environ, env),
            patch.object(sys, "argv", ["release", "--rollback", "api:1", "worker:1"]),
            patch.object(release, "aws", side_effect=mock_aws),
            patch.object(release, "services", return_value=live),
            patch.object(release, "verify") as verify,
            patch.object(release.smoke, "run") as smoke,
        ):
            with self.assertRaisesRegex(RuntimeError, "injected failure"):
                release.main()
        smoke.assert_called_once_with(check_metrics=False)
        verify.assert_called_once_with("cluster", {"api": "api:2", "worker": "worker:2"})
        self.assertEqual(calls, ["api:1", "worker:1", "api:2", "worker:2"])

    def test_failed_migration_aborts_before_any_service_update(self):
        env = dict(
            ECS_CLUSTER="cluster",
            API_SERVICE="api",
            WORKER_SERVICE="worker",
            API_CONTAINER="api",
            WORKER_CONTAINER="worker",
            BASE_URL="https://queue.invalid",
            API_TOKEN="test",
            MIGRATE_TASK_FAMILY="migrate",
            MIGRATE_SUBNETS="subnet-a,subnet-b",
            MIGRATE_SECURITY_GROUP="sg-1",
        )
        live = {name: {"taskDefinition": name + ":2"} for name in ("api", "worker")}
        task = {
            "family": "x",
            "containerDefinitions": [{"name": c, "image": "old"} for c in ("api", "worker", "migrate")],
        }

        def mock_aws(operation, *args):
            if operation == "describe-task-definition":
                return {"taskDefinition": dict(task, taskDefinitionArn=args[-1])}
            if operation == "register-task-definition":
                return {"taskDefinition": {"taskDefinitionArn": "arn:new:1"}}
            if operation == "run-task":
                return {"tasks": [{"taskArn": "arn:task"}], "failures": []}
            if operation == "describe-tasks":
                return {
                    "tasks": [
                        {
                            "lastStatus": "STOPPED",
                            "stoppedReason": "Essential container exited",
                            "containers": [{"exitCode": 1}],
                        }
                    ]
                }
            return {}

        with (
            patch.dict(os.environ, env),
            patch.object(sys, "argv", ["release", "--image", "repo@sha256:new"]),
            patch.object(release, "aws", side_effect=mock_aws) as cli,
            patch.object(release, "services", return_value=live),
            patch.object(release, "verify"),
        ):
            with self.assertRaisesRegex(RuntimeError, "Migration task failed"):
                release.main()
        self.assertNotIn("update-service", [call.args[0] for call in cli.call_args_list])

    def test_migration_is_skipped_when_not_configured(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(release.migrate("cluster", "image"))

    def test_stable_but_wrong_revision_is_a_failed_release(self):
        live = {
            "api": {"deployments": [{"status": "PRIMARY", "taskDefinition": "previous", "rolloutState": "COMPLETED"}]}
        }
        with patch.object(release, "services", return_value=live):
            with self.assertRaisesRegex(RuntimeError, "rolled back"):
                release.verify("cluster", {"api": "intended"})

    def test_smoke_failure_recovers_original_pair(self):
        env = dict(
            ECS_CLUSTER="cluster",
            API_SERVICE="api",
            WORKER_SERVICE="worker",
            API_CONTAINER="api",
            WORKER_CONTAINER="worker",
            BASE_URL="https://queue.invalid",
            API_TOKEN="test",
        )
        live = {name: {"taskDefinition": name + ":2"} for name in ("api", "worker")}

        def mock_aws(operation, *args):
            if operation == "describe-task-definition":
                return {"taskDefinition": {"taskDefinitionArn": args[-1]}}
            return {}

        with (
            patch.dict(os.environ, env),
            patch.object(sys, "argv", ["release", "--rollback", "api:1", "worker:1"]),
            patch.object(release, "aws", side_effect=mock_aws) as cli,
            patch.object(release, "services", return_value=live),
            patch.object(release, "verify"),
            patch.object(release.smoke, "run", side_effect=[RuntimeError("worker stopped"), None]) as probe,
        ):
            with self.assertRaisesRegex(RuntimeError, "worker stopped"):
                release.main()
        revisions = [call.args[-1] for call in cli.call_args_list if call.args[0] == "update-service"]
        self.assertEqual(revisions, ["api:1", "worker:1", "api:2", "worker:2"])
        self.assertEqual(probe.call_count, 2)
