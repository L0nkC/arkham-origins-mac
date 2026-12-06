// Arkham Origins: recompiled guest DLLs (msvcr100, PhysX 2.8, APEX) mapped next to the EXE.
//
// Each DLL was rebased offline (tools/origins/rebase_pe.py) to a fixed slot below the guest heap and
// translated at that address, so the loader only copies the rebased image to its ImageBase. Imports
// that name another guest module bind straight to that module's exports (EXE -> msvcr100 especially:
// there must be one CRT, never host CRT shims for some callers and the guest CRT for others).
// Every other import goes through the host shims, exactly like the EXE's.
//
// Code for each module comes from its own generated table (gm_<id>_fn_*), which registers itself from a
// constructor: a module whose translation is not linked still loads, and its code runs in the fallback.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include "shims.h"

typedef struct {
    const char *file;            // rebased file name (also the Windows module name)
    const char *sub;             // directory under Binaries\Win32 in the shipped game ("" = beside the EXE)
    uint32_t lo, hi;             // must match work/modules/modules.json
    const uint32_t *fn_addr; const GuestFn *fn_ptr; int fn_count;   // set by the module's table.c
    int state;                   // 0 unmapped, 1 mapped+bound, 2 DllMain done
    uint32_t text_lo, text_hi;
    const char *table;           // emit.py --table-prefix of its translation
} GuestModule;

#define MOD(file, sub, lo, hi, id) { file, sub, lo, hi, NULL, NULL, 0, 0, 0, 0, "gm_" #id }
static GuestModule mods[] = {
    MOD("msvcr100.dll", "Microsoft.VC100.CRT\\", 0x10000000u, 0x100be000u, msvcr100),
    MOD("PhysXLoader.dll", "", 0x100c0000u, 0x100d1000u, physxloader),
    MOD("PhysXCore.dll", "", 0x100e0000u, 0x1050b000u, physxcore),
    MOD("PhysXCooking.dll", "", 0x10510000u, 0x10574000u, physxcooking),
    MOD("PhysXDevice.dll", "", 0x10580000u, 0x10590000u, physxdevice),
    MOD("NxCharacter.dll", "", 0x10590000u, 0x105ad000u, nxcharacter),
    MOD("PhysXExtensions.dll", "", 0x105b0000u, 0x105d9000u, physxextensions),
    MOD("ApexFrameworkCHECKED_x86.dll", "", 0x105e0000u, 0x10738000u, apexframeworkchecked_x86),
    MOD("APEX_Framework_Legacy_x86.dll", "", 0x10740000u, 0x1078c000u, apex_framework_legacy_x86),
    MOD("APEX_LegacyCHECKED_x86.dll", "", 0x10790000u, 0x10a29000u, apex_legacychecked_x86),
    MOD("APEX_ClothingCHECKED_x86.dll", "", 0x10a30000u, 0x10bc5000u, apex_clothingchecked_x86),
    MOD("APEX_DestructibleCHECKED_x86.dll", "", 0x10bd0000u, 0x10d5b000u, apex_destructiblechecked_x86),
    MOD("APEX_ParticlesCHECKED_x86.dll", "", 0x10d60000u, 0x11262000u, apex_particleschecked_x86),
    MOD("APEX_TurbulenceFSCHECKED_x86.dll", "", 0x11270000u, 0x114d2000u, apex_turbulencefschecked_x86),
    MOD("common.dll", "", 0x114e0000u, 0x11549000u, common),    // GOG's Steam API on Galaxy (galaxy.c)
    MOD("GFSDK_SSAO.win32.dll", "", 0x11550000u, 0x11576000u, gfsdk_ssao_win32),            // NVIDIA HBAO+
    MOD("GFSDK_ShadowLib.win32.dll", "", 0x11580000u, 0x11861000u, gfsdk_shadowlib_win32),  // NVIDIA ShadowLib
};
#define NGM ((int)(sizeof mods / sizeof *mods))
// Diagnostics: ORIGINS_INTERP_MODULES="apex_destructiblechecked_x86,physxcore" (table ids without "gm_", or
// "all") leaves those modules' translations unregistered, so their code runs in the interpreter (A/B tests).
static int interp_forced(const char *prefix) {
    const char *e = getenv("ORIGINS_INTERP_MODULES"), *id = prefix + 3;
    if (!e || !*e) return 0;
    if (!strcmp(e, "all")) return 1;
    size_t n = strlen(id);
    for (const char *p = e; (p = strstr(p, id)); p += n)
        if ((p == e || p[-1] == ',') && (p[n] == 0 || p[n] == ',')) return 1;
    return 0;
}

