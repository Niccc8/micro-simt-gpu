#!/usr/bin/env bash
# run.sh - Baselines of docs/SPEC.md section 2 (docs/v6.md section 9.6).
#
#   tiny-gpu (adam-maj/tiny-gpu 02b6c2c): its own matadd 1 x 8 and matmul 2 x 2 test kernels in
#   Verilator (tinygpu_tb.sv: memory answered one cycle later, as in its cocotb test bench).
#   PicoRV32 (YosysHQ/picorv32 ef203c2), one scalar RV32IM core: the MGPU integer kernels as
#   single-thread loops (scalar_kernels.c), memory answered in the same cycle (picorv32_tb.v).
#   Both: a Quartus project for the 10M50 in $W/<name>_quartus (LEs, Fmax; run on Windows:
#   quartus_sh --flow compile <name>).
#
# Run on Linux or WSL after: source env.sh. Prints cycles and checks; the numbers go to
# results/v6/baseline.csv by hand (sources: sim, synth, estimate).
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HERE=$ROOT/tools/baselines
W=${MGPU_BUILD:-$HOME/mgpu-build}/baselines
mkdir -p "$W" && cd "$W"
[ -d tiny-gpu ] || git clone -q https://github.com/adam-maj/tiny-gpu
[ -d picorv32 ] || git clone -q https://github.com/YosysHQ/picorv32
git -C tiny-gpu checkout -q 02b6c2c
git -C picorv32 checkout -q ef203c2

# tiny-gpu: Verilator needs three source changes; the design does not change.
rm -rf tg && mkdir tg && cp tiny-gpu/src/*.sv tg/
# 1. no comma before ")" at the end of a port or parameter list;
perl -0pi -e 's/,(\s*\n\s*\))/$1/g' tg/*.sv
# 2. reset of unpacked arrays with '{default: 0} in place of 0 (the same value);
perl -pi -e 's/^(\s+(?:mem_read_address|mem_write_address|mem_write_data|consumer_read_data|current_consumer|controller_state) <= )0;/$1\x27{default: 0};/' tg/controller.sv
# 3. "reg any_lsu_waiting = 1'b0;" in a clocked block is a static variable (set once at time 0);
#    sv2v, tiny-gpu's own flow, sets it at every pass. Without this the core waits forever.
perl -pi -e 's/reg any_lsu_waiting = 1\x27b0;/reg any_lsu_waiting; any_lsu_waiting = 1\x27b0;/' tg/scheduler.sv
# Quartus needs a name on the generate block of the LSU connections.
perl -pi -e 's/(for \(j = 0; j < THREADS_PER_BLOCK; j = j \+ 1\) begin)$/$1 : lsus/' tg/gpu.sv
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style --top-module tb -Mdir tg_obj -o tb \
    "$HERE/tinygpu_tb.sv" tg/*.sv > tg_build.log 2>&1
tg_obj/tb | grep tiny-gpu
tg_obj/tb +matmul | grep tiny-gpu

# PicoRV32: same configuration in simulation and in Quartus.
rm -rf pico && mkdir pico && cd pico
riscv-none-elf-gcc -march=rv32im -mabi=ilp32 -O2 -mno-relax -nostdlib -ffreestanding -Wl,--no-warn-rwx-segments \
    -T "$HERE/link.ld" "$HERE/start.S" "$HERE/scalar_kernels.c" -lgcc -o prog.elf
riscv-none-elf-objcopy -O binary prog.elf prog.bin
python3 - <<'EOF'
b = open("prog.bin", "rb").read()
b += bytes(-len(b) % 4)
open("prog.hex", "w").write("".join("%08x\n" % int.from_bytes(b[i:i + 4], "little")
                                    for i in range(0, len(b), 4)))
EOF
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style --top-module tb -o tb \
    "$HERE/picorv32_tb.v" ../picorv32/picorv32.v > build.log 2>&1
./obj_dir/tb | grep -v "^- "
cd ..

# Quartus projects (10M50DAF484C7G, slow 85 C model; all ports virtual except the clock).
qproj() {   # name, top, file kind, files..., then "--" and extra assignments
    local name=$1 top=$2 kind=$3; shift 3
    mkdir -p "${name}_quartus" && cd "${name}_quartus"
    echo "PROJECT_REVISION = \"$name\"" > "$name.qpf"
    {
        echo 'set_global_assignment -name FAMILY "MAX 10"'
        echo 'set_global_assignment -name DEVICE 10M50DAF484C7G'
        echo "set_global_assignment -name TOP_LEVEL_ENTITY $top"
        while [ "$1" != "--" ]; do cp "$W/$1" .; echo "set_global_assignment -name $kind $(basename "$1")"; shift; done
        shift
        for a in "$@"; do echo "$a"; done
        echo "set_global_assignment -name SDC_FILE $name.sdc"
        echo 'set_instance_assignment -name VIRTUAL_PIN ON -to *'
        echo 'set_instance_assignment -name VIRTUAL_PIN OFF -to clk'
    } > "$name.qsf"
    echo 'create_clock -name clk -period 10.000 [get_ports clk]' > "$name.sdc"
    cd ..
}
qproj tinygpu gpu SYSTEMVERILOG_FILE tg/*.sv --
qproj picorv32 picorv32 VERILOG_FILE picorv32/picorv32.v -- \
    'set_parameter -name ENABLE_COUNTERS 0' 'set_parameter -name ENABLE_COUNTERS64 0' \
    'set_parameter -name BARREL_SHIFTER 1' 'set_parameter -name ENABLE_FAST_MUL 1' \
    'set_parameter -name ENABLE_DIV 1' 'set_parameter -name COMPRESSED_ISA 0'
echo "Quartus projects: $W/tinygpu_quartus, $W/picorv32_quartus"
