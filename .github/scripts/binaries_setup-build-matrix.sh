#!/bin/bash
set -euo pipefail

# Setup build matrix
# This script creates a build matrix JSON from TARGETS and BINARIES variables

# If TARGETS is empty or unset, use default.targets.json
if [[ -z "${TARGETS:-}" ]]; then
  TARGETS=$(cat .github/vars/default.targets.json)
fi

# If BINARIES is empty or unset, use default.binaries.json
if [[ -z "${BINARIES:-}" ]]; then
  BINARIES=$(cat .github/vars/default.binaries.json)
fi

# Leave out the binaries that need features FEATURES does not select
source "$(dirname "$0")/lib_features.sh"
ALL_BINARIES=$BINARIES
BINARIES=$(filter_binaries <<< "$ALL_BINARIES")
while IFS= read -r bin; do
  if [[ -n "$bin" ]]; then echo "Skipping binary '$bin': needs features not in FEATURES='${FEATURES:-}'"; fi
done < <(dropped_entries "$ALL_BINARIES" "$BINARIES")

# SPIKE: per-cloud builds. Unified binaries ("unified": true, e.g. cli) are
# built once with every selected cloud and keep the name <bin>-<target>. Every
# other binary is built once per selected cloud it supports, as
# <bin>-<cloud>-<target>. STRATEGY chooses how the builds are run:
#   sequential  one job per target, running its builds one after another in
#               one target/ (one cache per target)
#   matrix      one job per target and build (one cache per target and build)
STRATEGY=${STRATEGY:-sequential}
CLOUDS=$(selected_clouds_json)
EXTRAS=$(extra_features_json)

matrix=$(jq -cn \
  --argjson targets "$TARGETS" \
  --argjson binaries "$BINARIES" \
  --argjson clouds "$CLOUDS" \
  --argjson extras "$EXTRAS" \
  --argjson all "$ALL_CLOUDS" \
  --arg strategy "$STRATEGY" '
  def builds($target):
    ($binaries | map(select(.targets | index($target)))) as $bins
    | [ { label: "unified", set: "",
          features: (($clouds + $extras) | join(",")),
          bins: ($bins | map(select(.unified == true) | .bin)) } ]
      + [ $clouds[] as $c
          | { label: $c, set: $c,
              features: (([$c] + $extras) | join(",")),
              bins: ($bins | map(select(.unified != true and ((.features // $all) | index($c))) | .bin)) } ]
    | map(select((.bins | length) > 0));

  [ $targets | to_entries[] | .key as $name | .value as $t
    | { name: $name,
        rust_target: $t.rust_target,
        runner: $t.runner,
        cross: (if ($t | has("cross")) then $t.cross else true end),
        builds: builds($name) }
    | select((.builds | length) > 0) ]
  | if $strategy == "matrix" then
      map(. as $job | .builds[] | $job + {
        job: "\($job.name) \(.label)",
        builds: [.],
        artifact: "\($job.name)-\(.label)",
        cache_key: "deps-\($job.rust_target)-\(.label)" })
    else
      map(. + {
        job: .name,
        artifact: .name,
        cache_key: "deps-\(.rust_target)" })
    end
  | { include: . }
')

gap=$(gap_report <<< "$ALL_BINARIES")
echo "$gap"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  echo "$gap" >> "$GITHUB_STEP_SUMMARY"
fi

echo "matrix=$matrix" >> "$GITHUB_OUTPUT"

echo "Build matrix:"
echo "$matrix" | jq '.'