void rt_register_module_table(const char *prefix, const uint32_t *addr, const GuestFn *ptr, int count) {
    if (interp_forced(prefix)) { fprintf(stderr, "[modules] %s: translation disabled, interpreting\n", prefix); return; }
    for (int i = 0; i < NGM; i++)
        if (!strcmp(mods[i].table, prefix)) { mods[i].fn_addr = addr; mods[i].fn_ptr = ptr; mods[i].fn_count = count; return; }
    fprintf(stderr, "[modules] translation table %s matches no guest module\n", prefix);
}

int gheap_reserve_fixed(uint32_t lo, uint32_t hi);
void host_va_reserve(uint32_t lo, uint32_t hi);
void host_bind_imports(uint32_t base);
int host_run_guest(CPU *c, uint32_t entry);
static const char *exe_dir;

static int find_by_name(const char *name) {
    const char *b = name;
    for (const char *p = name; *p; p++) if (*p == '\\' || *p == '/') b = p + 1;
    size_t n = strlen(b);
    for (int i = 0; i < NGM; i++) {
        size_t m = strlen(mods[i].file);
        if (!strcasecmp(b, mods[i].file)) return i;
        if (n == m - 4 && !strncasecmp(b, mods[i].file, n)) return i;   // name without ".dll"
    }
    return -1;
}
static int find_by_base(uint32_t h) { for (int i = 0; i < NGM; i++) if (mods[i].state && mods[i].lo == h) return i; return -1; }

// ---- mapping ------------------------------------------------------------------------------------
static int map_module(int i) {
    GuestModule *g = &mods[i];
    char path[1024];
    const char *dir = getenv("ORIGINS_MODULES_DIR");
    if (dir) snprintf(path, sizeof path, "%s/%s", dir, g->file);
    else snprintf(path, sizeof path, "%s/recomp/%s", exe_dir ? exe_dir : ".", g->file);
    FILE *f = fopen(path, "rb");
    if (!f) {
        static int steam_noted;                    // a Steam install has no common.dll: steam_origins.c serves the Steam API
        if (strcasecmp(g->file, "common.dll")) fprintf(stderr, "[modules] %s: cannot open %s\n", g->file, path);
        else if (!steam_noted++) fprintf(stderr, "[modules] common.dll not present (Steam version): host Steam API used\n");
        return 0;
    }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *d = malloc((size_t)n);
    if (fread(d, 1, (size_t)n, f) != (size_t)n) { fclose(f); free(d); return 0; }
    fclose(f);
    uint32_t pe, base, soi, soh; uint16_t nsec, osz;
    memcpy(&pe, d + 0x3C, 4); memcpy(&nsec, d + pe + 6, 2); memcpy(&osz, d + pe + 20, 2);
    memcpy(&base, d + pe + 24 + 28, 4); memcpy(&soi, d + pe + 24 + 56, 4); memcpy(&soh, d + pe + 24 + 60, 4);
    if (base != g->lo || base + soi > g->hi + 0x10000u) {
        fprintf(stderr, "[modules] %s: ImageBase %#x/size %#x does not match the translated slot %#x-%#x "
                        "(use work/modules/rebased)\n", g->file, base, soi, g->lo, g->hi);
        free(d); return 0;
    }
    if (!gheap_reserve_fixed(g->lo, g->hi)) fprintf(stderr, "[modules] %s: range already in use?\n", g->file);
    host_va_reserve(g->lo, g->hi);
    memcpy(MEM + base, d, soh);
    g->text_lo = 0xFFFFFFFFu; g->text_hi = 0;
    for (int s = 0; s < nsec; s++) {
        uint8_t *h = d + pe + 24 + osz + 40 * s;
        uint32_t vs, va, rs, rp, ch;
        memcpy(&vs, h + 8, 4); memcpy(&va, h + 12, 4); memcpy(&rs, h + 16, 4); memcpy(&rp, h + 20, 4); memcpy(&ch, h + 36, 4);
        uint32_t take = rs < vs || !vs ? rs : vs;
        if (take) memcpy(MEM + base + va, d + rp, take);
        if (ch & 0x20000000u) {                    // IMAGE_SCN_MEM_EXECUTE
            if (base + va < g->text_lo) g->text_lo = base + va;
            if (base + va + (vs ? vs : rs) > g->text_hi) g->text_hi = base + va + (vs ? vs : rs);
        }
    }
    uint32_t tls; memcpy(&tls, d + pe + 24 + 96 + 9 * 8, 4);
    if (tls) host_tls_add(base, tls, g->file);    // mapped before the first guest thread starts
    free(d);
    g->state = 1;
    fprintf(stderr, "[modules] mapped %s @%#x (%d translated functions)\n", g->file, base,
            g->fn_count);
    host_bind_imports(base);                       // may map further guest modules (recursive)
    return 1;
}

