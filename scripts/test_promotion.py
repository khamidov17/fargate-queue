"""Exercise immutable promotion, mismatch rejection, and replay with CLI fixtures."""

import hashlib
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class PromotionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bundle = self.root / "bundle"
        (self.bundle / "image").mkdir(parents=True)
        manifest = b'{"schemaVersion":2}'
        (self.bundle / "image/manifest.json").write_bytes(manifest)
        self.digest = "sha256:" + hashlib.sha256(manifest).hexdigest()
        (self.bundle / "digest").write_text(self.digest + "\n")
        self.calls = self.root / "calls"
        self.output = self.root / "output"
        self.env = dict(
            os.environ,
            AWS_REGION="us-east-1",
            ECR_REPOSITORY="prod",
            GITHUB_SHA="abc",
            REMOTE_DIGEST=self.digest,
            CURRENT="None",
            LOG=str(self.calls),
            PATH=str(self.root) + ":" + os.environ["PATH"],
            GITHUB_OUTPUT=str(self.output),
        )
        for name, body in {
            "aws": """case "$2" in
                get-caller-identity) echo 123 ;;
                get-login-password) echo test ;;
                batch-get-image) echo "$CURRENT" ;;
                describe-images) echo "$REMOTE_DIGEST" ;;
                *) exit 2 ;;
            esac""",
            "skopeo": """echo "$*" >> "$LOG"
                if [ "$1" = login ]; then cat >/dev/null; fi""",
        }.items():
            cli = self.root / name
            cli.write_text("#!/bin/sh\n" + body + "\n")
            cli.chmod(0o755)

    def promote(self):
        return subprocess.run(
            [str(Path(__file__).with_name("promote-image.sh")), "import", self.bundle], env=self.env, check=False
        ).returncode

    def test_copy_and_reuse(self):
        self.assertEqual(self.promote(), 0)
        self.assertIn("copy --all --preserve-digests", self.calls.read_text())
        self.assertIn("@" + self.digest, self.output.read_text())
        self.calls.unlink()
        self.env["CURRENT"] = self.digest
        self.assertEqual(self.promote(), 0)
        self.assertNotIn("copy ", self.calls.read_text())

    def test_changed_manifest_fails_before_copy(self):
        (self.bundle / "image/manifest.json").write_bytes(b"changed")
        self.assertNotEqual(self.promote(), 0)
        self.assertNotIn("copy ", self.calls.read_text())
        self.assertFalse(self.output.exists())

    def test_registry_digest_mismatch_fails(self):
        self.env["REMOTE_DIGEST"] = "sha256:" + "f" * 64
        self.assertNotEqual(self.promote(), 0)
        self.assertFalse(self.output.exists())
