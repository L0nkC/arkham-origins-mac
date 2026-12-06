// Text, locale, time, system info and the remaining small kernel32 entry points.
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include "shims.h"

// code page 1252 is treated as Latin-1 (identical for the ASCII the engine uses)
SHIM(MultiByteToWideChar) {
    uint32_t src = ARG(c, 2); int32_t n = (int32_t)ARG(c, 3); uint32_t dst = ARG(c, 4); int32_t cap = (int32_t)ARG(c, 5);
    if (n < 0) n = (int32_t)strlen((char *)MEM + src) + 1;
    if (!cap) { RET(c, (uint32_t)n, 6); return; }
    int32_t k = n < cap ? n : cap;
    for (int32_t i = 0; i < k; i++) { uint16_t ch = MEM[src + i]; memcpy(MEM + dst + 2 * i, &ch, 2); }
    RET(c, (uint32_t)k, 6);
}
SHIM(WideCharToMultiByte) {
    uint32_t src = ARG(c, 2); int32_t n = (int32_t)ARG(c, 3); uint32_t dst = ARG(c, 4); int32_t cap = (int32_t)ARG(c, 5);
    if (n < 0) n = (int32_t)wlen(src) + 1;
    if (!cap) { RET(c, (uint32_t)n, 8); return; }
    int32_t k = n < cap ? n : cap;
    for (int32_t i = 0; i < k; i++) { uint16_t ch; memcpy(&ch, MEM + src + 2 * i, 2); MEM[dst + i] = ch < 256 ? (uint8_t)ch : '?'; }
    RET(c, (uint32_t)k, 8);
}
SHIM(lstrcatA) { strcat((char *)MEM + ARG(c, 0), (char *)MEM + ARG(c, 1)); RET(c, ARG(c, 0), 2); }
SHIM(lstrcpyA) { strcpy((char *)MEM + ARG(c, 0), (char *)MEM + ARG(c, 1)); RET(c, ARG(c, 0), 2); }
SHIM(lstrcmpA) { int r = strcmp((char *)MEM + ARG(c, 0), (char *)MEM + ARG(c, 1)); RET(c, r < 0 ? 0xFFFFFFFFu : r > 0, 2); }
SHIM(lstrcmpW) {
    uint32_t a = ARG(c, 0), b = ARG(c, 1), i = 0; int r = 0;
    for (;; i++) { uint16_t x, y; memcpy(&x, MEM + a + 2 * i, 2); memcpy(&y, MEM + b + 2 * i, 2); if (x != y || !x) { r = (int)x - (int)y; break; } }
    RET(c, r < 0 ? 0xFFFFFFFFu : r > 0, 2);
}

