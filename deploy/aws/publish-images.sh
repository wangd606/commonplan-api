#!/usr/bin/env bash
# Run intentionally with AWS credentials after applying only the registry root.
set -euo pipefail
if [[ $# -ne 5 ]]; then
  echo "Usage: bash $0 WEB_REPO REGION STAGING_NAME API_HTTPS_URL NEW_RELEASE_TFVARS" >&2
  exit 2
fi
base="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$base/../.." && pwd)"
web="$1" region="$2" name="$3" api_url="$4" output="$5"
[[ "$region" =~ ^[a-z]{2}-[a-z]+-[0-9]+$ && "$name" =~ ^commonplan-[a-z0-9-]{1,12}[a-z0-9]$ ]]
[[ "$api_url" =~ ^https://api\.[a-z0-9.-]+$ ]]
[[ ! -e "$output" ]] || { echo "Use a new release filename; will not overwrite $output" >&2; exit 2; }
aws_json() { aws --region "$region" --no-cli-pager "$@"; }
account="$(aws_json sts get-caller-identity --query Account --output text)"
[[ "$account" =~ ^[0-9]{12}$ ]]
[[ "$account" == "$(terraform -chdir="$base/registry" output -raw account_id)" ]] || {
  echo "Selected AWS account does not match the registry Terraform state." >&2; exit 2;
}
registry="$account.dkr.ecr.$region.amazonaws.com"
for service in api auth web; do
  aws_json ecr describe-repositories --repository-names "$name/$service" +    --query 'repositories[?imageTagMutability==`IMMUTABLE`].repositoryName | [0]' --output text |
    grep -Fx "$name/$service" >/dev/null
done
tag="$(git -C "$root" rev-parse --short=12 HEAD)-$(git -C "$web" rev-parse --short=12 HEAD)-$(date -u +%Y%m%d%H%M%S)"
build_context="$(mktemp -d)"
trap 'rm -f "$build_context/web.tar"; if [[ -d "$build_context/src" ]]; then find "$build_context/src" -depth -delete; fi; rmdir "$build_context"' EXIT
mkdir "$build_context/src"
git -C "$web" archive -o "$build_context/web.tar" HEAD -- package.json pnpm-lock.yaml index.html vite.config.js src
tar -xf "$build_context/web.tar" -C "$build_context/src"
aws_json ecr get-login-password | docker login --username AWS --password-stdin "$registry"
docker buildx build --platform linux/amd64 --provenance=false --target api --push -t "$registry/$name/api:$tag" "$root/backend"
docker buildx build --platform linux/amd64 --provenance=false --push -t "$registry/$name/auth:$tag" "$root/auth_service"
docker buildx build --platform linux/amd64 --provenance=false --push -t "$registry/$name/web:$tag" \
  --build-arg "VITE_API_BASE_URL=$api_url" --build-arg "VITE_AUTH_BASE_URL=$api_url" \
  -f "$base/Dockerfile.web" "$build_context/src"

release='images = {'
for service in api auth web; do
  digest="$(aws_json ecr describe-images --repository-name "$name/$service" --image-ids "imageTag=$tag" \
    --query 'imageDetails[0].imageDigest' --output text)"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
  release="$(printf '%s\n  %s = "%s"\n' "$release" "$service" "$registry/$name/$service@$digest")"
done
(set -o noclobber; printf '%s\n}\n' "$release" > "$output")
echo "Published $tag. Digest-pinned release written to $output."