// ---- exports ------------------------------------------------------------------------------------
static uint32_t export_lookup(int i, const char *name, uint32_t ordinal, int depth) {
    uint32_t base = mods[i].lo, pe = base + G32(base + 0x3C);
    uint32_t rva = G32(pe + 24 + 96), size = G32(pe + 24 + 100);
    if (!rva) return 0;
    uint32_t ed = base + rva, obase = G32(ed + 16), nfn = G32(ed + 20), nnames = G32(ed + 24);
    uint32_t fns = base + G32(ed + 28), names = base + G32(ed + 32), ords = base + G32(ed + 36);
    uint32_t idx = 0xFFFFFFFFu;
    if (name) {
        uint32_t lo = 0, hi = nnames;              // export names are sorted
        while (lo < hi) {
            uint32_t mid = (lo + hi) / 2;
            int r = strcmp((const char *)MEM + base + G32(names + 4 * mid), name);
            if (!r) { uint16_t o; memcpy(&o, MEM + ords + 2 * mid, 2); idx = o; break; }
            if (r < 0) lo = mid + 1; else hi = mid;
        }
    } else if (ordinal >= obase && ordinal - obase < nfn) idx = ordinal - obase;
    if (idx == 0xFFFFFFFFu || idx >= nfn) return 0;
    uint32_t f = G32(fns + 4 * idx);
    if (!f) return 0;
    if (f >= rva && f < rva + size) {              // forwarder "DLL.Name" or "DLL.#ord"
        char fwd[256]; snprintf(fwd, sizeof fwd, "%s", (const char *)MEM + base + f);
        char *dot = strchr(fwd, '.'); if (!dot || depth > 4) return 0;
        *dot = 0;
        int j = find_by_name(fwd);
        if (j < 0) { fprintf(stderr, "[modules] forwarder %s.%s to a non-guest module\n", fwd, dot + 1); return 0; }
        if (!mods[j].state && !map_module(j)) return 0;
        return dot[1] == '#' ? export_lookup(j, NULL, (uint32_t)atoi(dot + 2), depth + 1)
                             : export_lookup(j, dot + 1, 0, depth + 1);
    }
    return base + f;
}

