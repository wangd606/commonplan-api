"""Run after each API migration, using the product schema owner."""
import os

import psycopg
from psycopg import sql


with psycopg.connect(os.environ["DATABASE_URL"].replace("postgresql+psycopg://", "postgresql://")) as conn:
    conn.execute("GRANT SELECT, INSERT, UPDATE ON browser_auth_sessions TO commonplan_bff")
    tables = conn.execute("""
        SELECT tablename FROM pg_tables WHERE schemaname = 'public'
        AND (tablename LIKE 'knowledge_%' OR tablename IN (
            'users', 'workspaces', 'workspace_memberships',
            'teams', 'team_memberships', 'issues', 'projects',
            'issue_comments', 'project_updates', 'issue_attachments', 'project_attachments',
            'file_assets', 'embedding_profiles', 'document_pages'
        )) AND tablename <> 'knowledge_index_jobs'
    """).fetchall()
    for (table,) in tables:
        conn.execute(sql.SQL("GRANT SELECT ON {} TO commonplan_rag").format(sql.Identifier(table)))
