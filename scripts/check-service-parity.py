"""Offline check against the resolved local Compose service entrypoints."""
import json
from pathlib import Path
import re
import subprocess


root = Path(__file__).resolve().parents[1]
services = json.loads(subprocess.check_output([
    "docker", "compose", "--env-file", ".env.example", "config", "--format", "json",
], cwd=root))["services"]
ecs = (root / "deploy/aws/staging/ecs.tf").read_text()
for compose, task in {
    "backend": "api", "bff": "bff", "ai-rag": "rag", "auth-service": "auth",
    "ingestion-worker": "ingestion", "model-gateway": "gateway",
}.items():
    spec = re.search(rf"^    {task} = \{{\n      image_key.*?^    \}}", ecs, re.M | re.S)
    assert spec, task
    assert f'image_key = "{task}"' in spec.group(), task
    if task in {"api", "bff", "rag", "ingestion"}:
        assert services[compose]["build"]["target"] == task, (compose, task)
        assert not any(mount["target"] == "/app/app" for mount in services[compose].get("volumes", [])), compose
    command = json.loads(re.search(r"command\s*=.*?(\[.*?\])", spec.group()).group(1))
    local = services[compose]["command"]
    assert [part for part in local if part != "--reload"] == command, (compose, task)
    if compose not in {"bff", "auth-service", "model-gateway"}:
        assert not services[compose].get("ports"), compose
    print(f"{compose} → {task}: image key and entrypoint match")
assert "web" not in re.findall(r'image_key\s*=\s*"([^"]+)"', ecs)
assert "aws_amplify_app" in (root / "deploy/aws/staging/amplify.tf").read_text()
