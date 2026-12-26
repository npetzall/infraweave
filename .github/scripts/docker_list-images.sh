#!/bin/bash
set -euo pipefail

# Lists the Docker images to build, and the binaries they need.
#
# Input: DOCKER_IMAGES (optional), else .github/vars/default.docker.json
# Outputs:
#   images  JSON array, each image with a label (its name, else its bin), which
#           names its job and its digests
#   bins    the binaries to build for Linux: the CLI, plus what the images need

DOCKER_IMAGES="${DOCKER_IMAGES:-$(cat .github/vars/default.docker.json)}"

images=$(jq -c 'map(.label = (.name // .bin))' <<< "$DOCKER_IMAGES")

errors=$(jq -r '
  (.[]
    | .label as $l
    | (("bin", "bake-file") as $key | select((.[$key] // "") == "") | "Image \"\($l)\" has no \($key)"),
      (select((.platforms // []) | length == 0) | "Image \"\($l)\" has no platforms"),
      ((.platforms // []) | . - ["linux/amd64", "linux/arm64"] | .[] | "Image \"\($l)\": ci.yml has no job that builds for \(.)"),
      (select(($l // "") | test("^[A-Za-z0-9._-]+$") | not) | "Image \"\($l)\": use only letters, digits, \".\", \"_\" and \"-\" in the name")),
  (group_by(.label)[] | select(length > 1) | "More than one image is called \"\(.[0].label)\"")
' <<< "$images")
while read -r file; do
  [[ -f "$file" ]] || errors+=$'\n'"Bake file $file does not exist"
done < <(jq -r '.[]."bake-file" // empty' <<< "$images")
if [[ -n "$errors" ]]; then
  sed '/^$/d; s/^/::error::DOCKER_IMAGES: /' <<< "$errors"
  exit 1
fi

{
  echo "images=$images"
  echo "bins=$(jq -r '["cli"] + (map(.bin) | unique - ["cli"]) | join(" ")' <<< "$images")"
} | tee -a "$GITHUB_OUTPUT"
