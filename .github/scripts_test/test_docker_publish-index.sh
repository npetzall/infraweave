#!/bin/bash
set -euo pipefail

# Tests docker_build-images.sh and docker_publish-index.sh, as ci.yml runs them,
# against a throwaway local registry. Non-interactive, exits 1 if a check fails.
# Needs Docker, buildx and jq; removes its registry and builder afterwards.

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
ROOT=$PWD
WORK=$(mktemp -d)
ID="iw-publish-test-$$"
export GITHUB_OUTPUT="$WORK/output"
cleanup() {
  docker rm -fv "$ID" >/dev/null 2>&1 || true
  docker buildx rm "$ID" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
failed=0
check() { if [[ "$2" == "$3" ]]; then echo "ok:   $1"; else echo "FAIL: $1"; echo "  expected: $3"; echo "  actual:   $2"; failed=1; fi; }
out() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }

docker run -d --name "$ID" -p 127.0.0.1::5000 registry:2 >/dev/null
PORT=$(docker port "$ID" 5000/tcp | head -1 | sed 's/.*://')
IMAGE="localhost:$PORT/test/app"
docker buildx create --name "$ID" --driver docker-container --driver-opt network=host >/dev/null
# The builder reaches the registry on the Docker host, through the same port.
mkdir "$WORK/ctx"
echo hi > "$WORK/ctx/f"
bake_file() { # bake_file <image> <file to copy>
  printf 'variable "REGISTRY" {}\nvariable "PLATFORMS" {}\ntarget "%s-multiarch" {\n  context = "%s"\n  dockerfile-inline = "FROM scratch\\nARG TARGETARCH\\nLABEL arch=$TARGETARCH\\nCOPY %s /f"\n  platforms = split(",", PLATFORMS)\n  tags = ["${REGISTRY}/%s:x"]\n  attest = ["type=provenance,mode=max", "type=sbom"]\n}\ngroup "%s" { targets = ["%s-multiarch"] }\n' \
    "$1" "$WORK/ctx" "$2" "$1" "$1" "$1" > "$WORK/$1.hcl"
}
bake_file broken no-such-file
bake_file app f
# The broken image comes first: the one after it must still be built.
IMAGES=$(jq -nc --arg w "$WORK" '["broken", "app", "arm-only"] | map({label: ., name: ., "bake-file": "\($w)/\(.).hcl", platforms: ["linux/amd64", "linux/arm64"]}) | .[2].platforms = ["linux/arm64"] | .[2]."bake-file" = .[1]."bake-file" | .[2].name = "app"')
docker buildx inspect --bootstrap "$ID" >/dev/null 2>&1
build() { # build <arch> <images> <push> <digests>
  BUILDX_BUILDER=$ID BUILDX_BAKE_ENTITLEMENTS_FS=0 BUILDX_NO_DEFAULT_ATTESTATIONS=1 REGISTRY="localhost:$PORT/test" \
    IMAGES=$2 PLATFORMS="linux/$1" PUSH=$3 DIGESTS_DIR=$4 bash .github/scripts/docker_build-images.sh > "$WORK/log-$1" 2>&1
}
good=$(jq -c '.[1:]' <<< "$IMAGES")
build arm64 "$IMAGES" true "$WORK/all" & arm64=$!
build amd64 "$good" true "$WORK/all" & amd64=$!
status=0; wait "$arm64" || status=$?
check "a broken image fails the job" "$status $(grep -c '^::error::Image .* failed to build' "$WORK/log-arm64")" "1 1"
status=0; wait "$amd64" || { status=$?; cat "$WORK/log-amd64"; }
check "good images succeed" "$status" 0
check "the others are still built, each for its platforms" "$(cd "$WORK/all" && find . -type f | sort | xargs)" \
  "./app/linux-amd64.json ./app/linux-arm64.json ./arm-only/linux-arm64.json"
status=0; build amd64 "$good" false "$WORK/none" || status=$?
check "without push no digests" "$status $([[ -e "$WORK/none" ]] || echo none)" "0 none"
mkdir "$WORK/digests"
cp "$WORK/all/app/"*.json "$WORK/digests/"

publish() { # publish <version> <platforms>
  : > "$GITHUB_OUTPUT"
  status=0
  (cd "$WORK" && DIGESTS_DIR="$WORK/digests" VERSION=$1 PLATFORMS=$2 \
    bash "$ROOT/.github/scripts/docker_publish-index.sh") > "$WORK/log" 2>&1 || status=$?
}
inspect() { docker buildx imagetools inspect "$1" --format '{{json .Manifest}}'; }
tags() { curl -s "http://localhost:$PORT/v2/test/app/tags/list" | jq -c '.tags // [] | sort'; }

check "nothing tagged by the builds" "$(tags)" "[]"
publish 1.0.0 linux/amd64
check "unexpected platform fails" "$status" 1
rm -f "$WORK/spare"; mv "$WORK/digests/linux-amd64.json" "$WORK/spare"
publish 1.0.0 linux/amd64,linux/arm64
check "missing platform fails" "$status" 1
mv "$WORK/spare" "$WORK/digests/linux-amd64.json"
mv "$WORK/digests" "$WORK/digests-off"
publish 1.0.0 linux/amd64,linux/arm64
check "no builds fails" "$status $(cat "$WORK/log")" "1 ::error::Expected builds for linux/amd64,linux/arm64, found none"
mv "$WORK/digests-off" "$WORK/digests"
check "a failed publish tags nothing" "$(tags)" "[]"

publish 1.0.0-dev1+abc linux/amd64,linux/arm64
[[ $status -eq 0 ]] || cat "$WORK/log"
check "publish succeeds" "$status" 0
check "tags" "$(tags)" '["1.0.0-dev1-abc","1.0.0-dev1-abc-amd64","1.0.0-dev1-abc-arm64"]'
index=$(inspect "$IMAGE:1.0.0-dev1-abc")
check "index digest output" "$(out digest)" "$(jq -r .digest <<< "$index")"
check "index has two platforms and two attestations" \
  "$(jq -c '[.manifests[].platform | "\(.os)/\(.architecture)"] | sort' <<< "$index")" \
  '["linux/amd64","linux/arm64","unknown/unknown","unknown/unknown"]'
for arch in amd64 arm64; do
  one=$(inspect "$IMAGE:1.0.0-dev1-abc-$arch")
  check "$arch tag is a plain manifest" "$(jq -r .mediaType <<< "$one")" "application/vnd.oci.image.manifest.v1+json"
  check "$arch tag is the image in the index" "$(jq -r .digest <<< "$one")" \
    "$(jq -r --arg a "$arch" '.manifests[] | select(.platform.architecture == $a) | .digest' <<< "$index")"
done
check "checksums for both platforms" "$(grep -c "  $IMAGE\$" "$WORK/per-arch-digests.txt")" 2

mv "$WORK/digests/linux-amd64.json" "$WORK/spare"
publish 2.0.0 linux/arm64
[[ $status -eq 0 ]] || cat "$WORK/log"
check "single platform (pull request) works" "$status $(inspect "$IMAGE:2.0.0-arm64" | jq -r .mediaType)" "0 application/vnd.oci.image.manifest.v1+json"

exit $failed
