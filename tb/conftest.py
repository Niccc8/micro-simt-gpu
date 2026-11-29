"""pytest setup: make tb/, tools/ and isa-sim/ importable (sim.py sets the same path)."""
import sim  # noqa: F401  (side effect: sys.path and PYTHONPATH)