// LCMapString: only case mapping matters to the CRT (tolower/toupper tables)
SHIM(LCMapStringA) {
    uint32_t fl = ARG(c, 1), src = ARG(c, 2); int32_t n = (int32_t)ARG(c, 3); uint32_t dst = ARG(c, 4); int32_t cap = (int32_t)ARG(c, 5);
    if (n < 0) n = (int32_t)strlen((char *)MEM + src) + 1;
    if (!cap) { RET(c, (uint32_t)n, 6); return; }
    for (int32_t i = 0; i < n && i < cap; i++) { int ch = MEM[src + i]; MEM[dst + i] = (uint8_t)(fl & 0x100 ? tolower(ch) : fl & 0x200 ? toupper(ch) : ch); }
    RET(c, (uint32_t)(n < cap ? n : cap), 6);
}
SHIM(LCMapStringW) {
    uint32_t fl = ARG(c, 1), src = ARG(c, 2); int32_t n = (int32_t)ARG(c, 3); uint32_t dst = ARG(c, 4); int32_t cap = (int32_t)ARG(c, 5);
    if (n < 0) n = (int32_t)wlen(src) + 1;
    if (!cap) { RET(c, (uint32_t)n, 6); return; }
    for (int32_t i = 0; i < n && i < cap; i++) {
        uint16_t ch; memcpy(&ch, MEM + src + 2 * i, 2);
        if (ch < 128) ch = (uint16_t)(fl & 0x100 ? tolower(ch) : fl & 0x200 ? toupper(ch) : ch);
        memcpy(MEM + dst + 2 * i, &ch, 2);
    }
    RET(c, (uint32_t)(n < cap ? n : cap), 6);
}
SHIM(LCMapStringEx) {
    uint32_t fl = ARG(c, 1), src = ARG(c, 2); int32_t n = (int32_t)ARG(c, 3); uint32_t dst = ARG(c, 4); int32_t cap = (int32_t)ARG(c, 5);
    if (n < 0) n = (int32_t)wlen(src) + 1;
    if (!cap) { RET(c, (uint32_t)n, 9); return; }
    for (int32_t i = 0; i < n && i < cap; i++) {
        uint16_t ch; memcpy(&ch, MEM + src + 2 * i, 2);
        if (ch < 128) ch = (uint16_t)(fl & 0x100 ? tolower(ch) : fl & 0x200 ? toupper(ch) : ch);
        memcpy(MEM + dst + 2 * i, &ch, 2);
    }
    RET(c, (uint32_t)(n < cap ? n : cap), 9);
}
SHIM(CompareStringA) {
    uint32_t fl = ARG(c, 1); const char *a = (char *)MEM + ARG(c, 2), *b = (char *)MEM + ARG(c, 4);
    int32_t na = (int32_t)ARG(c, 3), nb = (int32_t)ARG(c, 5);
    if (na < 0) na = (int32_t)strlen(a); if (nb < 0) nb = (int32_t)strlen(b);
    int r = (fl & 1) ? strncasecmp(a, b, (size_t)(na < nb ? na : nb)) : strncmp(a, b, (size_t)(na < nb ? na : nb));
    if (!r) r = na - nb;
    RET(c, r < 0 ? 1 : r > 0 ? 3 : 2, 6);
}
SHIM(CompareStringW) {
    uint32_t a = ARG(c, 2), b = ARG(c, 4); int32_t na = (int32_t)ARG(c, 3), nb = (int32_t)ARG(c, 5);
    if (na < 0) na = (int32_t)wlen(a); if (nb < 0) nb = (int32_t)wlen(b);
    int r = 0;
    for (int32_t i = 0; !r && i < na && i < nb; i++) { uint16_t x, y; memcpy(&x, MEM + a + 2 * i, 2); memcpy(&y, MEM + b + 2 * i, 2); r = (int)x - (int)y; }
    if (!r) r = na - nb;
    RET(c, r < 0 ? 1 : r > 0 ? 3 : 2, 6);
}
// GetStringType: C1_* classification used to build the CRT ctype table
static uint16_t ctype1(int ch) {
    uint16_t t = 0;
    if (ch >= 'A' && ch <= 'Z') t |= 0x1 | 0x100;      // UPPER | ALPHA
    if (ch >= 'a' && ch <= 'z') t |= 0x2 | 0x100;      // LOWER | ALPHA
    if (ch >= '0' && ch <= '9') t |= 0x4;              // DIGIT
    if (ch == ' ' || (ch >= 9 && ch <= 13)) t |= 0x8;  // SPACE
    if (ch == ' ') t |= 0x40;                          // BLANK
    if (ch == '\t') t |= 0x40;
    if (ispunct(ch)) t |= 0x10;                        // PUNCT
    if (ch < 32 || ch == 127) t |= 0x20;               // CNTRL
    if (isxdigit(ch)) t |= 0x80;                       // XDIGIT
    return t;
}
SHIM(GetStringTypeA) {
    uint32_t src = ARG(c, 2); int32_t n = (int32_t)ARG(c, 3); uint32_t out = ARG(c, 4);
    if (n < 0) n = (int32_t)strlen((char *)MEM + src) + 1;
    for (int32_t i = 0; i < n; i++) { uint16_t t = ctype1(MEM[src + i]); memcpy(MEM + out + 2 * i, &t, 2); }
    RET(c, 1, 5);
}
SHIM(GetStringTypeW) {
    uint32_t src = ARG(c, 1); int32_t n = (int32_t)ARG(c, 2); uint32_t out = ARG(c, 3);
    if (n < 0) n = (int32_t)wlen(src) + 1;
    for (int32_t i = 0; i < n; i++) { uint16_t ch; memcpy(&ch, MEM + src + 2 * i, 2); uint16_t t = ch < 128 ? ctype1(ch) : 0x100; memcpy(MEM + out + 2 * i, &t, 2); }
    RET(c, 1, 4);
}
uint32_t origins_language_id(void) __attribute__((weak));        // shims_origins.c: the game's language setting
static uint32_t user_langid(void) {
    uint32_t id = origins_language_id ? origins_language_id() : 0x409;
    static int n; if (n++ < 4) fprintf(stderr, "[locale] GetUserDefaultLangID/LCID -> %#x\n", id);
    return id;
}
SHIM(GetUserDefaultLCID) { RET(c, user_langid(), 0); }
SHIM(GetUserDefaultLangID) { RET(c, user_langid(), 0); }
SHIM(IsValidLocale) { RET(c, 1, 2); }
SHIM(EnumSystemLocalesA) { RET(c, 1, 2); }
SHIM(EnumSystemLocalesW) { RET(c, 1, 2); }
SHIM(GetLocaleInfoA) {
    uint32_t type = ARG(c, 1) & 0xFFFF, buf = ARG(c, 2), n = ARG(c, 3);
    const char *v = type == 0x1004 ? "1252" : type == 0xB ? "437" : type == 0xE ? "." : type == 0xF ? "," : "";
    uint32_t l = (uint32_t)strlen(v) + 1;
    if (n) { if (n < l) l = n; memcpy(MEM + buf, v, l - 1); MEM[buf + l - 1] = 0; }
    RET(c, l, 4);
}
SHIM(GetLocaleInfoW) {
    uint32_t type = ARG(c, 1) & 0xFFFF, buf = ARG(c, 2), n = ARG(c, 3);
    const char *v = type == 0x1004 ? "1252" : type == 0xB ? "437" : "";
    uint32_t l = (uint32_t)strlen(v) + 1;
    if (n) { for (uint32_t i = 0; i < l && i < n; i++) { uint16_t ch = (uint8_t)v[i]; memcpy(MEM + buf + 2 * i, &ch, 2); } }
    RET(c, l, 4);
}
SHIM(GetConsoleCP) { RET(c, 437, 0); }
SHIM(GetConsoleOutputCP) { RET(c, 437, 0); }
SHIM(GetConsoleMode) { RET(c, 0, 2); }
SHIM(WriteConsoleA) { fwrite(MEM + ARG(c, 1), 1, ARG(c, 2), stderr); if (ARG(c, 3)) P32(ARG(c, 3), ARG(c, 2)); RET(c, 1, 5); }
SHIM(WriteConsoleW) { for (uint32_t i = 0; i < ARG(c, 2); i++) fputc(MEM[ARG(c, 1) + 2 * i], stderr); if (ARG(c, 3)) P32(ARG(c, 3), ARG(c, 2)); RET(c, 1, 5); }
SHIM(ReadConsoleW) { if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, 0, 5); }
SHIM(SetStdHandle) { RET(c, 1, 2); }
SHIM(SetEnvironmentVariableA) { RET(c, 1, 2); }
SHIM(SetEnvironmentVariableW) { RET(c, 1, 2); }
SHIM(ExpandEnvironmentStringsW) {
    uint32_t src = ARG(c, 0), dst = ARG(c, 1), n = ARG(c, 2);
    uint32_t l = wlen(src) + 1;
    if (dst && n >= l) memcpy(MEM + dst, MEM + src, 2 * l);
    RET(c, l, 3);
}

