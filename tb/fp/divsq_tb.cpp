// divsq_tb.cpp - TestFloat harness for mgpu_divsq (Verilator).
//
// Usage: testfloat_gen <-r...> f32_div  | divsq_tb div <rm>
//        testfloat_gen <-r...> f32_sqrt | divsq_tb sqrt <rm>
//        divsq_tb idiv 0      (RV32M divide modes: corner cases and 10^6 random pairs per mode
//                              against a C reference, seed 1)
// Output: one line "op rm vectors errors longest-cycles"; the first mismatches go to stderr.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <random>
#include "Vmgpu_divsq.h"
#include "verilated.h"

static Vmgpu_divsq *dut;
static long max_cycles = 0;

static void tick() {
  dut->clk_i = 1;
  dut->eval();
  dut->clk_i = 0;
  dut->eval();
}

// Runs one operation. Returns false on a timeout.
static bool run(uint32_t a, uint32_t b, int op, int fp, int rm, uint32_t &y, uint32_t &fl) {
  dut->a_i = a;
  dut->b_i = b;
  dut->op_i = op;
  dut->fp_i = fp;
  dut->rm_i = rm;
  dut->start_i = 1;
  tick();
  dut->start_i = 0;
  for (long c = 1; c < 200; c++) {
    tick();
    if (dut->done_o) {
      if (dut->busy_o) return false;          // busy must fall with done
      y = dut->y_o;
      fl = dut->fl_o;
      if (c > max_cycles) max_cycles = c;
      return true;
    }
  }
  return false;
}

static uint32_t idiv_ref(int op, uint32_t a, uint32_t b) {
  int32_t sa = (int32_t)a, sb = (int32_t)b;
  switch (op) {
    case 0: if (b == 0) return 0xFFFFFFFFu;
            if (sa == INT32_MIN && sb == -1) return a;
            return (uint32_t)(sa / sb);
    case 1: return b == 0 ? 0xFFFFFFFFu : a / b;
    case 2: if (b == 0) return a;
            if (sa == INT32_MIN && sb == -1) return 0;
            return (uint32_t)(sa % sb);
    default: return b == 0 ? a : a % b;
  }
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 3) { fprintf(stderr, "usage: divsq_tb op rm\n"); return 2; }
  const char *op = argv[1];
  int rm = atoi(argv[2]);
  dut = new Vmgpu_divsq;
  dut->rst_ni = 0;
  dut->clk_i = 0;
  dut->start_i = 0;
  dut->eval();
  dut->rst_ni = 1;
  dut->eval();
  tick();

  long n = 0, errors = 0;
  if (!strcmp(op, "idiv")) {
    static const uint32_t corner[] = {0, 1, 2, 3, 0x7FFFFFFFu, 0x80000000u, 0x80000001u,
                                      0xFFFFFFFFu, 0xFFFFFFFEu, 12345, 0xDEADBEEFu};
    std::mt19937 gen(1);
    for (int m = 0; m < 4; m++) {
      for (long i = 0; i < 1000000 + 121; i++) {
        uint32_t a, b;
        if (i < 121) { a = corner[i / 11]; b = corner[i % 11]; }
        else { a = gen(); b = gen() >> (gen() % 32); }
        uint32_t y = 0, fl = 0;
        bool ok = run(a, b, m, 0, 0, y, fl);
        uint32_t want = idiv_ref(m, a, b);
        n++;
        if (!ok || y != want || fl != 0) {
          if (errors < 10)
            fprintf(stderr, "idiv op%d: a=%08X b=%08X got %08X %02X want %08X\n", m, a, b, y,
                    fl, want);
          errors++;
        }
      }
    }
  } else {
    int fp = !strcmp(op, "sqrt") ? 2 : 1;
    int nops = fp == 2 ? 1 : 2;
    char line[256];
    while (fgets(line, sizeof line, stdin)) {
      uint32_t t[4] = {0, 0, 0, 0};
      char *p = line;
      for (int i = 0; i < nops + 2; i++) t[i] = (uint32_t)strtoul(p, &p, 16);
      uint32_t a = t[0], b = nops == 2 ? t[1] : 0, want = t[nops], wfl = t[nops + 1];
      uint32_t y = 0, fl = 0;
      bool ok = run(a, b, 0, fp, rm, y, fl);
      n++;
      if (!ok || y != want || fl != wfl) {
        if (errors < 10)
          fprintf(stderr, "%s rm%d: a=%08X b=%08X got %08X %02X want %08X %02X%s\n", op, rm, a,
                  b, y, fl, want, wfl, ok ? "" : " (timeout)");
        errors++;
      }
    }
  }
  printf("%s %d %ld %ld %ld\n", op, rm, n, errors, max_cycles);   // last: longest operation
  delete dut;
  return errors ? 1 : 0;
}
