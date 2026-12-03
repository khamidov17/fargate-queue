"""Apply database migrations: ``python -m app.migrate``.

Runs as a one-off ECS task before a release (and as the ``migrate`` compose service).
Concurrent runs serialize on an advisory lock held by migrations/env.py.
"""

import logging
import os
from pathlib import Path

from alembic import command
from alembic.config import Config

ROOT = Path(__file__).resolve().parents[1]
log = logging.getLogger(__name__)


def upgrade(revision: str = "head") -> None:
    config = Config(str(ROOT / "alembic.ini"))
    config.set_main_option("script_location", str(ROOT / "migrations"))
    command.upgrade(config, revision)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    if not os.getenv("DATABASE_URL") and not os.getenv("PGHOST"):
        raise SystemExit("Set DATABASE_URL or the PG* variables")
    upgrade()
    log.info("Database is at the latest revision")
