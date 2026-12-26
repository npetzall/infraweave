#!/bin/bash
set -euo pipefail

# Tests docker_list-images.sh. Non-interactive, exits 1 if a check fails. Needs jq.

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export GITHUB_OUTPUT="$WORK/output"
failed=0
check() { if [[ "$2" == "$3" ]]; then echo "ok:   $1"; else echo "FAIL: $1"; echo "  expected: $3"; echo "  actual:   $2"; failed=1; fi; }
out() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }
run() { : > "$GITHUB_OUTPUT"; status=0; DOCKER_IMAGES=${1:-} bash .github/scripts/docker_list-images.sh > "$WORK/log" 2>&1 || status=$?; }
fails() { check "$1" "$status $(grep -cF -- "$2" "$WORK/log")" "1 1"; }

run
check "default list" "$status $(out images | jq length)" "0 $(jq length .github/vars/default.docker.json)"
check "every image has a label" "$(out images | jq 'all(.label)')" true
check "every binary, the CLI first" "$(out bins | tr ' ' '\n' | sort | xargs) $(out bins | cut -d' ' -f1)" \
  "$(jq -r '[.[].bin] | unique[]' .github/vars/default.docker.json | sort | xargs) cli"
run '[]'
check "no images still builds the CLI" "$status $(out images) $(out bins)" "0 [] cli"
run '[{"bin":"operator","bake-file":"operator/bake.hcl","platforms":["linux/arm64"]}]'
check "label falls back to bin" "$(out images | jq -r '.[0].label') $(out bins)" "operator cli operator"
run '[{"bin":"operator","platforms":["linux/arm64"]}]'; fails "no bake file" "has no bake-file"
run '[{"bin":"operator","bake-file":"operator/bake.hcl"}]'; fails "no platforms" "has no platforms"
run '[{"bin":"operator","bake-file":"operator/bake.hcl","platforms":["linux/s390x"]}]'; fails "unknown platform" "no job that builds for linux/s390x"
run '[{"bin":"operator","bake-file":"nope.hcl","platforms":["linux/arm64"]}]'; fails "missing bake file" "nope.hcl does not exist"
run '[{"name":"../x","bin":"operator","bake-file":"operator/bake.hcl","platforms":["linux/arm64"]}]'; fails "unsafe name" "use only letters"
run '[{"bin":"cli","bake-file":"cli/bake.hcl","platforms":["linux/arm64"]},{"name":"cli","bin":"x","bake-file":"cli/bake.hcl","platforms":["linux/arm64"]}]'; fails "duplicate name" 'More than one image is called "cli"'
run 'not json'; check "invalid JSON fails" "$([[ $status -ne 0 ]] && echo fails)" fails

exit $failed
