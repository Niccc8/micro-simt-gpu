// fma_tb.cpp - TestFloat harness for mgpu_fma (Verilator).
//
// Usage: testfloat_gen <-r...> [-exact] <function> | fma_tb <op> <rm>
//   op: add sub mul mulAdd msub nmsub nmadd i2f ui2f f2i f2ui
//   rm: 0 RNE, 1 RTZ, 2 RDN, 3 RUP, 4 RMM (RISC-V codes; must match the testfloat_gen option)
// The vectors are "<operands> <result> <flags>" in hex. msub, nmsub and nmadd use the
// f32_mulAdd vectors with the sign of c, a, or both flipped: the expected result is the same.
// Output: one line "op rm vectors errors"; the first mismatches go to stderr.
// Exit code: 0 if there were no errors.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <vector>
#include "Vmgpu_fma.h"
#include "verilated.h"

struct Vec { uint32_t a, b, c, y, fl; };

static const int kLatency = 6;

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 3) { fprintf(stderr, "usage: fma_tb op rm\n"); return 2; }
  const char *op = argv[1];
  int rm = atoi(argv[2]);
  int nops = 2, kind = 0, uns = 0, negp = 0, negc = 0, addsub = 0, mul = 0;
  bool flip_a = false, flip_c = false;
  if (!strcmp(op, "add")) { addsub = 1; }
  else if (!strcmp(op, "sub")) { addsub = 1; negc = 1; }
  else if (!strcmp(op, "mul")) { mul = 1; }
  else if (!strcmp(op, "mulAdd")) { nops = 3; }
  else if (!strcmp(op, "msub")) { nops = 3; negc = 1; flip_c = true; }
  else if (!strcmp(op, "nmsub")) { nops = 3; negp = 1; flip_a = true; }
  else if (!strcmp(op, "nmadd")) { nops = 3; negp = 1; negc = 1; flip_a = flip_c = true; }
  else if (!strcmp(op, "i2f")) { nops = 1; kind = 1; }
  else if (!strcmp(op, "ui2f")) { nops = 1; kind = 1; uns = 1; }
  else if (!strcmp(op, "f2i")) { nops = 1; kind = 2; }
  else if (!strcmp(op, "f2ui")) { nops = 1; kind = 2; uns = 1; }
  else { fprintf(stderr, "unknown op %s\n", op); return 2; }
  int ctrl = (kind << 5) | (uns << 4) | (negp << 3) | (negc << 2) | (addsub << 1) | mul;

  Vmgpu_fma *dut = new Vmgpu_fma;
  dut->clk_i = 0;
  dut->eval();

  std::vector<Vec> ring(kLatency + 1);
  long n = 0, errors = 0, cycle = 0;
  char line[256];
  bool more = true;
  while (more || cycle < n + kLatency) {
    Vec v = {0, 0, 0, 0, 0};
    bool have = false;
    if (more) {
      if (fgets(line, sizeof line, stdin)) {
        uint32_t t[5] = {0, 0, 0, 0, 0};
        char *p = line;
        for (int i = 0; i < nops + 2; i++) t[i] = (uint32_t)strtoul(p, &p, 16);
        v.a = t[0];
        if (nops >= 2) v.b = t[1];
        if (nops == 3) v.c = t[2];
        v.y = t[nops];
        v.fl = t[nops + 1];
        // The add/sub vectors have b as the addend: mgpu_fma takes it on b_i (addsub).
        if (flip_a) v.a ^= 0x80000000u;
        if (flip_c) v.c ^= 0x80000000u;
        have = true;
      } else {
        more = false;
      }
    }
    dut->a_i = v.a;
    dut->b_i = v.b;
    dut->c_i = v.c;
    dut->rm_i = rm;
    dut->ctrl_i = ctrl;
    ring[cycle % (kLatency + 1)] = v;
    if (have) n++;
    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();
    cycle++;
    // The vector of cycle - kLatency is at the output now.
    long k = cycle - kLatency;
    if (k >= 0 && k < n) {
      const Vec &e = ring[k % (kLatency + 1)];
      if (dut->y_o != e.y || dut->fl_o != e.fl) {
        if (errors < 10)
          fprintf(stderr, "%s rm%d: a=%08X b=%08X c=%08X got %08X %02X want %08X %02X\n", op,
                  rm, e.a, e.b, e.c, dut->y_o, dut->fl_o, e.y, e.fl);
        errors++;
      }
    }
  }
  printf("%s %d %ld %ld\n", op, rm, n, errors);
  delete dut;
  return errors ? 1 : 0;
}
