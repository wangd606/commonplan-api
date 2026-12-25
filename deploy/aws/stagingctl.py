"""Operate only the disposable ECS stack described by the local Terraform state."""

import argparse
import getpass
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import urllib.error
import urllib.request


STACK = Path(__file__).resolve().parent / "staging"


def tf_output(name):
    return json.loads(subprocess.check_output(
        ["terraform", f"-chdir={STACK}", "output", "-json", name], text=True,
    ))


def aws(region, *args):
    completed = subprocess.run(
        ["aws", "--region", region, "--no-cli-pager", "--output", "json", *args],
        check=True, stdout=subprocess.PIPE, text=True,
    )
    return json.loads(completed.stdout) if completed.stdout.strip() else None


def seed(config, google):
    ids = tf_output("secret_arns")
    region = config["region"]
    values = {}
    for name, arn in ids.items():
        metadata = aws(region, "secretsmanager", "describe-secret", "--secret-id", arn)
        if any("AWSCURRENT" in stages for stages in metadata.get("VersionIdsToStages", {}).values()):
            existing = aws(region, "secretsmanager", "get-secret-value", "--secret-id", arn)
            values[name] = json.loads(existing["SecretString"])
    if len(values) == len(ids):
        if google and not values["auth"].get("google_client_id"):
            raise SystemExit("Secrets already seeded without Google. For this disposable test, reseed in a fresh stack.")
        print("Staging secrets already seeded; no credentials were changed.")
        return
    shared = next((v["internal_client_secret"] for v in values.values() if "internal_client_secret" in v), secrets.token_hex(32))
    retrieval = next((v["retrieval_secret"] for v in values.values() if "retrieval_secret" in v), secrets.token_hex(32))
    with tempfile.TemporaryDirectory(prefix="commonplan-staging-") as tmp:
        work = Path(tmp)
        if "api" not in values:
            values["api"] = {
                "database_password": secrets.token_hex(24),
                "retrieval_secret": retrieval,
            }
            put_secret(region, ids["api"], values["api"], work)
        if "bff" not in values:
            put_secret(region, ids["bff"], {
                "database_password": secrets.token_hex(24),
                "internal_client_secret": shared,
                "bff_encryption_secret": secrets.token_hex(32),
            }, work)
        if "rag" not in values:
            put_secret(region, ids["rag"], {
                "database_password": secrets.token_hex(24),
                "retrieval_secret": retrieval,
                "gateway_key": "sk-" + secrets.token_hex(32),
                "tei_key": getpass.getpass("External TEI API key (blank if not using ingestion): ").strip(),
            }, work)
        if "auth" not in values:
            google_id = getpass.getpass("Staging Google client ID: ").strip() if google else ""
            google_secret = getpass.getpass("Staging Google client secret: ").strip() if google else ""
            if google and not (google_id and google_secret):
                raise SystemExit("Both staging Google credentials are required for --google.")
            private = work / "private.pem"
            subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt",
                            "rsa_keygen_bits:2048", "-out", str(private)], check=True, stderr=subprocess.DEVNULL)
            public = subprocess.check_output(["openssl", "pkey", "-in", str(private), "-pubout"], text=True)
            values["auth"] = {
                "database_password": secrets.token_hex(24),
                "internal_client_secret": shared,
                "session_secret": secrets.token_hex(32),
                "private_pem": private.read_text(),
                "public_pem": public,
                "google_client_id": google_id,
                "google_client_secret": google_secret,
            }
            put_secret(region, ids["auth"], values["auth"], work)
    print("Staging secrets seeded. No values were printed or written to Terraform state.")


def put_secret(region, arn, value, work):
    payload = work / "secret.json"  # inside a private temporary directory
    payload.write_text(json.dumps(value))
    aws(region, "secretsmanager", "put-secret-value", "--secret-id", arn, "--secret-string", f"file://{payload}")


