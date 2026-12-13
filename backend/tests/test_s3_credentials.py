import boto3
import pytest

from app.config import settings
from app.infrastructure.object_storage import S3ObjectStorage


@pytest.mark.parametrize("access_key, secret_key", [("", ""), ("test-key", "test-secret")])
def test_s3_clients_support_task_role_and_explicit_credentials(monkeypatch, access_key, secret_key):
    calls = []
    monkeypatch.setattr(boto3, "client", lambda *args, **kwargs: calls.append(kwargs))
    monkeypatch.setattr(settings, "object_storage_access_key", access_key)
    monkeypatch.setattr(settings, "object_storage_secret_key", secret_key)
    S3ObjectStorage()
    assert len(calls) == 2
    for options in calls:
        if access_key:
            assert options["aws_access_key_id"] == access_key
            assert options["aws_secret_access_key"] == secret_key
        else:
            assert "aws_access_key_id" not in options
            assert "aws_secret_access_key" not in options


@pytest.mark.parametrize("access_key, secret_key", [("test-key", ""), ("", "test-secret")])
def test_s3_rejects_partial_explicit_credentials(monkeypatch, access_key, secret_key):
    monkeypatch.setattr(settings, "object_storage_access_key", access_key)
    monkeypatch.setattr(settings, "object_storage_secret_key", secret_key)
    with pytest.raises(ValueError, match="must be supplied together"):
        S3ObjectStorage()
