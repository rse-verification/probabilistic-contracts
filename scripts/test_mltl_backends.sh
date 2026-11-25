#!/usr/bin/env bash
# Failure behavior of the MLTL backends (--mltl-backend), using fake z3 and
# MLTLConvertor executables placed first on PATH. Each case must end, within a
# time limit, with the expected output.
#
# Usage: scripts/test_mltl_backends.sh
#
# Needs z3 and MLTLConvertor on PATH and a built tool (stack build). A no-op
# pkill keeps the tool's `pkill -9 -f z3` (run on timeout) from touching real
# processes.
set -u
repo="$(cd "$(dirname "$0")/.." && pwd)"
exe="$(cd "$repo" && stack path --local-install-root)/bin/probabilistic-contracts-exe"
real_z3="$(command -v z3)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fake="$work/fake"
mkdir "$fake"
printf '#!/bin/sh\nexit 0\n' > "$fake/pkill"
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
  check_timeout "timeout stops a running check" "${run[@]}" --timeout=1
  rm "$fake/MLTLConvertor"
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

  # Timeout: no z3 may outlive the tool. The wrapper records the pid that z3 then
  # runs as.
  hard_converter
  pidfile="$work/z3.pid"
  rm -f "$pidfile"
  cat > "$fake/z3" <<EOF
#!/bin/sh
if [ "\$1" = "-in" ]; then echo \$\$ >> "$pidfile"; fi
exec "$real_z3" "\$@"
EOF
  chmod +x "$fake/z3"
  check_timeout "timeout stops a running check" "${run[@]}" --timeout=1
  expected="${backend#z3-pool:}"
  alive=
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    alive=
    for pid in $(cat "$pidfile"); do
      if kill -0 "$pid" 2>/dev/null; then alive="$alive $pid"; fi
    done
    [ -z "$alive" ] && break
    sleep 0.2
  done
  if [ -z "$alive" ] && [ "$(wc -l < "$pidfile")" -eq "$expected" ]; then
    echo "ok    timeout leaves no z3 behind, $expected started"
  else
    echo "FAIL  started $(wc -l < "$pidfile"), expected $expected, still alive:$alive"
    failures=$((failures + 1))
  fi
  rm "$fake/z3" "$fake/MLTLConvertor"
done

echo "== invalid backends"
for bad in z3-pool:0 z3-pool:-1 z3-pool:x z3-pool: external:0 external: native-z3 native-z3:4 \
           persistent-z3 smt; do
  check "rejects $bad" 'Invalid MLTL backend' \
    "$exe" verify --lang=MLTL --problem="$problem" --mltl-backend="$bad"
done

echo "failures: $failures"
[ "$failures" -eq 0 ]