// ---- time --------------------------------------------------------------------------------------
static void put_systemtime(uint32_t p, struct tm *t, int ms) {
    uint16_t v[8] = {(uint16_t)(t->tm_year + 1900), (uint16_t)(t->tm_mon + 1), (uint16_t)t->tm_wday, (uint16_t)t->tm_mday,
                     (uint16_t)t->tm_hour, (uint16_t)t->tm_min, (uint16_t)t->tm_sec, (uint16_t)ms};
    memcpy(MEM + p, v, 16);
}
SHIM(GetLocalTime) { struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); struct tm t; localtime_r(&ts.tv_sec, &t); put_systemtime(ARG(c, 0), &t, (int)(ts.tv_nsec / 1000000)); RET(c, 0, 1); }
SHIM(GetSystemTime) { struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); struct tm t; gmtime_r(&ts.tv_sec, &t); put_systemtime(ARG(c, 0), &t, (int)(ts.tv_nsec / 1000000)); RET(c, 0, 1); }
SHIM(SystemTimeToFileTime) {
    uint16_t v[8]; memcpy(v, MEM + ARG(c, 0), 16);
    struct tm t = {0};
    t.tm_year = (int)v[0] - 1900; t.tm_mon = (int)v[1] - 1; t.tm_mday = (int)v[3];
    t.tm_hour = (int)v[4]; t.tm_min = (int)v[5]; t.tm_sec = (int)v[6];
    time_t s = timegm(&t);
    uint64_t ft = ((uint64_t)s + 11644473600ull) * 10000000ull + (uint64_t)v[7] * 10000ull;
    memcpy(MEM + ARG(c, 1), &ft, 8);
    RET(c, 1, 2);
}
SHIM(FileTimeToSystemTime) {
    uint64_t ft; memcpy(&ft, MEM + ARG(c, 0), 8);
    time_t s = (time_t)(ft / 10000000ull - 11644473600ull); struct tm t; gmtime_r(&s, &t);
    put_systemtime(ARG(c, 1), &t, (int)((ft / 10000) % 1000)); RET(c, 1, 2);
}
SHIM(FileTimeToLocalFileTime) {
    uint64_t ft; memcpy(&ft, MEM + ARG(c, 0), 8);
    time_t s = (time_t)(ft / 10000000ull - 11644473600ull); struct tm t; localtime_r(&s, &t);
    ft += (uint64_t)((int64_t)t.tm_gmtoff * 10000000ll); memcpy(MEM + ARG(c, 1), &ft, 8); RET(c, 1, 2);
}
SHIM(LocalFileTimeToFileTime) {
    uint64_t ft; memcpy(&ft, MEM + ARG(c, 0), 8);
    time_t s = (time_t)(ft / 10000000ull - 11644473600ull); struct tm t; localtime_r(&s, &t);
    ft -= (uint64_t)((int64_t)t.tm_gmtoff * 10000000ll); memcpy(MEM + ARG(c, 1), &ft, 8); RET(c, 1, 2);
}
static void read_or_now_tm(uint32_t st_ptr, struct tm *t) {
    if (st_ptr) {
        uint16_t v[8]; memcpy(v, MEM + st_ptr, 16);
        memset(t, 0, sizeof *t);
        t->tm_year = v[0] - 1900; t->tm_mon = v[1] - 1; t->tm_mday = v[3];
        t->tm_hour = v[4]; t->tm_min = v[5]; t->tm_sec = v[6];
    } else {
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); localtime_r(&ts.tv_sec, t);
    }
}
SHIM(GetDateFormatA) {
    struct tm t; read_or_now_tm(ARG(c, 2), &t);
    char s[64]; snprintf(s, sizeof s, "%02d/%02d/%04d", t.tm_mon + 1, t.tm_mday, t.tm_year + 1900);
    uint32_t buf = ARG(c, 4), n = ARG(c, 5), need = (uint32_t)strlen(s) + 1;
    if (!n) { RET(c, need, 6); return; }
    if (n < need) { SETERR(122); RET(c, 0, 6); return; }
    memcpy(MEM + buf, s, need); RET(c, need, 6);
}
SHIM(GetTimeFormatA) {
    struct tm t; read_or_now_tm(ARG(c, 2), &t);
    char s[64]; snprintf(s, sizeof s, "%02d:%02d:%02d", t.tm_hour, t.tm_min, t.tm_sec);
    uint32_t buf = ARG(c, 4), n = ARG(c, 5), need = (uint32_t)strlen(s) + 1;
    if (!n) { RET(c, need, 6); return; }
    if (n < need) { SETERR(122); RET(c, 0, 6); return; }
    memcpy(MEM + buf, s, need); RET(c, need, 6);
}
SHIM(GetComputerNameA) {
    uint32_t buf = ARG(c, 0), psz = ARG(c, 1);
    const char *nm = "ARKHAM-MAC";
    uint32_t len = (uint32_t)strlen(nm);
    if (!psz || G32(psz) <= len) { if (psz) P32(psz, len + 1); SETERR(111); RET(c, 0, 2); return; }
    memcpy(MEM + buf, nm, len + 1); P32(psz, len); RET(c, 1, 2);
}
SHIM(SystemTimeToTzSpecificLocalTime) { memcpy(MEM + ARG(c, 2), MEM + ARG(c, 1), 16); RET(c, 1, 3); }
SHIM(GetTimeZoneInformation) { memset(MEM + ARG(c, 0), 0, 172); RET(c, 0, 1); }

