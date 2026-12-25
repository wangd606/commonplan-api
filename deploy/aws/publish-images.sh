#!/usr/bin/env bash
# Run intentionally with AWS credentials after applying only the registry root.
set -euo pipefail
if [[ $# -ne 3 && $# -ne 5 ]]; then
  echo "Usage: bash $0 REGION STAGING_NAME NEW_RELEASE_TFVARS [SERVICE CURRENT_TFVARS]" >&2
  exit 2
fi
base="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$base/../.." && pwd)"
region="$1" name="$2" output="$3"
services=(api auth bff rag ingestion gateway)
if [[ $# -eq 5 ]]; then
  [[ "$4" =~ ^(api|auth|bff|rag|ingestion|gateway)$ ]] || exit 2
  services=("$4")
fi
[[ "$region" =~ ^[a-z]{2}-[a-z]+-[0-9]+$ && "$name" =~ ^commonplan-[a-z0-9-]{1,12}[a-z0-9]$ ]]
[[ ! -e "$output" ]] || { echo "Use a new release filename; will not overwrite $output" >&2; exit 2; }
aws_json() { aws --region "$region" --no-cli-pager "$@"; }
account="$(aws_json sts get-caller-identity --query Account --output text)"
[[ "$account" =~ ^[0-9]{12}$ ]]
[[ "$account" == "$(terraform -chdir="$base/registry" output -raw account_id)" ]] || {
  echo "Selected AWS account does not match the registry Terraform state." >&2; exit 2;
}
registry="$account.dkr.ecr.$region.amazonaws.com"
if [[ $# -eq 5 ]]; then
  PYTHONPATH="$base" python3 -c 'import release,sys,pathlib
for name, image in release.manifest(pathlib.Path(sys.argv[1])).items():
    if image.split("@")[0] != f"{sys.argv[2]}/{name}":
        raise SystemExit("Wrong staging registry or service")' "$5" "$registry/$name"
fi
for service in "${services[@]}"; do
  aws_json ecr describe-repositories --repository-names "$name/$service" --query 'repositories[?imageTagMutability==`IMMUTABLE`].repositoryName | [0]' --output text |
    grep -Fx "$name/$service" >/dev/null
done
[[ -z "$(git -C "$root" status --porcelain)" ]] || { echo "Commit the release first." >&2; exit 2; }
tag="$(git -C "$root" rev-parse --short=12 HEAD)-$(date -u +%Y%m%d%H%M%S)"
aws_json ecr get-login-password | docker login --username AWS --password-stdin "$registry"
for service in "${services[@]}"; do
  python3 "$base/release.py" build-image "$service" "$registry/$name/$service:$tag" --push
done
release='images = {'
for service in "${services[@]}"; do
  digest="$(aws_json ecr describe-images --repository-name "$name/$service" --image-ids "imageTag=$tag" \
    --query 'imageDetails[0].imageDigest' --output text)"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
  if [[ $# -eq 5 ]]; then
    PYTHONPATH="$base" python3 -c 'import release,sys,pathlib
images = release.manifest(pathlib.Path(sys.argv[1]))
images[sys.argv[2]] = sys.argv[3]
release.write_manifest(pathlib.Path(sys.argv[4]), images)' "$5" "$service" "$registry/$name/$service@$digest" "$output"
    echo "Published $service; retained other digests in $output."
    exit 0
  fi
  release="$(printf '%s\n  %s = "%s"\n' "$release" "$service" "$registry/$name/$service@$digest")"
done
(set -o noclobber; printf '%s\n}\n' "$release" > "$output")
echo "Published $tag. Digest-pinned release written to $output."
