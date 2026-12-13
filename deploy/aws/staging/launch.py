"""Build the DSN from injected Secrets Manager values and exec the app or migration."""

import os
from pathlib import Path
import sys
from urllib.parse import quote


def main():
    username = quote(os.environ["POSTGRES_USER"], safe="")
    password = quote(os.environ.pop("POSTGRES_PASSWORD"), safe="")
    host = os.environ["POSTGRES_HOST"]
    database = os.environ["POSTGRES_DATABASE"]
    os.environ["DATABASE_URL"] = f"postgresql+psycopg://{username}:{password}@{host}:5432/{database}?sslmode=require"
    if "AUTH_PRIVATE_PEM" in os.environ:
        os.umask(0o077)
        Path(os.environ["PRIVATE_KEY_PATH"]).write_text(os.environ.pop("AUTH_PRIVATE_PEM"))
        Path(os.environ["PUBLIC_KEY_PATH"]).write_text(os.environ.pop("AUTH_PUBLIC_PEM"))
    os.execvp(sys.argv[1], sys.argv[1:])


if __name__ == "__main__":
    main()