// ---- system ----------------------------------------------------------------------------------
SHIM(GetSystemInfo) {
    uint32_t p = ARG(c, 0); memset(MEM + p, 0, 36);
    P32(p + 4, 4096); P32(p + 8, 0x10000); P32(p + 12, 0x7FFEFFFF); P32(p + 16, 0xFF);
    P32(p + 20, 8);            // processors visible to the game (it sizes its job threads from this)
    P32(p + 24, 586); P32(p + 28, 0x10000); MEM[p + 32] = 6;
    RET(c, 0, 1);
}
SHIM(GlobalMemoryStatus) {
    uint32_t p = ARG(c, 0); P32(p, 32); P32(p + 4, 30);
    P32(p + 8, 0x7FFFFFFF); P32(p + 12, 0x7FFFFFFF); P32(p + 16, 0x7FFFFFFF); P32(p + 20, 0x7FFFFFFF);
    P32(p + 24, 0xFFFE0000u); P32(p + 28, 0xC0000000u); RET(c, 0, 1);
}
SHIM(GlobalMemoryStatusEx) {
    uint32_t p = ARG(c, 0); uint64_t big = 16ull << 30, va = 4ull << 30, avail = 3ull << 30;
    P32(p + 4, 30); memcpy(MEM + p + 8, &big, 8); memcpy(MEM + p + 16, &big, 8); memcpy(MEM + p + 24, &big, 8);
    memcpy(MEM + p + 32, &big, 8); memcpy(MEM + p + 40, &va, 8); memcpy(MEM + p + 48, &avail, 8); memset(MEM + p + 56, 0, 8);
    RET(c, 1, 1);
}
SHIM(LocalFree) { gfree(ARG(c, 0)); RET(c, 0, 1); }
SHIM(FormatMessageA) { uint32_t buf = ARG(c, 4); if (!(ARG(c, 0) & 0x100) && buf) { strcpy((char *)MEM + buf, "error"); } RET(c, 5, 7); }
SHIM(DebugBreak) { fprintf(stderr, "[host] DebugBreak\n"); RET(c, 0, 0); }
SHIM(RaiseException) {
    if (ARG(c, 0) == 0x406D1388u) {        // MS_VC_EXCEPTION: "set thread name" for a debugger
        uint32_t info = ARG(c, 3);         // THREADNAME_INFO {type, name*, threadId, flags}
        if (info && G32(info) == 0x1000 && G32(info + 4)) fprintf(stderr, "[host] thread %#x named \"%s\"\n", G32(info + 8), GSTR(G32(info + 4)));
        RET(c, 0, 4);                      // no debugger attached: the guest's __except swallows it
        return;
    }
    fprintf(stderr, "[host] RaiseException(code=%#x, flags=%#x, nargs=%u) — SEH dispatch not implemented yet\n", ARG(c, 0), ARG(c, 1), ARG(c, 2));
    if (ARG(c, 0) == 0xe06d7363u && ARG(c, 2) >= 3) {   // MSVC C++ throw: {magic, object, ThrowInfo}
        uint32_t args = ARG(c, 3), obj = G32(args + 4), ti = G32(args + 8);
        uint32_t cta = ti ? G32(ti + 12) : 0, n = cta ? G32(cta) : 0;
        for (uint32_t i = 0; i < n && i < 4; i++) {
            uint32_t ct = G32(cta + 4 + 4 * i), td = ct ? G32(ct + 4) : 0;
            if (td) fprintf(stderr, "[host]   C++ exception type %s\n", GSTR(td + 8));
        }
        extern void origins_cxx_throw(CPU *c, uint32_t obj, const char *type) __attribute__((weak));
        uint32_t ct0 = n ? G32(cta + 4) : 0, td0 = ct0 ? G32(ct0 + 4) : 0;
        if (origins_cxx_throw && td0) origins_cxx_throw(c, obj, GSTR(td0 + 8));   // longjmps if a catch handles it
        uint32_t what = obj ? G32(obj + 4) : 0;            // std::exception::what() string, when it is one
        if (what > 0x10000 && what < 0xf0000000u && MEM[what] >= 0x20 && MEM[what] < 0x7f) fprintf(stderr, "[host]   what(): %.300s\n", GSTR(what));
        extern void origins_report_fatal(void) __attribute__((weak));
        if (origins_report_fatal) origins_report_fatal();
    }
    rt_trap(c, TRAP_UNSUPPORTED, ARG(c, 0));
}
SHIM(RtlUnwind) { fprintf(stderr, "[host] RtlUnwind — not implemented yet\n"); rt_trap(c, TRAP_UNSUPPORTED, 0); }
SHIM(TerminateProcess) {
    fprintf(stderr, "[host] TerminateProcess(%#x) — guest stack (code-looking words):\n", ARG(c, 1));
    uint32_t sp = REG(c, R_ESP);
    for (int i = 0, shown = 0; i < 1024 && shown < 24; i++) {
        uint32_t v = G32(sp + 4 * (uint32_t)i);
        if (v >= 0x401000 && v < 0x1200000) { fprintf(stderr, "  [esp+%#x] %#x\n", 4 * i, v); shown++; }
    }
    rt_calltrace_dump();
    exit((int)ARG(c, 1));
}

