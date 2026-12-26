#!/bin/bash
set -euo pipefail

# Builds every image for one platform, one after the other. Goes on after a
# failed image, and fails at the end.
#
# Input:
#   IMAGES       JSON array from docker_list-images.sh
#   PLATFORMS    the platform to build, e.g. linux/arm64. Images without it are skipped
#   PUSH         "true": upload each image by digest, without a tag
#   DIGESTS_DIR  where to write <label>/<platform>.json for each uploaded image,
#                {"image", "platform", "digest"}, for docker_publish-index.sh
# and the variables the bake files read (REGISTRY, VERSION, ...).

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# An image pushed by digest must be named without a tag.
output="type=image,oci-mediatypes=true"
if [[ "$PUSH" == "true" ]]; then
  output+=",push-by-digest=true,name-canonical=true,push=true"
else
  output+=",push=false"
fi

build() { # build <label> <bake file> <bake target, or empty>
  local target image
  : > "$work/resolved"
  GITHUB_OUTPUT="$work/resolved" BAKE_FILE=$2 BAKE_TARGET=$3 \
    bash .github/scripts/docker_resolve-target.sh || return 1
  target=$(sed -n 's/^target=//p' "$work/resolved")
  image=$(sed -n 's/^image=//p' "$work/resolved")

  docker buildx bake --file "$2" --metadata-file "$work/metadata.json" \
    --set "$target.tags=$image" --set "$target.output=$output" "$target" || return 1

  if [[ "$PUSH" == "true" ]]; then
    mkdir -p "$DIGESTS_DIR/$1"
    # Moved into place when complete, so a failure leaves no half-written file.
    jq -e --arg target "$target" --arg image "$image" --arg platform "$PLATFORMS" '
      .[$target]["containerimage.digest"] | select(. != null)
      | {image: $image, platform: $platform, digest: .}
    ' "$work/metadata.json" > "$work/digest.json" || return 1
    mv "$work/digest.json" "$DIGESTS_DIR/$1/${PLATFORMS//\//-}.json"
  fi
}

# Read first: the builds must not read from the list.
images=()
while IFS= read -r line; do images+=("$line"); done < <(
  jq -r --arg p "$PLATFORMS" '.[] | select(.platforms | index([$p])) | "\(.label)|\(."bake-file")|\(.name // "")"' <<< "$IMAGES")

failed=()
for line in ${images[@]+"${images[@]}"}; do
  IFS='|' read -r label bake_file name <<< "$line"
  start=$SECONDS
  echo "::group::$label"
  if build "$label" "$bake_file" "$name"; then result="built"; else result="FAILED"; failed+=("$label"); fi
  echo "::endgroup::"
  echo "$label: $result in $((SECONDS - start))s"
done

if [[ ${#failed[@]} -gt 0 ]]; then
  for label in "${failed[@]}"; do echo "::error::Image $label failed to build for $PLATFORMS"; done
  exit 1
fi
