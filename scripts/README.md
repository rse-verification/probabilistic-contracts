# scripts

Some tools would benefit from scripting and these are put here.

One example is Spot, which when used from the comman line would involve piping
the output from `ltl2tgba` (constructs an automaton) to `autfilt` (among other
things, check if the automaton is empty), I think this would introduce
unnecesary overhead which is why using the python bindings to write a script
that does the full satisfiability check makes sense.

## testing the MLTL backends

* `test_mltl_backends.sh`: failure handling of each `--mltl-backend`, with fake
  z3 and MLTLConvertor executables, for example a z3 that dies or a check that
  runs into the timeout.
* `compare_mltl_backends.sh FILE...`: checks that the backends give the same
  output and the same final system of linear inequalities as `external` on the
  given problem files.

## setting up spot

1. install spot in the way proposed at their [website](https://spot.lre.epita.fr/install.html)
2. if necesary, add the directory where the python bindings were installed to
   your `$PYTHONPATH` (otherwise python will not find this module)