SHIM_TABLE(text_shims,
    E(MultiByteToWideChar) E(WideCharToMultiByte) E(lstrcatA) E(lstrcpyA) E(lstrcmpA) E(lstrcmpW)
    E(LCMapStringA) E(LCMapStringW) E(LCMapStringEx)
    E(CompareStringA) E(CompareStringW) E(GetStringTypeA) E(GetStringTypeW) E(GetUserDefaultLCID) E(GetUserDefaultLangID)
    E(IsValidLocale) E(EnumSystemLocalesA) E(EnumSystemLocalesW) E(GetLocaleInfoA) E(GetLocaleInfoW) E(GetConsoleCP)
    E(GetConsoleOutputCP) E(GetConsoleMode) E(WriteConsoleA) E(WriteConsoleW) E(ReadConsoleW)
    E(SetStdHandle) E(SetEnvironmentVariableA) E(SetEnvironmentVariableW) E(ExpandEnvironmentStringsW)
    E(GetLocalTime) E(GetSystemTime) E(SystemTimeToFileTime) E(FileTimeToSystemTime)
    E(FileTimeToLocalFileTime) E(LocalFileTimeToFileTime) E(GetDateFormatA) E(GetTimeFormatA) E(GetComputerNameA)
    E(SystemTimeToTzSpecificLocalTime) E(GetTimeZoneInformation) E(GetSystemInfo)
    E(GlobalMemoryStatus) E(GlobalMemoryStatusEx) E(LocalFree) E(FormatMessageA) E(DebugBreak)
    E(RaiseException) E(RtlUnwind) E(TerminateProcess))
