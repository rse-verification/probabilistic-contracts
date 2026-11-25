#!/usr/bin/env bash
# Checks that MLTL backends give the same result as a reference backend, by
# default `external` (one check at a time, as originally), on the given problem
# files.
#
# Usage: scripts/compare_mltl_backends.sh FILE...
#
# For each file and backend, compares the tool's output and the final system of
# linear inequalities that the tool gives to z3. That system lists every
# combination of contracts whose formula was found satisfiable, so it is the
# same only if all the satisfiability checks gave the same answers.
#
# The backends to compare are in BACKENDS, by default "z3-pool external:4". The
# reference backend is in REFERENCE, by default "external"; another
# one saves time on large inputs.
#
# Each run is stopped after LIMIT seconds (default 600), together with the z3
# and MLTLConvertor processes it started, and shows as TIMEOUT. A run that timed
# out is not compared.
#
# Needs z3, MLTLConvertor and setsid on PATH and a built tool (stack build).
set -u
[ "$#" -ge 1 ] || { echo "usage: $0 FILE..."; exit 2; }
repo="$(cd "$(dirname "$0")/.." && pwd)"
exe="$(cd "$repo" && stack path --local-install-root)/bin/probabilistic-contracts-exe"
real_z3="$(command -v z3)"
backends="${BACKENDS:-z3-pool external:4}"
reference="${REFERENCE:-external}"
limit="${LIMIT:-600}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A z3 that saves the final system (the only z3 call given a file) before
# solving it as usual.
mkdir "$work/bin"
cat > "$work/bin/z3" <<EOF
#!/bin/sh
if [ "\$1" != "-in" ]; then cp "\$1" "\$FINAL_SYSTEM"; fi
exec "$real_z3" "\$@"
EOF
chmod +x "$work/bin/z3"

# Prints: output, SHA-256 of the final system (or "none"), seconds. The tool
# runs in its own process group, so that a timeout can stop all it started.
run() { # backend, file
  local final="$work/final.smt2" output="$work/output"
  rm -f "$final"
  local start end out pid ticks=0
  start=$(date +%s.%N)
  FINAL_SYSTEM="$final" PATH="$work/bin:$PATH" \
    setsid "$exe" verify --lang=MLTL --file="$2" --mltl-backend="$1" > "$output" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ "$ticks" -lt $((limit * 10)) ]; do
    sleep 0.1
    ticks=$((ticks + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL -- "-$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    out=TIMEOUT
  else
    wait "$pid"
    out="$(tr '\n' ' ' < "$output")"
  fi
  end=$(date +%s.%N)
  local sha=none
  [ "$out" != TIMEOUT ] && [ -f "$final" ] && sha="$(sha256sum < "$final" | cut -c1-16)"
  printf '%s\t%s\t%.2f\n' "${out% }" "$sha" "$(echo "$end - $start" | bc)"
}

differences=0
timeouts=0
printf '%s\t%s\t%s\t%s\t%s\n' file backend output final_system seconds
for file in "$@"; do
  IFS=$'\t' read -r ref_out ref_sha ref_s < <(run "$reference" "$file")
  printf '%s\t%s\t%s\t%s\t%s\n' "$(basename "$file")" "$reference" "$ref_out" "$ref_sha" "$ref_s"
  [ "$ref_out" = TIMEOUT ] && timeouts=$((timeouts + 1))
  for backend in $backends; do
    IFS=$'\t' read -r out sha s < <(run "$backend" "$file")
    mark=
    if [ "$out" = TIMEOUT ] || [ "$ref_out" = TIMEOUT ]; then
      [ "$out" = TIMEOUT ] && timeouts=$((timeouts + 1))
      mark="   not compared"
    elif [ "$out" != "$ref_out" ] || [ "$sha" != "$ref_sha" ]; then
      mark="   DIFFERS"
      differences=$((differences + 1))
    fi
    printf '%s\t%s\t%s\t%s\t%s%s\n' "$(basename "$file")" "$backend" "$out" "$sha" "$s" "$mark"
  done
done
echo "differences: $differences, timeouts: $timeouts"
[ "$differences" -eq 0 ]
