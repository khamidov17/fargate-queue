import unittest
from contextlib import asynccontextmanager
from unittest.mock import MagicMock

from app.publisher import metric_data, publish_once


class FakeConnection:
    async def execute(self, query):
        class Cursor:
            async def fetchone(self):
                return (42, 17.5, 0, 0)

        return Cursor()


class FakePool:
    @asynccontextmanager
    async def connection(self):
        yield FakeConnection()


class PublisherTests(unittest.IsolatedAsyncioTestCase):
    def test_metric_shape(self):
        data = metric_data("staging", 5, 2)
        self.assertEqual([d["MetricName"] for d in data], ["QueueDepth", "OldestPendingAgeSeconds"])
        self.assertEqual(data[0]["Dimensions"], [{"Name": "Environment", "Value": "staging"}])

    async def test_publishes_snapshot_to_namespace(self):
        client = MagicMock()
        await publish_once(FakePool(), client, "FargateQueue", "staging")
        kwargs = client.put_metric_data.call_args.kwargs
        self.assertEqual(kwargs["Namespace"], "FargateQueue")
        self.assertEqual(kwargs["MetricData"][0]["Value"], 42.0)
        self.assertEqual(kwargs["MetricData"][1]["Value"], 17.5)


if __name__ == "__main__":
    unittest.main()
