# Notes for coding agents

This file summarizes how the tool works and the gotchas that have caused real
trouble. [README.md](README.md) covers installation and usage.

## What the tool does

`probabilistic-contracts-exe verify` checks whether a parallel composition of
probabilistic contracts (written in LTL or MLTL) refines a system contract.
The algorithm, in [src/Contracts/Refinement/Refines.hs](src/Contracts/Refinement/Refines.hs):

1. `nonZeroVars`: for n contracts (system included) there are 4^n variables,
   one per combination of each assumption and guarantee, taken either as is or
   complemented. Each variable's formula is checked for satisfiability. This
   step dominates the running time: it grows as 4^n and every check calls
   external tools.
2. `createIneqs`: the satisfiable variables become a system of linear
   inequalities, with the system contract complemented.
3. The system is solved with z3 (QF_LRA) on a temporary file
   ([src/Solvers/LinearEq/Z3.hs](src/Solvers/LinearEq/Z3.hs)). If it is
   unsatisfiable, the refinement holds and the tool prints `true`. If it is
   satisfiable, the tool prints `unknown`, which means "not proved" and has
   nothing to do with a z3 `unknown`.

## Layout

- `app/Main.hs`: subcommands `verify`, `generate`, `benchmark`.
- `src/ArgParser.hs`: command-line options, including `--mltl-backend`.
- `src/Specs/`: formula types (`LTL`, `MLTL`, ...) and `Solvable.hs`, which
  maps a solver name to a satisfiability check (`solve`) and a batch of checks
  (`solveAll`).
- `src/Solvers/`: drivers for the external tools. LTL goes to a portfolio of
  aalta, black and Spot (`LTL/Portfolio.hs`). MLTL goes through
  `MLTL/UsingSMT.hs`: MLTLConvertor `-smtlib` translates a formula to
  SMT-LIB, and z3 decides it.
- `src/Parse/`: alex/happy lexer and parsers (`.x`, `.y`), generated at build
  time.
- `src/Generate/`: random problem generators, including common specification
  patterns (`--common`).
- `src/Benchmark/`: random benchmarks stored in SQLite.
- `scripts/`: Spot wrapper, plus `test_mltl_backends.sh` (failure handling,
  timeouts, no leftover processes) and `compare_mltl_backends.sh` (results
  match the reference backend).

## MLTL backends

The checks in `nonZeroVars` are independent, so `solveAll` runs them in
parallel. `--mltl-backend` chooses how:

- `z3-pool[:N]`, the default: N workers, each with one long-lived `z3 -in`
  process. A `(reset)` comes before each query, and an `(echo ...)` marker ends
  each answer.
- `external`: the original sequential path, with new MLTLConvertor and z3
  processes per check. This is the reference for correctness.
- `external:N`: the same, N at a time.

Without N, there is one worker per physical core. z3 gains little from SMT
siblings.

Rules that keep the backends equivalent, so that soundness never depends on
the backend:

- Results are put back in query order.
- Only a single line `sat` or `unsat` is an answer. Anything else, including
  z3's `unknown`, is an error that stops the verification. Never map
  `unknown` to `sat` or `unsat`.
- A query must never depend on an earlier one. The test "declarations do not
  carry over between checks" guards this.

Before changing a backend, run `scripts/test_mltl_backends.sh`. Then run
`scripts/compare_mltl_backends.sh` on a few problems, e.g., the dominoes inputs
and a set of generated problems. It compares each backend's output and final
LRA system against `external`.

## Gotchas

- **Start external tools only through `Solvers.Solver`.**
  - Use `readToolWithExitCode`, or `withTool` for a long-lived process, not
    `System.Process` directly.
  - If the calling thread gets an exception (a timeout, a cancel, Ctrl-C, or
    SIGTERM, which `Main` turns into an exception), these kill the tool
    (SIGKILL) and wait for it before rethrowing. That is how timeouts stop
    work: an exception unwinds the threads, never a kill by process name.
  - `System.Process` alone only sends SIGTERM and reaps in the background.
  - Threads that run tools must be cancelled when their caller is done, e.g.,
    with `mapConcurrently`, `withAsync` or `bracket ... cancel` as in
    `LTL/Portfolio.hs`. A bare `async` that nobody cancels leaves its tool
    running.
  - Don't bring back `pkill -f` or similar. Older versions killed every
    process named `z3`, `MLTLConvertor`, `aalta`, ... on the machine, the
    user's own included. The test script fails if the tool calls `pkill`.
  - If the tool itself is killed with SIGKILL, its children survive. Kill the
    whole process group instead (see below).
- **Some checks never finish.** z3 can run for hours on some MLTL formulas
  (some random problems with formula size 6), and `random` problems often end
  with a z3 `unknown`. Always run experiments with a time limit. To stop a
  run, kill its whole process group, not just the tool: `setsid` plus
  `kill -- -PGID`, as `compare_mltl_backends.sh` does.
- **Reusing a Z3 context through the C API (FFI) is not equivalent to fresh
  solving.** After `(reset)` in a reused `Z3_context`, a later query can take
  a different search path: one that is solved in 0.3 s in a fresh context never
  finished. The `z3` executable with `(reset)` did not show this. An
  in-process backend therefore needs a fresh context per query, and then it
  was no faster than `z3-pool`, so it is not part of the code base.
- **`close_fds = True` in `System.Process` is slow with a high `ulimit -n`.**
  It closes every possible descriptor in the child, which costs seconds when
  starting many processes. The process library already creates its pipes
  close-on-exec, so `withZ3Process` leaves `close_fds` off. If z3 children ever
  inherited each other's pipes, a dead z3 would never produce end-of-file, and
  the test "only the first z3 dies" would hang.
- **Pruning queries is unsound unless proved otherwise.** Skipping
  satisfiability checks whose answer looks implied by other checks speeds
  things up, but any mistake changes the LRA system silently. Changes to
  `nonZeroVars` should leave the set of non-zero variables exactly the same,
  which the final-system hash in `compare_mltl_backends.sh` checks.
- **`Right solved <- Reduction.solve ...` in `refines`** crashes with a
  pattern-match failure if the LRA solve fails, instead of returning an error.
- **`--opt` (`Contracts/Refinement/Optimization.hs`) hard-codes the LTL
  `portfolio` solver**, so it does not work for MLTL.
- **The hspec suite (`stack test`) does not compile.** `test/Refinement.hs`
  calls `refines` with an outdated signature. Use the scripts above instead.
- **hpack may rewrite `probabilistic-contracts.cabal` on build.** A stack
  with a newer hpack changes the header and `build-tools` →
  `build-tool-depends`. Edit `package.yaml`, and don't commit an unrelated
  `.cabal` regeneration.
- **Timing comparisons.** Compare backends in the same run on the same
  machine. CPU frequency scaling and power profiles change absolute times
  severalfold. Physical cores, not logical CPUs, limit the speedup.
- **Long-running shell scripts.** Bash reads a script from disk as it runs, so
  don't edit `compare_mltl_backends.sh` while it is running. Don't rebuild the
  tool during a comparison either.
