/* scalar_kernels.c - The MGPU integer kernels as single-thread loops for one scalar core
 * (PicoRV32 baseline, tools/baselines/run.sh). Same sizes and arithmetic as tools/mgpulib.py:
 * saxpy_i n = 4096, matmul_i 16 x 16, matadd_i n = 256, alu_long 64 threads x 1024 iterations,
 * mandelbrot_i 64 x 48 (64 iterations), matmul_t 64 x 64 (as a plain loop: the memory answers in
 * one cycle). A write to MARK records the cycle count in the test bench; the checksum of all
 * outputs is 0x6877215f (the same data in a Python model). */
#include <stdint.h>
#define MARK (*(volatile uint32_t *)0x10000000)
#define SUM  (*(volatile uint32_t *)0x10000004)

static int32_t x[4096], y[4096], ma[256], mb[256], mc[256], aa[256], ab[256], ac[256];
static int32_t la[4096], lb[4096], lc[4096];
static uint32_t alu_out[64];
static uint8_t mand[64 * 48];

__attribute__((noinline)) static void saxpy(int32_t a, const int32_t *x, int32_t *y, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++)
        y[i] = a * x[i] + y[i];
}

__attribute__((noinline)) static void matmul(const int32_t *a, const int32_t *b, int32_t *c,
                                              uint32_t log2n)
{
    uint32_t n = 1u << log2n;
    for (uint32_t i = 0; i < n; i++)
        for (uint32_t j = 0; j < n; j++) {
            int32_t acc = 0;
            for (uint32_t k = 0; k < n; k++)
                acc += a[i * n + k] * b[k * n + j];
            c[i * n + j] = acc;
        }
}

__attribute__((noinline)) static void matadd(const int32_t *a, const int32_t *b, int32_t *c,
                                              uint32_t n)
{
    for (uint32_t i = 0; i < n; i++)
        c[i] = a[i] + b[i];
}

__attribute__((noinline)) static void alu_long(uint32_t *out, uint32_t threads, uint32_t iters)
{
    for (uint32_t t = 0; t < threads; t++) {
        uint32_t x = t, y = 0x9E3779B9u, z = t ^ 0x5bd1e995u;
        for (uint32_t k = iters; k != 0; k--) {
            x = (x << 3) ^ (x >> 5) ^ y;
            y = y + (z | 0x11u);
            z = (z ^ x) - (y >> 7);
        }
        out[t] = x ^ y ^ z;
    }
}

__attribute__((noinline)) static void mandelbrot(uint8_t *out, int32_t x0, int32_t y0, int32_t dx,
                                                  int32_t dy, uint32_t log2w, uint32_t npix,
                                                  uint32_t max_iter)
{
    for (uint32_t i = 0; i < npix; i++) {
        int32_t cx = x0 + (int32_t)(i & ((1u << log2w) - 1)) * dx;
        int32_t cy = y0 + (int32_t)(i >> log2w) * dy;
        int32_t x = 0, y = 0;
        uint32_t it = 0;
        while (it < max_iter) {
            int32_t x2 = (x * x) >> 12, y2 = (y * y) >> 12;
            if (x2 + y2 > (4 << 12))
                break;
            y = ((x * y) >> 11) + cy;
            x = x2 - y2 + cx;
            it++;
        }
        out[i] = (uint8_t)it;
    }
}

static uint32_t s = 1;
static int32_t rnd(void) { s = s * 1664525u + 1013904223u; return (int32_t)(s >> 12) - (1 << 19); }

int main(void)
{
    for (int i = 0; i < 4096; i++) { x[i] = rnd(); y[i] = rnd(); }
    for (int i = 0; i < 256; i++) { ma[i] = rnd() >> 13; mb[i] = rnd() >> 13; aa[i] = rnd(); ab[i] = rnd(); }
    for (int i = 0; i < 4096; i++) { la[i] = rnd() >> 13; lb[i] = rnd() >> 13; }
    uint32_t sum = 0;
    MARK = 1; saxpy(-777, x, y, 4096);
    MARK = 2; matmul(ma, mb, mc, 4);
    MARK = 3; matadd(aa, ab, ac, 256);
    MARK = 4; alu_long(alu_out, 64, 1024);
    MARK = 5; mandelbrot(mand, -2 * 4096, -5120, 10240 / 64, 10240 / 48, 6, 64 * 48, 64);
    MARK = 6; matmul(la, lb, lc, 6);
    MARK = 7;
    for (int i = 0; i < 4096; i++) sum += (uint32_t)y[i];
    for (int i = 0; i < 256; i++) sum += (uint32_t)mc[i] * 3u + (uint32_t)ac[i];
    for (int i = 0; i < 64; i++) sum += alu_out[i] * 5u;
    for (int i = 0; i < 64 * 48; i++) sum += (uint32_t)mand[i] * 7u;
    for (int i = 0; i < 4096; i++) sum += (uint32_t)lc[i] * 11u;
    SUM = sum;
    for (;;) ;
}
