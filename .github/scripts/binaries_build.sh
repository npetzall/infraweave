#!/bin/bash
set -euo pipefail

# Build one feature set of binaries for one target, time it and copy the
# binaries to release/.
#
# Env:
#   TOOL      cross or cargo
#   TARGET    Rust target triple
#   NAME      target name from TARGETS (used in the artifact file names)
#   BINS      binaries to build, separated by spaces
#   FEATURES  comma-separated features; empty builds with the default features
#   SET       optional set name; when set, it is added to every binary's file
#             name (<bin>-<set>-<name>)
#   LABEL     optional name of the build in the timing row (default: SET)
#
# Appends a row to $GITHUB_STEP_SUMMARY: set, features, binaries, seconds and
# how many crates cargo compiled (vs found fresh), and writes cargo's
# --timings report under target/cargo-timings/.

: "${TOOL:?}" "${TARGET:?}" "${NAME:?}" "${BINS:?}"
FEATURES=${FEATURES:-}
SET=${SET:-}
LABEL=${LABEL:-$SET}

read -r -a bins <<< "$BINS"
# --verbose prints a Fresh line for every crate it did not compile, counted
# below (CARGO_TERM_VERBOSE may not reach cargo inside the cross container).
args=(build --release --locked --timings --verbose --target "$TARGET")
if [[ -n "$FEATURES" ]]; then
  args+=(--no-default-features --features "$FEATURES")
fi
for bin in "${bins[@]}"; do
  args+=(--bin "$bin")
done

log=$(mktemp)
echo "::group::$TOOL ${args[*]}"
start=$SECONDS
"$TOOL" "${args[@]}" 2>&1 | tee "$log"
seconds=$((SECONDS - start))
echo "::endgroup::"

compiled=$(grep -cE '^\s+Compiling ' "$log" || true)
fresh=$(grep -cE '^\s+Fresh ' "$log" || true)
echo "Built in ${seconds}s: ${compiled} compiled, ${fresh} fresh"

mkdir -p release
ext=""
[[ "$TARGET" == *windows* ]] && ext=".exe"
for bin in "${bins[@]}"; do
  cp "target/$TARGET/release/$bin$ext" "release/$bin${SET:+-$SET}-$NAME$ext"
done

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  if [[ ! -s "$GITHUB_STEP_SUMMARY" ]]; then
    {
      echo "### Build timings ($NAME)"
      echo
      echo "| Build | Features | Binaries | Seconds | Compiled | Fresh |"
      echo "|-------|----------|----------|--------:|---------:|------:|"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  echo "| ${LABEL:-–} | ${FEATURES:-default} | ${BINS} | ${seconds} | ${compiled} | ${fresh} |" >> "$GITHUB_STEP_SUMMARY"
fi
