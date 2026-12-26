"""Create the two disposable databases and their separate owner roles."""

import os

import psycopg
from psycopg import sql


def main():
    settings = {
        "host": os.environ["POSTGRES_HOST"],
        "user": "commonplan_admin",
        "password": os.environ["MASTER_PASSWORD"],
        "sslmode": "require",
        "autocommit": True,
    }
    databases = [
        ("commonplan_api", "commonplan_api", os.environ["API_DATABASE_PASSWORD"]),
        ("commonplan_auth", "commonplan_auth", os.environ["AUTH_DATABASE_PASSWORD"]),
    ]
    with psycopg.connect(dbname="postgres", **settings) as conn:
        for database, owner, password in databases:
            if not conn.execute("SELECT 1 FROM pg_roles WHERE rolname=%s", (owner,)).fetchone():
                conn.execute(sql.SQL("CREATE ROLE {} LOGIN PASSWORD {}").format(sql.Identifier(owner), sql.Literal(password)))
            # RDS admin needs membership to set the database owner, not vice versa.
            conn.execute(sql.SQL("GRANT {} TO commonplan_admin").format(sql.Identifier(owner)))
            if not conn.execute("SELECT 1 FROM pg_database WHERE datname=%s", (database,)).fetchone():
                conn.execute(sql.SQL("CREATE DATABASE {} OWNER {}").format(sql.Identifier(database), sql.Identifier(owner)))
            conn.execute(sql.SQL("REVOKE CONNECT ON DATABASE {} FROM PUBLIC").format(sql.Identifier(database)))
    with psycopg.connect(dbname="commonplan_api", **settings) as conn:
        for role in ("bff", "rag"):
            user = f"commonplan_{role}"
            if not conn.execute("SELECT 1 FROM pg_roles WHERE rolname=%s", (user,)).fetchone():
                conn.execute(sql.SQL("CREATE ROLE {} LOGIN PASSWORD {}").format(
                    sql.Identifier(user), sql.Literal(os.environ[role.upper() + "_DATABASE_PASSWORD"])
                ))
            conn.execute(sql.SQL("GRANT CONNECT ON DATABASE commonplan_api TO {}").format(sql.Identifier(user)))
            conn.execute(sql.SQL("GRANT USAGE ON SCHEMA public TO {}").format(sql.Identifier(user)))
        conn.execute("CREATE EXTENSION IF NOT EXISTS vector")
        conn.execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")
        conn.execute("CREATE EXTENSION IF NOT EXISTS pgcrypto")
    print("Staging roles, databases and extensions ready")


if __name__ == "__main__":
    main()
