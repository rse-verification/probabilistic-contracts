#!/usr/bin/env bash
# Failure behavior of the MLTL backends (--mltl-backend) and of the LTL
# portfolio, using fake z3, MLTLConvertor and LTL solver executables placed
# first on PATH. Each case must end, within a time limit, with the expected
# output, and must leave none of the tool's child processes running.
#
# Usage: scripts/test_mltl_backends.sh
#
# Needs z3 and MLTLConvertor on PATH and a built tool (stack build). The LTL
# solvers (aalta, black, spot_ltl_sat.py) are always fakes. The tool must never
# call pkill: a fake pkill records any call, and the last check fails if there
# was one.
set -u
repo="$(cd "$(dirname "$0")/.." && pwd)"
exe="$(cd "$repo" && stack path --local-install-root)/bin/probabilistic-contracts-exe"
real_z3="$(command -v z3)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fake="$work/fake"
mkdir "$fake"
pkill_log="$work/pkill.log"
printf '#!/bin/sh\necho "$@" >> "%s"\nexit 0\n' "$pkill_log" > "$fake/pkill"
chmod +x "$fake/pkill"
export PATH="$fake:$PATH"
[ "$(command -v pkill)" = "$fake/pkill" ] || { echo "fake pkill not first on PATH"; exit 2; }

# 16 checks: two contracts.
problem='P(a, b) >= 0.5 ]= P(a, b) >= 0.5'
failures=0

check() { # name, expected regex, command...
  local name="$1" expected="$2"; shift 2
  local out
  out="$(timeout 60 "$@" 2>&1)"; local code=$?
  if [ "$code" -ne 124 ] && printf '%s' "$out" | grep -qE "$expected"; then
    echo "ok    $name"
  else
    echo "FAIL  $name (exit $code): $(printf '%s' "$out" | head -c 300)"
    failures=$((failures + 1))
  fi
}

# Run a command that must report a timeout, and check that it returns soon after.
check_timeout() { # name, command...
  local name="$1"; shift
  local start=$SECONDS
  check "$name" '^timeout$' "$@"
  local elapsed=$((SECONDS - start))
  if [ "$elapsed" -le 10 ]; then
    echo "ok    $name: returned in ${elapsed} s"
  else
    echo "FAIL  $name: took ${elapsed} s"
    failures=$((failures + 1))
  fi
}

# Check that the processes whose pids are in a file are no longer running, and
# optionally that there are a given number of them. The tool has exited when
# this is called, so they should be gone at once; allow 2 s anyway.
pids="$work/pids"
check_gone() { # name, expected number of pids or "", pid file
  local name="$1" expected="$2" file="${3:-$pids}"
  local alive started
  started="$(cat "$file" 2>/dev/null | wc -l)"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    alive=
    for pid in $(cat "$file" 2>/dev/null); do
      if kill -0 "$pid" 2>/dev/null; then alive="$alive $pid"; fi
    done
    [ -z "$alive" ] && break
    sleep 0.2
  done
  if [ -n "$alive" ]; then
    echo "FAIL  $name: still running:$alive"
    kill -9 $alive 2>/dev/null
    failures=$((failures + 1))
  elif [ "$started" -eq 0 ] || { [ -n "$expected" ] && [ "$started" -ne "$expected" ]; }; then
    echo "FAIL  $name: $started started, expected ${expected:-some}"
    failures=$((failures + 1))
  else
    echo "ok    $name ($started started)"
  fi
}

# A fake tool that records its pid and then runs the given command, e.g., the
# real z3, or sleep for one that never answers.
recording() { # fake name, command...
  local name="$1"; shift
  printf '#!/bin/sh\necho $$ >> "%s"\nexec %s\n' "$pids" "$*" > "$fake/$name"
  chmod +x "$fake/$name"
}

# A fake z3 that answers each query with the given lines.
fake_answers() {
  cat > "$fake/z3" <<EOF
#!/bin/bash
while IFS= read -r line; do
  case "\$line" in
    *end-of-answer*) printf '$1'; printf '<<end-of-answer>>\n' ;;
  esac
done
EOF
  chmod +x "$fake/z3"
}

