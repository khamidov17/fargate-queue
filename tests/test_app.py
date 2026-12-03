import unittest

from pydantic import ValidationError

from app.api import JobRequest
from app.common import analyze


class AnalysisTests(unittest.TestCase):
    def test_unicode_and_casefold(self):
        result = analyze("Duke, DUKE! 世界")
        self.assertEqual(result["words"], 3)
        self.assertEqual(result["unique_words"], 2)
        self.assertEqual(result["top_words"][0], {"word": "duke", "count": 2})

    def test_input_bounds(self):
        for value in ["", "    ", "x" * 16385, "x\x00y", 123]:
            with self.subTest(value=str(value)[:20]), self.assertRaises(ValidationError):
                JobRequest(text=value)

    def test_extra_fields(self):
        with self.assertRaises(ValidationError):
            JobRequest(text="OK", status="completed")

    def test_top_ten(self):
        result = analyze(" ".join(str(n) for n in range(15)))
        self.assertEqual(len(result["top_words"]), 10)
        self.assertEqual(result["unique_words"], 15)


class ResponseTests(unittest.IsolatedAsyncioTestCase):
    async def test_validation_error_does_not_echo_invalid_unicode(self):
        from fastapi.exceptions import RequestValidationError

        from app.api import invalid_request

        response = await invalid_request(
            None,
            RequestValidationError(
                [
                    {
                        "type": "string_unicode",
                        "loc": ["body", "text"],
                        "msg": "Invalid string",
                        "input": "\ud800",
                    }
                ]
            ),
        )
        self.assertEqual(response.status_code, 422)
        self.assertIn(b"Invalid string", response.body)

    async def test_database_error_fails_readiness(self):
        from unittest.mock import MagicMock, patch

        from fastapi import HTTPException
        from psycopg import OperationalError

        from app.api import app, ready

        pool = MagicMock()
        pool.connection.side_effect = OperationalError("database offline")
        with patch.object(app.state, "pool", pool, create=True), self.assertRaises(HTTPException) as failure:
            await ready()
        self.assertEqual(failure.exception.status_code, 503)
