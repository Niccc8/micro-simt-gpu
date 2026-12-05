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
   The outputs are `critical_paths_mgpu.txt` (the 12 worst paths) and
   `critical_path_detail_mgpu.txt` (the worst path) in this folder.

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
   cd <repository in WSL> && source env.sh
   python3 -c "import sys; sys.path.insert(0,'tools'); import mgpulib as M; [f(6) for t in (M.BENCHMARKS, M.DIVERGENT, M.MEMSYS, M.FPK) for f in t.values()]"
   ```
2. In Windows PowerShell, install the host packages once (matplotlib is for `live` only):
   ```
   pip install intel-jtag-uart pyelftools numpy matplotlib
   ```
3. Set the environment (each new PowerShell window):
   ```
   $env:PATH = "C:\altera_lite\25.1std\quartus\bin64;" + $env:PATH
   $env:MGPU_BUILD = "\\wsl.localhost\Ubuntu-24.04\home\<user>\mgpu-build"   # <user>: your WSL user
   $env:MGPU_NO_BUILD = "1"
   ```
4. From the repository root, run:
   ```
   python sw\host\mgpu.py id
   python sw\host\mgpu.py memtest --words 65536
   python sw\host\mgpu.py run all
   python sw\host\mgpu.py demo --frames 120 --seconds 30
   python sw\host\mgpu.py live --half
   python sw\host\mgpu.py snap --out frame.png
   ```
   `id` must print `id=0x4d475055`. Each `run` checks the result against NumPy and appends a row
   to `results\v6\board.csv` (`--version` selects another version's kernels and file). `demo`
   shows the 3D demo on the VGA port from the launch queue. `live` shows it in a window on the
   PC, with no monitor. `snap` saves the frame on the VGA port as a PNG.
5. If the JTAG link stops answering (for example, after a host program stopped in the middle of
   a transfer), program the board again.

## If the memory test fails

The SDRAM read capture depends on the board delay. Change `RdExtra` (0 or 1) in
`rtl/soc/mgpu_top.v` through `de10lite_top.v`, or change `DramPhasePs` in `de10lite_top.v`.
Rebuild, program, and run `memtest` again.