// Escape hatch, read once per launch: ~/Library/Logs/ArkhamOrigins/no-nvidia-libs present -> NVIDIA's HBAO+ and
// ShadowLib are not loaded (their imports go to the host stubs) and their options are held at Normal (shims_origins.c).
int origins_nv_disabled(void) {
    static int v = -1;
    if (v < 0) {
        const char *home = getenv("HOME"); char p[1024];
        snprintf(p, sizeof p, "%s/Library/Logs/ArkhamOrigins/no-nvidia-libs", home ? home : "/tmp");
        FILE *f = fopen(p, "r"); v = f != NULL; if (f) fclose(f);
        if (v) fprintf(stderr, "[modules] no-nvidia-libs present: HBAO+ and ShadowLib disabled\n");
    }
    return v;
}
// ~/Library/Logs/ArkhamOrigins/host-steam-api present -> GOG's common.dll is not loaded and the Steam API comes
// from the host (steam_origins.c), as on a Steam install: lets that path be tested on GOG.
static int host_steam_forced(void) {
    static int v = -1;
    if (v < 0) {
        const char *home = getenv("HOME"); char p[1024];
        snprintf(p, sizeof p, "%s/Library/Logs/ArkhamOrigins/host-steam-api", home ? home : "/tmp");
        FILE *f = fopen(p, "r"); v = f != NULL; if (f) fclose(f);
        if (v) fprintf(stderr, "[modules] host-steam-api present: common.dll not loaded, host Steam API used\n");
    }
    return v;
}
static int nv_blocked(int i) {
    if (!strcasecmp(mods[i].file, "common.dll")) return host_steam_forced();
    return !strncasecmp(mods[i].file, "GFSDK_", 6) && origins_nv_disabled();
}
// Called by the import binder for every (dll, name). Returns 1 and the address when `dll` is a guest
// module; 0 sends the import to the host shims.
int guest_module_resolve(const char *dll, const char *name, uint32_t *out) {
    int i = find_by_name(dll);
    if (i < 0 || nv_blocked(i)) return 0;
    if (!mods[i].state && !map_module(i)) return 0;
    uint32_t a = name[0] == '#' ? export_lookup(i, NULL, (uint32_t)atoi(name + 1), 0) : export_lookup(i, name, 0, 0);
    if (!a) fprintf(stderr, "[modules] %s has no export %s\n", mods[i].file, name);
    *out = a;
    return 1;
}

// ---- DllMain ------------------------------------------------------------------------------------
static void run_dllmain(CPU *c, int i) {
    GuestModule *g = &mods[i];
    if (g->state != 1) return;
    g->state = 2;
    uint32_t base = g->lo, pe = base + G32(base + 0x3C), ep = G32(pe + 24 + 16);
    if (!ep) return;
    // dependencies first: a module's DllMain may call into the modules it imports
    uint32_t imp = G32(pe + 24 + 96 + 8);
    for (uint32_t d = imp ? base + imp : 0; d && G32(d + 12); d += 20) {
        int j = find_by_name((const char *)MEM + base + G32(d + 12));
        if (j >= 0) run_dllmain(c, j);
    }
    uint32_t esp = REG(c, R_ESP), sp = (esp - 64) & ~15u;
    P32(sp, HOST_EXIT_THUNK); P32(sp + 4, base); P32(sp + 8, 1 /* DLL_PROCESS_ATTACH */); P32(sp + 12, 0);
    SETREG(c, R_ESP, sp);
    uint32_t eax_save = REG(c, R_EAX), ecx = REG(c, R_ECX), edx = REG(c, R_EDX);
    int rc = host_run_guest(c, base + ep);
    uint32_t ok = REG(c, R_EAX);
    SETREG(c, R_ESP, esp); SETREG(c, R_EAX, eax_save); SETREG(c, R_ECX, ecx); SETREG(c, R_EDX, edx);
    fprintf(stderr, "[modules] DllMain(%s, PROCESS_ATTACH) -> %u%s\n", g->file, ok, rc ? " (trapped)" : "");
    if (rc || !ok) { fprintf(stderr, "[modules] %s failed to initialise\n", g->file); exit(3); }
}
// Before the EXE entry point: every module mapped by the EXE's static imports.
void guest_modules_attach(CPU *c) { for (int i = 0; i < NGM; i++) if (mods[i].state == 1) run_dllmain(c, i); }
void guest_modules_set_exe(const char *exe_path) {
    static char d[1024];
    snprintf(d, sizeof d, "%s", exe_path);
    char *s = strrchr(d, '/'); if (s) *s = 0; else snprintf(d, sizeof d, ".");
    exe_dir = d;
}

