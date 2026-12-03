// fpsimple_tb.cpp - Harness for mgpu_fpsimple (Verilator).
//
// Usage: testfloat_gen f32_eq | fpsimple_tb eq 0       (also lt with f32_lt, le with f32_le)
//        testfloat_gen f32_eq | fpsimple_tb minmax 0   (the operand pairs only: fmin, fmax,
//                                                       fsgnj, fsgnjn, fsgnjx, fclass against
//                                                       the C reference below)
// Output: one line "op rm vectors errors"; the first mismatches go to stderr.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include "Vmgpu_fpsimple.h"
#include "verilated.h"

static bool is_nan(uint32_t x) { return (x & 0x7F800000u) == 0x7F800000u && (x & 0x7FFFFFu); }
static bool is_snan(uint32_t x) { return is_nan(x) && !(x & 0x400000u); }

// a < b in the total order of fmin/fmax (-0 < +0), for non-NaN values.
static bool lt_total(uint32_t a, uint32_t b) {
  bool sa = a >> 31, sb = b >> 31;
  uint32_t ma = a & 0x7FFFFFFFu, mb = b & 0x7FFFFFFFu;
  if (sa != sb) return sa;
  return sa ? ma > mb : ma < mb;
}

static uint32_t minmax_ref(uint32_t a, uint32_t b, bool max, uint32_t &nv) {
  nv = is_snan(a) || is_snan(b);
  if (is_nan(a) && is_nan(b)) return 0x7FC00000u;
  if (is_nan(a)) return b;
  if (is_nan(b)) return a;
  return (lt_total(a, b) != max) ? a : b;
}

static uint32_t class_ref(uint32_t a) {
  uint32_t e = (a >> 23) & 0xFF, f = a & 0x7FFFFF, s = a >> 31;
  if (e == 0xFF) return f ? ((f & 0x400000) ? 1u << 9 : 1u << 8) : (s ? 1u : 1u << 7);
  if (e == 0) return f ? (s ? 1u << 2 : 1u << 5) : (s ? 1u << 3 : 1u << 4);
  return s ? 1u << 1 : 1u << 6;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 3) { fprintf(stderr, "usage: fpsimple_tb op rm\n"); return 2; }
  const char *op = argv[1];
  Vmgpu_fpsimple *dut = new Vmgpu_fpsimple;
  long n = 0, errors = 0;
  char line[256];
  auto check = [&](const char *what, uint32_t a, uint32_t b, int f5, int f3, uint32_t want,
                   uint32_t wnv) {
    dut->a_i = a;
    dut->b_i = b;
    dut->f5_i = f5;
    dut->f3_i = f3;
    dut->eval();
    n++;
    if (dut->y_o != want || dut->nv_o != wnv) {
      if (errors < 10)
        fprintf(stderr, "%s: a=%08X b=%08X got %08X %d want %08X %d\n", what, a, b, dut->y_o,
                dut->nv_o, want, wnv);
      errors++;
    }
  };
  while (fgets(line, sizeof line, stdin)) {
    char *p = line;
    uint32_t a = (uint32_t)strtoul(p, &p, 16);
    uint32_t b = (uint32_t)strtoul(p, &p, 16);
    uint32_t r = (uint32_t)strtoul(p, &p, 16);
    uint32_t fl = (uint32_t)strtoul(p, &p, 16);
    if (!strcmp(op, "eq")) check("feq", a, b, 0x14, 2, r, fl >> 4);
    else if (!strcmp(op, "lt")) check("flt", a, b, 0x14, 1, r, fl >> 4);
    else if (!strcmp(op, "le")) check("fle", a, b, 0x14, 0, r, fl >> 4);
    else {
      uint32_t nv;
      uint32_t y = minmax_ref(a, b, false, nv);
      check("fmin", a, b, 0x05, 0, y, nv);
      y = minmax_ref(a, b, true, nv);
      check("fmax", a, b, 0x05, 1, y, nv);
      check("fsgnj", a, b, 0x04, 0, (a & 0x7FFFFFFFu) | (b & 0x80000000u), 0);
      check("fsgnjn", a, b, 0x04, 1, (a & 0x7FFFFFFFu) | (~b & 0x80000000u), 0);
      check("fsgnjx", a, b, 0x04, 2, a ^ (b & 0x80000000u), 0);
      check("fclass", a, b, 0x1C, 1, class_ref(a), 0);
    }
  }
  printf("%s 0 %ld %ld\n", op, n, errors);
  delete dut;
  return errors ? 1 : 0;
}