# A fake converter that prints the given SMT-LIB text for every formula.
fake_converter() {
  cat > "$fake/MLTLConvertor" <<EOF
#!/bin/sh
cat <<'SMT'
$1
SMT
EOF
  chmod +x "$fake/MLTLConvertor"
}

# Pigeonhole problem: hard enough that Z3 does not finish within the time limit.
hard="$work/hard.smt2"
python3 - "$hard" <<'PY'
import sys
holes, pigeons = 13, 14
var = lambda p, h: f"x{p}_{h}"
lines = [f"(declare-const {var(p, h)} Bool)" for p in range(pigeons) for h in range(holes)]
lines += ["(assert (or " + " ".join(var(p, h) for h in range(holes)) + "))" for p in range(pigeons)]
lines += [f"(assert (not (and {var(p, h)} {var(q, h)})))"
          for h in range(holes) for p in range(pigeons) for q in range(p + 1, pigeons)]
lines.append("(check-sat)")
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY
hard_converter() {
  printf '#!/bin/sh\ncat "%s"\n' "$hard" > "$fake/MLTLConvertor"; chmod +x "$fake/MLTLConvertor"
}

# The number of z3 processes a backend starts before the first check hangs.
z3_started() {
  case "$1" in
    external) echo 1 ;;
    *:*)      echo "${1#*:}" ;;
  esac
}

echo "== default backend"
run=("$exe" verify --lang=MLTL --problem="$problem")
check "real tools, small problem" '^(true|unknown)$' "${run[@]}"
# Only the process pool keeps z3 running between checks, so only it reports
# losing contact with a z3 that exits at once.
printf '#!/bin/sh\nexit 0\n' > "$fake/z3"; chmod +x "$fake/z3"
check "is the process pool" '^error:.*Lost contact with Z3' "${run[@]}"
rm "$fake/z3"

for backend in external external:4; do
  echo "== $backend"
  run=("$exe" verify --lang=MLTL --problem="$problem" --mltl-backend="$backend")

  check "real tools, small problem" '^(true|unknown)$' "${run[@]}"

  printf '#!/bin/sh\nexit 3\n' > "$fake/MLTLConvertor"; chmod +x "$fake/MLTLConvertor"
  check "converter fails" '^error:.*MLTLConvertor failed with code 3' "${run[@]}"
  rm "$fake/MLTLConvertor"

  printf '#!/bin/sh\nexit 3\n' > "$fake/z3"; chmod +x "$fake/z3"
  check "z3 fails" '^error:.*Z3 exited with code 3' "${run[@]}"
  rm "$fake/z3"

  hard_converter
  rm -f "$pids"; recording z3 "$real_z3" '"$@"'
  check_timeout "timeout stops a running check" "${run[@]}" --timeout=1
  check_gone "timeout leaves no z3 behind" "$(z3_started "$backend")"

  # A converter that never finishes is stopped as well.
  rm -f "$pids"; recording MLTLConvertor sleep 300
  check_timeout "timeout stops a running converter" "${run[@]}" --timeout=1
  check_gone "timeout leaves no converter behind" "$(z3_started "$backend")"
  rm "$fake/MLTLConvertor" "$fake/z3"
done

for backend in z3-pool:1 z3-pool:4; do
  echo "== $backend"
  run=("$exe" verify --lang=MLTL --problem="$problem" --mltl-backend="$backend")

  printf '#!/bin/sh\nexit 0\n' > "$fake/z3"; chmod +x "$fake/z3"
  check "z3 exits immediately" '^error:.*Lost contact with Z3' "${run[@]}"

  printf '#!/bin/sh\nexit 3\n' > "$fake/z3"; chmod +x "$fake/z3"
  check "z3 fails immediately" '^error:.*Lost contact with Z3' "${run[@]}"

  cat > "$fake/z3" <<'EOF'
#!/bin/bash
while IFS= read -r line; do
  case "$line" in
    *end-of-answer*) printf 'sat\n<<end-of-answer>>\n'; exit 0 ;;
  esac