// ---- kernel32 hooks -----------------------------------------------------------------------------
// handle for GetModuleHandle (load=0) or LoadLibrary (load=1); 0 when `name` is not a guest module
uint32_t guest_module_handle(CPU *c, const char *name, int load) {
    int i = find_by_name(name);
    if (i < 0 || nv_blocked(i)) return 0;
    if (!mods[i].state) {
        if (!load || !map_module(i)) return 0;
    }
    if (load && c) run_dllmain(c, i);              // also any module it pulled in, through its imports
    if (load && c) for (int j = 0; j < NGM; j++) if (mods[j].state == 1) run_dllmain(c, j);
    return mods[i].lo;
}
int guest_module_getproc(uint32_t h, uint32_t pn, uint32_t *out) {
    int i = find_by_base(h);
    if (i < 0) return 0;
    *out = pn < 0x10000 ? export_lookup(i, NULL, pn, 0) : export_lookup(i, GSTR(pn), 0, 0);
    return 1;
}
// Windows path of a guest module handle (NULL when `h` is not one)
const char *guest_module_path(uint32_t h, const char *exe_win_dir) {
    int i = find_by_base(h);
    if (i < 0) return NULL;
    static _Thread_local char p[512];
    snprintf(p, sizeof p, "%s\\%s%s", exe_win_dir, mods[i].sub, mods[i].file);
    return p;
}
// Unicorn fallback: is `a` inside some guest module's executable sections?
int guest_module_text(uint32_t a) {
    for (int i = 0; i < NGM; i++) if (mods[i].state && a >= mods[i].text_lo && a < mods[i].text_hi) return 1;
    return 0;
}
// rt_dispatch: translated function at `a` in a guest module, or NULL
// Indirect (virtual) calls into the DLLs look their target up here on every call. One open-addressing hash
// over all registered module functions, built on first use (the tables register from constructors, before
// main), replaces a module scan plus a binary search per call.
typedef struct { uint32_t addr; GuestFn fn; } ModSlot;
static ModSlot *mod_hash;
static uint32_t mod_hash_mask;
static inline uint32_t mod_hash_of(uint32_t a) { return (a * 0x9E3779B1u) >> 7; }
static void mod_hash_build(void) {
    size_t total = 0;
    for (int i = 0; i < NGM; i++) if (mods[i].fn_addr) total += (size_t)mods[i].fn_count;
    uint32_t cap = 1024; while (cap < 2 * total) cap <<= 1;
    ModSlot *t = calloc(cap, sizeof *t);
    for (int i = 0; i < NGM; i++)
        for (int k = 0; mods[i].fn_addr && k < mods[i].fn_count; k++) {
            uint32_t h = mod_hash_of(mods[i].fn_addr[k]) & (cap - 1);
            while (t[h].fn) h = (h + 1) & (cap - 1);
            t[h].addr = mods[i].fn_addr[k]; t[h].fn = mods[i].fn_ptr[k];
        }
    mod_hash_mask = cap - 1;
    if (!__sync_bool_compare_and_swap(&mod_hash, NULL, t)) free(t);
}
GuestFn rt_module_fn(uint32_t a) {
    if (a < mods[0].lo || a >= mods[NGM - 1].hi) return NULL;        // mods[] is in address order
    ModSlot *t = __atomic_load_n(&mod_hash, __ATOMIC_ACQUIRE);
    if (__builtin_expect(!t, 0)) { mod_hash_build(); t = __atomic_load_n(&mod_hash, __ATOMIC_ACQUIRE); }
    for (uint32_t h = mod_hash_of(a) & mod_hash_mask;; h = (h + 1) & mod_hash_mask) {
        if (t[h].addr == a && t[h].fn) return t[h].fn;
        if (!t[h].fn) return NULL;
    }
}
