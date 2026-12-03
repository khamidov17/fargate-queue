"""Alembic environment: one connection, serialized by a session-level advisory lock."""

import os

import psycopg
from alembic import context
from sqlalchemy import create_engine, text
from sqlalchemy.pool import NullPool

# Concurrent migrators (several tasks starting together) queue on this lock instead of racing.
MIGRATION_LOCK = 919203


def connect():
    return psycopg.connect(os.getenv("DATABASE_URL", ""))


def run_migrations_online():
    engine = create_engine("postgresql+psycopg://", creator=connect, poolclass=NullPool)
    with engine.connect() as connection:
        connection.execute(text("SELECT pg_advisory_lock(:key)"), {"key": MIGRATION_LOCK})
        connection.commit()
        try:
            context.configure(connection=connection, target_metadata=None)
            with context.begin_transaction():
                context.run_migrations()
        finally:
            connection.execute(text("SELECT pg_advisory_unlock(:key)"), {"key": MIGRATION_LOCK})
            connection.commit()


run_migrations_online()