done
EOF
  chmod +x "$fake/z3"
  check "z3 dies after one query" '^error:.*Lost contact with Z3' "${run[@]}"

  fake_answers 'unknown\n'
  check "z3 answers unknown" '^error:.*Unrecognized output from Z3' "${run[@]}"

  fake_answers '(error \\"line 1: bad\\")\nsat\n'
  check "z3 prints an error before its answer" '^error:.*Unrecognized output from Z3' "${run[@]}"

  fake_answers ''
  check "z3 prints nothing but the marker" '^error:.*Unrecognized output from Z3' "${run[@]}"

  # The first z3 to start dies; any others are real and stay alive. The whole
  # run must still report the error rather than hang.
  rm -rf "$work/first"
  cat > "$fake/z3" <<EOF
#!/bin/sh
if [ "\$1" = "-in" ] && mkdir "$work/first" 2>/dev/null; then exit 1; fi
exec "$real_z3" "\$@"
EOF
  chmod +x "$fake/z3"
  check "only the first z3 dies" '^error:.*Lost contact with Z3' "${run[@]}"

  # From here on, the real z3.
  rm "$fake/z3"
  printf '#!/bin/sh\nexit 3\n' > "$fake/MLTLConvertor"; chmod +x "$fake/MLTLConvertor"
  check "converter fails" '^error:.*MLTLConvertor failed with code 3' "${run[@]}"
  rm "$fake/MLTLConvertor"

  check "real tools, small problem" '^(true|unknown)$' "${run[@]}"

  # Each check starts a fresh state: what one query declares must not carry
  # over to the next.
  fake_converter '(declare-const p Bool)
(assert p)
(check-sat)'
  check "declarations do not carry over between checks" '^(true|unknown)$' "${run[@]}"

  # Timeout: no z3 may outlive the tool.
  hard_converter
  rm -f "$pids"; recording z3 "$real_z3" '"$@"'
  check_timeout "timeout stops a running check" "${run[@]}" --timeout=1
  check_gone "timeout leaves no z3 behind" "$(z3_started "$backend")"

  # SIGTERM to the tool stops it the same way, with exit code 143.
  rm -f "$pids"
  "${run[@]}" > /dev/null 2>&1 &
  tool=$!
  sleep 1
  kill -TERM "$tool"
  wait "$tool"; code=$?
  if [ "$code" -eq 143 ]; then echo "ok    SIGTERM: exit code 143"
  else echo "FAIL  SIGTERM: exit code $code"; failures=$((failures + 1)); fi
  check_gone "SIGTERM leaves no z3 behind" "$(z3_started "$backend")"
  rm "$fake/z3" "$fake/MLTLConvertor"
done

echo "== LTL portfolio (fake solvers)"
ltl_problem='P(top, G(a)) > 0.5 ]= P(top, G(a)) > 0.5'
run=("$exe" verify --lang=LTL --problem="$ltl_problem")
# aalta answers at once; the other two never do and must be stopped after each
# check.
printf '#!/bin/sh\ncat > /dev/null\necho sat\n' > "$fake/aalta"; chmod +x "$fake/aalta"
rm -f "$pids"; recording black sleep 300; recording spot_ltl_sat.py sleep 300
check "first answer wins" '^(true|unknown)$' "${run[@]}"
check_gone "the slower solvers are stopped" 32
# All three hang: the timeout stops them.
rm -f "$pids"; recording aalta sleep 300
check_timeout "timeout stops all solvers" "${run[@]}" --timeout=1
check_gone "timeout leaves no solver behind" 3
rm "$fake/aalta" "$fake/black" "$fake/spot_ltl_sat.py"

echo "== invalid backends"
for bad in z3-pool:0 z3-pool:-1 z3-pool:x z3-pool: external:0 external: native-z3 native-z3:4 \
           persistent-z3 smt; do
  check "rejects $bad" 'Invalid MLTL backend' \
    "$exe" verify --lang=MLTL --problem="$problem" --mltl-backend="$bad"
done

echo "== pkill"
if [ -s "$pkill_log" ]; then
  echo "FAIL  the tool called pkill: $(head -c 300 "$pkill_log")"
  failures=$((failures + 1))
else
  echo "ok    the tool never called pkill"
fi

echo "failures: $failures"
[ "$failures" -eq 0 ]
