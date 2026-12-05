# MGPU top-level Makefile. Run on Linux or WSL after: source env.sh
#
#   make lint        Verilator -Wall lint of all RTL (zero warnings required)
#   make fpref       build the ISA simulator's FP reference library (SoftFloat 3e, v5)
#   make fp          FP units against TestFloat 3e, all operations and rounding modes (v5)
#   make isa         ISA simulator against NumPy on every kernel
#   make units       cocotb unit tests (ALU, register file, SDRAM, host link, multiply,
#                    divide, LSU, scan-out and launch-queue SHOW)
#   make core        whole-core trace tests on every kernel
#   make random      random programs and fault tests (MGPU_RANDOM_N, MGPU_SEED)
#   make arch-elfs   build riscv-arch-test (ACT 4) ELFs (needs Ruby, Sail, ACT framework)
#   make arch        run the ACT ELFs on RTL and ISA simulator
#   make formal      SymbiYosys proofs
#   make yosys       Yosys area estimate
#   make test        lint + fp + isa + units + core + random + arch + formal
#   make results     collect metrics into results/v$(MGPU_VERSION)/
# Quartus (Windows): see fpga/de10lite/README.md.

MGPU_VERSION ?= $(shell cat VERSION)
export MGPU_VERSION
ACT_DIR      ?= $(HOME)/tools/riscv-arch-test
MGPU_BUILD   ?= $(HOME)/mgpu-build
RTL          := $(wildcard rtl/common/*.v rtl/core/*.v rtl/mem/*.v rtl/soc/*.v)
PYTEST       := python3 -m pytest -q

.PHONY: lint fpref fp isa units core random arch arch-elfs formal yosys test results clean

lint:
	verilator --lint-only -Wall -Irtl/common -Irtl/core $(RTL) --top-module mgpu_top
	verilator --lint-only -Wall -Irtl/common -Irtl/core -GImemAw=19 $(RTL) --top-module mgpu_top

fpref:
	tools/build_fpref.sh

fp:
	tb/fp/run_testfloat.sh

isa:
	cd isa-sim && $(PYTEST) test_isa.py

units:
	cd tb && $(PYTEST) test_units.py

core:
	cd tb && $(PYTEST) test_core.py

random:
	cd tb && $(PYTEST) test_random.py

arch-elfs:
	python3 tb/arch/make_config.py $(ACT_DIR) $(MGPU_BUILD)/act/cfg-v$(MGPU_VERSION) $(MGPU_VERSION)
	PATH=$(HOME)/tools/ruby/bin:$(HOME)/tools/sail/bin:$$PATH VIRTUAL_ENV=$${VIRTUAL_ENV:-$(HOME)/mgpu-venv} \
	$(MAKE) -C $(ACT_DIR) CONFIG_FILES=$(MGPU_BUILD)/act/cfg-v$(MGPU_VERSION)/test_config.yaml \
	    EXTENSIONS=$(if $(filter 0,$(MGPU_VERSION)),I,I,M) WORKDIR=$(MGPU_BUILD)/act/work -j8

arch:
	cd tb && $(PYTEST) test_arch.py

formal:
	cd formal && sby -f rr_arb.sby && sby -f sdram_ctrl.sby bmc50 bmc5 && sby -f lsu.sby && sby -f minkey.sby && sby -f core.sby core

yosys:
	python3 synth/yosys_area.py mgpu_top
	python3 synth/yosys_area.py mgpu_core

test: lint fp isa units core random arch formal

results:
	python3 tools/collect_results.py $(MGPU_VERSION)

clean:
	rm -rf formal/*/ */__pycache__ sw/host/__pycache__ */.pytest_cache
