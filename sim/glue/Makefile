# Layer 1 (Pocket glue) tests. Run from anywhere; needs .venv with cocotb + pytest.
#   make            run all tests
#   make engine     upstream savestates.sv protocol/timing tests only
#   make waves      run all tests with waveform dumps, then list the .fst files
#   make clean      remove sim_build/

REPO  := $(abspath ../..)
PY    := $(REPO)/.venv/bin/python
PYTEST = $(PY) -m pytest $(CURDIR) -q -s

.PHONY: all engine waves clean
all:
	$(PYTEST)

engine:
	$(PYTEST) -k engine

waves:
	WAVES=1 $(PYTEST)
	@find $(CURDIR)/sim_build -name '*.fst' -o -name '*.vcd'

clean:
	rm -rf $(CURDIR)/sim_build $(CURDIR)/__pycache__ $(CURDIR)/models/__pycache__ $(CURDIR)/results.xml
