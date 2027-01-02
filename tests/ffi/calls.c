/* tests/language/eval/ffi*.lisp から呼び出す。 */
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#define API __declspec(dllexport)
#else
#include <errno.h>
#include <pthread.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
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

/* コールバック。上位ビットの広げ方と、引数を変換する途中の GC も確かめる。 */
API double callback_mixed(double (*fn)(float, int8_t, double, uint64_t,
                                       int16_t, float, double, const char *)) {
    return fn(1.5f, -127, 3.25, UINT64_MAX, -2345, 6.75f, 7.125, utf8);
}

API float callback_reals(float (*fn)(float, double, float, double,
                                     float, double, float, double)) {
    return fn(1.5f, 2.5, 3.5f, 4.5, 5.5f, 6.5, 7.5f, 8.5);
}

API int callback_integers(int8_t (*fn)(int64_t, uint32_t, int, int,
                                       long, unsigned long, int8_t, uint16_t)) {
    return fn(INT64_MIN, UINT32_MAX, 0, -1, -5, 6, -7, 65535);
}

API uint64_t callback_handle(uint64_t (*fn)(uint64_t), uint64_t handle) {
    return fn(handle);
}

API void *callback_pointer(void *(*fn)(void *), void *p) { return fn(p); }
API void callback_void(void (*fn)(void)) { fn(); }

typedef int (*callback)(void);
static callback saved;
API void remember_callback(callback fn) { saved = fn; }
API int run_saved(void) { return saved(); }
API int run_callback(callback fn) { return fn(); }

/* 異常が起きたときに C に戻ったか、2 回とも 0 を受け取ったかを後から調べる。 */
static int both_zero;
API void run_twice(callback fn) {
    both_zero = 0;
    int first = fn();
    int second = fn();
    both_zero = first == 0 && second == 0;
}
API void run_two_reals(float (*first)(void), double (*second)(void)) {
    both_zero = 0;
    float a = first();
    double b = second();
    both_zero = a == 0.0f && b == 0.0;
}
API int returned_zero(void) { return both_zero; }

/* 試験で動いている処理系そのものを子として起動する。Linux の /proc/self/exe は
   exec 時にも同じ実行ファイルを指す。Windows だけ UTF-16 を返す。 */
API const void *test_executable(void) {
#ifdef _WIN32
    static WCHAR path[32768];
    DWORD n = GetModuleFileNameW(NULL, path, 32768);
    return n > 0 && n < 32768 ? path : NULL;
#elif defined(__APPLE__)
    static char path[4096];
    uint32_t n = sizeof(path);
    return _NSGetExecutablePath(path, &n) == 0 ? path : NULL;
#else
    return "/proc/self/exe";
#endif
}

#ifdef _WIN32
static DWORD WINAPI from_thread(void *arg) {
    (*(callback *)arg)();
    return 0;
}
API void other_thread(callback fn) {
    HANDLE thread = CreateThread(NULL, 0, from_thread, &fn, 0, NULL);
    if (!thread) return;
    WaitForSingleObject(thread, INFINITE);
    CloseHandle(thread);
}
#else
static void *from_thread(void *arg) {
    (*(callback *)arg)();
    return NULL;
}
API void other_thread(callback fn) {
    pthread_t thread;
    if (pthread_create(&thread, NULL, from_thread, &fn) == 0)
        pthread_join(thread, NULL);
}
#endif
