"""KEY-22: preview, publish one image, prepare an ECS plan, or package Web."""
import argparse
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import urllib.request
import zipfile

import stagingctl

HERE = Path(__file__).resolve().parent
STACK = HERE / "staging"
SERVICES = ("api", "auth", "bff", "rag", "ingestion", "gateway")
ORIGIN = r"https://api\.[a-z0-9-]+(?:\.[a-z0-9-]+)+"


def build_command(service, tag, *, push=False):
    """Use exactly the same Docker target from the local publisher and GitHub Actions."""
    if service not in SERVICES:
        raise ValueError("Unknown service")
    root = HERE.parents[1]
    command = ["docker", "buildx", "build", "--platform", "linux/amd64", "--provenance=false",
               "--push" if push else "--load", "-t", tag]
    if service == "auth":
        return [*command, str(root / "auth_service")]
    if service == "gateway":
        return [*command, "-f", str(HERE / "Dockerfile.gateway"), str(root / "deploy")]
    return [*command, "--target", service, str(root / "backend")]


def manifest(path):
    raw = path.read_text()
    match = re.fullmatch(r"\s*images\s*=\s*\{([^{}]*)\}\s*", raw)
    if not match:
        raise ValueError("Expected the generated images-only release file")
    images = {}
    for line in match[1].splitlines():
        if not line.strip():
            continue
        entry = re.fullmatch(r'\s*(\w+)\s*=\s*"([a-z0-9./_-]+@sha256:[0-9a-f]{64})"\s*', line)
        if not entry or entry[1] in images:
            raise ValueError("Invalid or duplicate image entry")
        images[entry[1]] = entry[2]
    if set(images) != set(SERVICES):
        raise ValueError("Expected all six service digests")
    return images


def write_manifest(path, images):
    with path.open("x") as output:
        print("images = {", file=output)
        for service in SERVICES:
            print(f'  {service} = "{images[service]}"', file=output)
        print("}", file=output)


def release(args):
    current = manifest(args.current)
    candidate = manifest(args.candidate)
    service = args.service
    if current[service] == candidate[service]:
        raise ValueError(f"{service} is already at that digest")
    if current[service].split("@")[0] != candidate[service].split("@")[0]:
        raise ValueError("Refusing to switch ECR repositories")
    current[service] = candidate[service]
    write_manifest(args.output, current)
    print(f"Prepared {args.output} for {service}. All other digests preserved.")


def package(args):
    if not re.fullmatch(ORIGIN, args.origin):
        raise ValueError("Expected https://api.<domain> without a path")
    if args.output.exists():
        raise ValueError("Choose a new ZIP path")
    web = args.checkout.resolve()
    if not (web / "pnpm-lock.yaml").is_file():
        raise ValueError("Use the commonplan-web checkout with its lockfile")
    with tempfile.TemporaryDirectory() as tmp:
        dist = Path(tmp) / "dist"
        env = dict(os.environ, VITE_API_BASE_URL=args.origin, VITE_AUTH_BASE_URL=args.origin)
        subprocess.run(["pnpm", "run", "build", "--outDir", str(dist)], cwd=web, env=env, check=True)
        if not (dist / "index.html").is_file():
            raise ValueError("Missing index.html")
        with zipfile.ZipFile(args.output, "x", zipfile.ZIP_DEFLATED) as archive:
            for file in sorted(dist.rglob("*")):
                if file.is_symlink() or file.name == ".env" or file.name.startswith(".env."):
                    raise ValueError("Unsafe build output")
                if file.is_file():
                    archive.write(file, file.relative_to(dist))
            archive.comment = args.origin.encode()
    print(f"Amplify ZIP: {args.output} ({args.origin})")


def web_publish(path):
    config = stagingctl.checked_stack()
    web = stagingctl.tf_output("amplify")
    with zipfile.ZipFile(path) as archive:
        if archive.comment != stagingctl.tf_output("urls")["api"].encode() or "index.html" not in archive.namelist():
            raise ValueError("ZIP must match the staging API origin and contain index.html at root")
    region = config["region"]
    target = ["--app-id", web["app_id"], "--branch-name", web["branch"]]
    job = stagingctl.aws(region, "amplify", "create-deployment", *target)
    request = urllib.request.Request(job["zipUploadUrl"], data=path.read_bytes(), method="PUT")
    try:
        with urllib.request.urlopen(request, timeout=120):
            pass
    except OSError:
        raise ValueError("Amplify upload failed; no deployment started") from None
    stagingctl.aws(region, "amplify", "start-deployment", *target, "--job-id", job["jobId"])
    print(f"Submitted Amplify job {job['jobId']}; check its status before smoke testing.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    build = commands.add_parser("build-image", help="Build exactly one service; load locally unless --push is supplied")
    build.add_argument("service", choices=SERVICES)
    build.add_argument("tag")
    build.add_argument("--push", action="store_true")
    for action in ("select", "rollback"):
        cmd = commands.add_parser(action, help="Copy only one digest from a candidate or previous release")
        cmd.add_argument("service", choices=SERVICES)
        for key in ("current", "candidate", "output"):
            cmd.add_argument(key, type=Path)
    web = commands.add_parser("web-build")
    web.add_argument("checkout", type=Path)
    web.add_argument("origin")
    web.add_argument("output", type=Path)
    upload = commands.add_parser("web-publish")
    upload.add_argument("archive", type=Path)
    upload.add_argument("--execute", action="store_true")
    plan = commands.add_parser("plan")
    plan.add_argument("release", type=Path)
    plan.add_argument("output", type=Path)
    plan.add_argument("--execute", action="store_true")
    args = parser.parse_args()
    if args.action == "build-image":
        subprocess.run(build_command(args.service, args.tag, push=args.push), check=True)
    elif args.action in ("select", "rollback"):
        release(args)
    elif args.action == "web-build":
        package(args)
    elif args.action == "web-publish":
        if args.execute:
            web_publish(args.archive)
        else:
            print("Preview: upload ZIP to the staging Amplify branch. Add --execute to submit.")
    else:
        manifest(args.release)
        if args.output.exists():
            raise ValueError("Choose a new plan filename")
        command = ["terraform", f"-chdir={STACK}", "plan", "-var-file=staging.tfvars",
                   f"-var-file={args.release.resolve()}", "-var=start_services=true",
                   f"-out={args.output.resolve()}"]
        print(shlex.join(command))
        if args.execute:
            subprocess.run(command, check=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from None
