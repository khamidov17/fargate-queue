"""Create separate API and worker database roles with only the privileges each needs.

queue_api    SELECT, INSERT      accepts submissions and reads results; cannot change or delete jobs
queue_worker SELECT, UPDATE      claims jobs and writes results; cannot create or delete jobs

Passwords come from API_DB_PASSWORD and WORKER_DB_PASSWORD (injected from Secrets
Manager into the migration task). Without them the roles are created NOLOGIN, which
is what local test databases get. A password present on a later run is re-applied,
so rotating the secret and re-running the migration task rotates the credential.

Revision ID: 0002
Revises: 0001
"""

import os

from alembic import op
from psycopg import sql

revision = "0002"
down_revision = "0001"
branch_labels = None
depends_on = None

ROLES = {
    "queue_api": ("API_DB_PASSWORD", "SELECT, INSERT"),
    "queue_worker": ("WORKER_DB_PASSWORD", "SELECT, UPDATE"),
}


def upgrade():
    bind = op.get_bind()
    raw = bind.connection.driver_connection
    for role, (variable, privileges) in ROLES.items():
        password = os.getenv(variable)
        exists = bind.exec_driver_sql("SELECT 1 FROM pg_roles WHERE rolname = %s", (role,)).first()
        if not exists:
            op.execute(f"CREATE ROLE {role} NOLOGIN")
        if password:
            literal = sql.Literal(password).as_string(raw)
            op.execute(f"ALTER ROLE {role} LOGIN PASSWORD {literal}")
        op.execute(f"GRANT USAGE ON SCHEMA public TO {role}")
        op.execute(f"REVOKE ALL ON jobs FROM {role}")
        op.execute(f"GRANT {privileges} ON jobs TO {role}")


def downgrade():
    for role in ROLES:
        op.execute(f"REVOKE ALL ON jobs FROM {role}")
        op.execute(f"DROP ROLE IF EXISTS {role}")
