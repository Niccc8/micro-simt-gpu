# MGPU on the DE10-Lite

This folder holds the Quartus project for the Terasic DE10-Lite (MAX 10 10M50DAF484C7G).

## Build the bitstream (Windows)

1. Open PowerShell in this folder.
2. Run the full flow:
   ```
   C:\altera_lite\25.1std\quartus\bin64\quartus_sh.exe --flow compile mgpu
   ```
3. Check the timing. The worst slack of the core clock must be zero or more:
   ```
   C:\altera_lite\25.1std\quartus\bin64\quartus_sta.exe -t ..\..\synth\critical_paths.tcl
   ```
   The output is `critical_paths.txt` in this folder.

The bitstream is `output_files\mgpu.sof`.

## Program the board

1. Connect the DE10-Lite USB Blaster port to the PC.
2. Program the FPGA (volatile, lost at power-off):
   ```
   C:\altera_lite\25.1std\quartus\bin64\quartus_pgm.exe -m jtag -o "p;output_files\mgpu.sof"
   ```
3. Check the LEDs. LEDR9 is the core clock heartbeat (2^25 cycles: about 0.45 s at 75 MHz, v6).
   LEDR0..3 are busy, done, fault and launch queue running (v6).
4. KEY0 resets MGPU.

## Run kernels from the host

1. In WSL, build the kernels for the version on the board:
   ```
   cd /mnt/c/Users/user/Desktop/A/gpu && source env.sh
   MGPU_VERSION=0 python3 -c "import sys; sys.path.insert(0,'tools'); import mgpulib as M; [f(0) for f in M.BENCHMARKS.values()]"
   ```
2. In Windows PowerShell, install the host packages once:
   ```
   pip install intel-jtag-uart pyelftools numpy
   ```
3. Set the environment (each new PowerShell window):
   ```
   $env:PATH = "C:\altera_lite\25.1std\quartus\bin64;" + $env:PATH
   $env:MGPU_BUILD = "\\wsl.localhost\Ubuntu-24.04\home\nicholas\mgpu-build"
   $env:MGPU_NO_BUILD = "1"
   ```
4. From the repository root, run:
   ```
   python sw\host\mgpu.py id
   python sw\host\mgpu.py memtest --words 65536
   python sw\host\mgpu.py run alu_loop --version 0
   python sw\host\mgpu.py run matadd_i --version 0
   python sw\host\mgpu.py run saxpy_i --version 0
   python sw\host\mgpu.py run matmul_i --version 0
   ```
   `id` must print `id=0x4d475055`. Each `run` checks the result against NumPy and appends a row
   to `results\v0\board.csv`.

## If the memory test fails

The SDRAM read capture depends on the board delay. Change `RdExtra` (0 or 1) in
`rtl/soc/mgpu_top.v` through `de10lite_top.v`, or change `DramPhasePs` in `de10lite_top.v`.
Rebuild, program, and run `memtest` again.
