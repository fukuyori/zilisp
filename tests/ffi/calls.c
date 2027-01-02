/* tests/language/eval/ffi.lisp と ffi-memory-call.lisp から呼び出す。 */
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#define API __declspec(dllexport)
#else
#include <errno.h>
#define API __attribute__((visibility("default")))
#endif

/* 引数を入れ替えると結果が変わるように、位置で重みを付ける。 */
#define WEIGHTED (a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h + \
                  9*i + 10*j + 11*k + 12*l + 13*m + 14*n + 15*o + 16*p)

API int integers(int a, int b, int c, int d, int e, int f, int g, int h,
                 int i, int j, int k, int l, int m, int n, int o, int p) {
    return WEIGHTED;
}

/* macOS では後半の float がスタックに 4 バイト間隔で並ぶ。 */
API double reals(double a, double b, double c, double d, double e, double f,
                 double g, double h, float i, float j, float k, float l,
                 float m, float n, float o, float p) {
    return WEIGHTED;
}

API double mixed(float a, int b, double c, int d, double e, int f,
                 float g, int h, double i, int j, double k, int l,
                 float m, int n, double o, int p) {
    return WEIGHTED;
}

/* AArch64 では i 以降の整数だけがスタックに渡る。 */
API float packed(int a, int b, int c, int d, int e, int f, int g, int h,
                 int8_t i, int16_t j, int32_t k, float l,
                 int8_t m, int16_t n, int32_t o, float p) {
    return WEIGHTED;
}

API int8_t small(int8_t x) { return x; }
API int16_t short_int(int16_t x) { return x; }
API int64_t signed64(int64_t x) { return x; }
API uint64_t unsigned64(uint64_t x) { return x; }
API unsigned int unsigned_int(unsigned int x) { return x; }
API unsigned long long_sum(long x, unsigned long y) { return x + y; }
API size_t sizes(uint8_t a, uint16_t b, uint32_t c, size_t d) {
    return (size_t)a + b + c + d;
}
API int negate(int x) { return !x; }
API void *identity_pointer(void *p) { return p; }

API uint8_t exchange_byte(uint8_t *p, uint8_t value) {
    uint8_t old = *p;
    *p = value;
    return old;
}

/* Lisp では下位 8 ビットを int8 として取り出す。上位には意図的に別の値を置く。 */
API uint64_t dirty(void) { return UINT64_C(0x123456789abcde81); }

/* 引数の複製は呼び出し後に無効になるので、戻すのは静的な配列のポインタ。 */
static const char utf8[] = "日本🍋";
static const uint16_t utf16[] = {0x65e5, 0x672c, 0xd83c, 0xdf4b, 0};

API const char *narrow(const char *s) {
    return strcmp(s, utf8) == 0 ? utf8 : NULL;
}
API const uint16_t *wide(const uint16_t *s) {
    for (size_t i = 0; i < sizeof(utf16) / sizeof(*utf16); ++i)
        if (s[i] != utf16[i]) return NULL;
    return utf16;
}

API void set_error_code(const char *a, const uint16_t *b, int code) {
    int value = narrow(a) && wide(b) ? code : 0;
#ifdef _WIN32
    SetLastError((DWORD)value);
#else
    errno = value;
#endif
}
