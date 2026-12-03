"""Initial jobs schema, matching what the application created at startup before migrations.

Every statement is idempotent so an existing database created by the old startup DDL
adopts this revision without changes.

Revision ID: 0001
Revises:
"""

from alembic import op

revision = "0001"
down_revision = None
branch_labels = None
depends_on = None


def upgrade():
    op.execute("""
        CREATE TABLE IF NOT EXISTS jobs (
            id uuid PRIMARY KEY,
            body text NOT NULL,
            status text NOT NULL DEFAULT 'pending',
            attempts integer NOT NULL DEFAULT 0,
            available_at timestamptz NOT NULL DEFAULT now(),
            created_at timestamptz NOT NULL DEFAULT now(),
            result jsonb,
            traceparent text,
            last_retry_at timestamptz,
            failed_at timestamptz,
            idempotency_key text
        )""")
    for column, kind in (
        ("traceparent", "text"),
        ("last_retry_at", "timestamptz"),
        ("failed_at", "timestamptz"),
        ("idempotency_key", "text"),
    ):
        op.execute(f"ALTER TABLE jobs ADD COLUMN IF NOT EXISTS {column} {kind}")
    op.execute("CREATE INDEX IF NOT EXISTS jobs_retry_time ON jobs(last_retry_at) WHERE last_retry_at IS NOT NULL")
    op.execute("CREATE INDEX IF NOT EXISTS jobs_failure_time ON jobs(failed_at) WHERE failed_at IS NOT NULL")
    op.execute("CREATE INDEX IF NOT EXISTS jobs_pending_age ON jobs(created_at) WHERE status='pending'")
    op.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS jobs_idempotency ON jobs(idempotency_key) WHERE idempotency_key IS NOT NULL"
    )
    op.execute(
        "CREATE INDEX IF NOT EXISTS jobs_available ON jobs(available_at, created_at) "
        "WHERE status IN ('pending', 'running')"
    )


def downgrade():
    op.execute("DROP TABLE IF EXISTS jobs")