def setup(config, mode):
    region, cluster = config["region"], config["cluster"]
    names = ("api-migrate", "auth-migrate", "grants")
    if mode == "initialize":
        names = ("bootstrap", *names)
    if any(name not in config["tasks"] for name in names):
        raise SystemExit("No setup task definitions. Apply with release.tfvars before running setup.")
    for name in names:
        security_group = config["groups"]["auth" if name == "auth-migrate" else "api"]
        network = {"awsvpcConfiguration": {
            "subnets": config["subnets"], "securityGroups": [security_group], "assignPublicIp": "DISABLED",
        }}
        launched = aws(region, "ecs", "run-task", "--cluster", cluster, "--launch-type", "FARGATE",
                       "--platform-version", "1.4.0", "--task-definition", config["tasks"][name],
                       "--network-configuration", json.dumps(network))
        if launched.get("failures") or not launched.get("tasks"):
            raise SystemExit(f"{name} did not start: {launched.get('failures')}")
        task = launched["tasks"][0]["taskArn"]
        print(f"Waiting for {name}: {task}", flush=True)
        aws(region, "ecs", "wait", "tasks-stopped", "--cluster", cluster, "--tasks", task)
        observed = aws(region, "ecs", "describe-tasks", "--cluster", cluster, "--tasks", task)
        if observed.get("failures") or not observed.get("tasks"):
            raise SystemExit(f"Could not verify {name}; do not start services.")
        container = next((c for c in observed["tasks"][0]["containers"] if c["name"] == name), {})
        if container.get("exitCode") != 0:
            raise SystemExit(f"{name} failed: {observed['tasks'][0].get('stoppedReason')}. See {config['log_group']}.")
        print(f"{name}: exit 0")


def smoke(config):
    region, cluster = config["region"], config["cluster"]
    if set(config["services"]) not in ({"api", "auth", "bff", "rag"}, {"api", "auth", "bff", "rag", "ingestion", "gateway"}):
        raise SystemExit("Apply the release and start services before smoke testing.")
    details = aws(region, "ecs", "describe-services", "--cluster", cluster, "--services", *config["services"].values())
    services = {item["serviceName"]: item for item in details["services"]}
    for name, service_name in config["services"].items():
        service = services.get(service_name, {})
        deployments = service.get("deployments", [])
        if (service.get("taskDefinition") != config["tasks"][name] or service.get("runningCount") != 1
                or service.get("desiredCount") != 1 or len(deployments) != 1
                or deployments[0].get("rolloutState") != "COMPLETED"):
            raise SystemExit(f"{name}: expected revision is not fully running (including after automatic rollback).")
        print(f"{name}: expected ECS revision running")
    urls = tf_output("urls")

    def check(url, expected, method="GET", body=None):
        request = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"} if body else {},
                                         method=method)
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                status = response.status
        except urllib.error.HTTPError as exc:
            status = exc.code
        if status != expected:
            raise SystemExit(f"{url}: expected HTTP {expected}, got {status}")
        print(f"{url}: HTTP {status}")

    check(urls["web"] + "/", 200)
    check(urls["api"] + "/health", 200)
    check(urls["api"] + "/auth/google/status", 200)
    check(urls["api"] + "/users/me", 401)
    check(urls["auth"] + "/internal/auth/login", 404, "POST", b"{}")


def checked_stack():
    config = tf_output("ecs")
    account = aws(config["region"], "sts", "get-caller-identity")["Account"]
    if account != config["account_id"]:
        raise SystemExit("Selected AWS account does not match the temporary staging Terraform state.")
    return config


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["seed", "initialize", "migrate", "smoke"])
    parser.add_argument("--google", action="store_true", help="Prompt for a dedicated Google OAuth client when seeding.")
    args = parser.parse_args()
    if args.google and args.action != "seed":
        parser.error("--google is only valid for seed")
    config = checked_stack()
    if args.action == "seed":
        seed(config, args.google)
    elif args.action in ("initialize", "migrate"):
        setup(config, args.action)
    else:
        smoke(config)


if __name__ == "__main__":
    main()
