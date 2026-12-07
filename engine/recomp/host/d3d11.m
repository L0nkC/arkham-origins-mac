// Direct3D 11 / DXGI runtime for UE3's D3D11Drv (Batman: Arkham Origins "DX11" mode).
//
// Every interface is a guest COM object whose vtable comes from gen/d3d11_methods.h (generated from
// MinGW's headers by tools/d3d11_table.py). Methods without an implementation here are generic stubs:
// they pop the right number of stack words, return S_OK / 0 (0.0 in ST(0) for FLOAT methods) and log
// their name the first time they run, so one session lists everything the game still needs.
//
// Milestone 1 (this file): device, DXGI and resource objects with real descriptors, and the immediate
// context's state tracking. Nothing is drawn yet; the Metal backend comes next, consuming D11Ctx.
//
// On by default in this build (shims_origins.c then also allows D3D11 in the engine settings and passes -d3d11);
// ORIGINS_D3D11=0 makes D3D11CreateDevice fail exactly as before, so the game keeps its D3D9 renderer.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <sys/stat.h>
#include <time.h>
#include "com.h"
#include "AODisplay.h"
#include "gen/d3d11_methods.h"
#include <float.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <MetalFX/MetalFX.h>
#import <ImageIO/ImageIO.h>
#include <unistd.h>
#include "AOSurface.h"
#include "dxbc2msl.h"
extern unsigned ao_output_width(void), ao_output_height(void);
extern int ao_graphics_upscaler(void);

// Metal backend (bottom of this file)
static void minit(void);
static void msurface(uint32_t w, uint32_t h);
static void mresize(uint32_t w, uint32_t h);
static void mpresent(uint32_t backbuffer);
static int pace_mode;
static void pace_wait(void);
static void mbuf_created(uint32_t b, uint32_t init);
static void mbuf_free_versions(uint32_t b);
static uint32_t mbuf_discard(uint32_t b);
int gpages_release(uint32_t p);
static void mbuf_dirty(uint32_t b);
static void mbuf_write(uint32_t b, uint32_t off, const void *p, uint32_t n);
static void mtex_created(uint32_t t, uint32_t init);
static void mtex_from_storage(uint32_t t, uint32_t sub);
static void mupdate_tex(uint32_t t, uint32_t sub, uint32_t box, uint32_t src, uint32_t pitch, uint32_t dpitch);
static void mcopy_resource(uint32_t dst, uint32_t src);
static void mcopy_region(uint32_t dst, uint32_t dsub, uint32_t x, uint32_t y, uint32_t z, uint32_t src, uint32_t ssub, uint32_t box);
static void mgenerate_mips(uint32_t srv);
static void mclear_rtv(uint32_t rtv, const float *c);
static void mquery_begin(uint32_t q);
static void mquery_end(uint32_t q);
static int mquery_get(uint32_t q, uint64_t *count);   // 1 = real result, 0 = not available (answer "visible")
static void mclear_dsv(uint32_t dsv, uint32_t flags, float z, uint8_t s);
static void mdraw(int indexed, uint32_t count, uint32_t inst, uint32_t start, int32_t basev, uint32_t start_inst);
static void mrelease(uint32_t o);

#define S_OK 0u
#define S_FALSE 1u
#define E_NOINTERFACE 0x80004002u
#define E_INVALIDARG 0x80070057u
#define E_NOTIMPL 0x80004001u
#define E_FAIL 0x80004005u
#define DXGI_ERROR_NOT_FOUND 0x887A0002u
#define DXGI_ERROR_UNSUPPORTED 0x887A0004u

int d3d11_enabled(void) { static int e = -1; if (e < 0) { const char *v = getenv("ORIGINS_D3D11"); e = !(v && *v == '0'); } return e; }
static int trace11(void) { static int t = -1; if (t < 0) t = getenv("ORIGINS_D3D11_TRACE") != NULL; return t; }

// ---- generic stubs ----------------------------------------------------------------------------------
// Per thunk index: stack words to pop (excluding this), return kind, and whether it has logged yet.
static unsigned char stub_nargs[MAX_IMPORTS], stub_ret[MAX_IMPORTS], stub_seen[MAX_IMPORTS];

static void ret_float(CPU *c, double v) {
    // push v onto the x87 stack: the register file keeps ST0..ST7 as doubles at 4352 + 16*i
    for (int i = 7; i > 0; i--) memcpy(c->r + 4352 + 16 * i, c->r + 4352 + 16 * (i - 1), 8);
    memcpy(c->r + 4352, &v, 8);
    TOPADJ(c->r, -1);
}

static void stub(CPU *c) {
    int i = host_import_current;
    if (!stub_seen[i]) { stub_seen[i] = 1; fprintf(stderr, "[d3d11] stub %s (first call)\n", host_imports[i].name); }
    if (stub_ret[i] == 'F') ret_float(c, 0.0);
    RET(c, 0, stub_nargs[i] + 1);
}

// per-method call counts (every vtable entry goes through `counted`), dumped by Present
static ShimFn real_fn[MAX_IMPORTS]; static uint64_t ncalls[MAX_IMPORTS], ncalls_prev[MAX_IMPORTS];
static void counted(CPU *c) { int i = host_import_current; __atomic_fetch_add(&ncalls[i], 1, __ATOMIC_RELAXED); real_fn[i](c); }
static void dump_calls(const char *when) {
    static uint64_t d[MAX_IMPORTS];
    for (int i = 0; i < MAX_IMPORTS; i++) { d[i] = ncalls[i] - ncalls_prev[i]; ncalls_prev[i] = ncalls[i]; }
    fprintf(stderr, "[d3d11] calls %s:", when);
    for (int k = 0; k < 60; k++) {
        int best = -1;
        for (int i = 0; i < MAX_IMPORTS; i++) if (real_fn[i] && d[i] && (best < 0 || d[i] > d[best])) best = i;
        if (best < 0) break;
        fprintf(stderr, " %s=%llu", host_imports[best].name, (unsigned long long)d[best]);
        d[best] = 0;
    }
    fprintf(stderr, "\n");
}
typedef struct { const char *name; ShimFn fn; } Ov;
static uint32_t build_vtable(const char *iface, const char *const *names, const unsigned char *nargs, const char *ret, int n,
                             const Ov *ov, int nov) {
    uint32_t vt = gmalloc(4u * (uint32_t)n);
    for (int i = 0; i < n; i++) {
        ShimFn fn = stub;
        for (int k = 0; k < nov; k++) if (!strcmp(ov[k].name, names[i])) fn = ov[k].fn;
        char nm[96]; snprintf(nm, sizeof nm, "%s::%s", iface, names[i]);
        uint32_t t = host_thunk(nm, counted);
        int idx = (int)((t - IMPORT_THUNK_BASE) / 4);
        real_fn[idx] = fn;
        stub_nargs[idx] = nargs[i]; stub_ret[idx] = (unsigned char)ret[i];
        P32(vt + 4u * (uint32_t)i, t);
    }
    return vt;
}
#define VT(iface, ovs) build_vtable(#iface, iface##_names, iface##_nargs, iface##_ret, iface##_COUNT, ovs, (int)(sizeof ovs / sizeof *ovs))

// ---- objects ------------------------------------------------------------------------------------------
// every object: [vtbl][ref][kind][device][fields...]
enum { K_FACTORY = 1, K_ADAPTER, K_OUTPUT, K_SWAP, K_DEVICE, K_DXGIDEVICE, K_CONTEXT, K_BUFFER, K_TEX1D, K_TEX2D, K_TEX3D,
       K_SRV, K_RTV, K_DSV, K_UAV, K_VS, K_HS, K_DS, K_GS, K_PS, K_CS, K_LAYOUT, K_SAMPLER, K_BLEND, K_DSS, K_RAST,
       K_QUERY, K_PREDICATE, K_COUNTER, K_LINKAGE, K_SURFACE, K_COUNT };
#define OBJ_KIND(o) G32((o) + 8)
#define OBJ_DEV(o) G32((o) + 12)
#define F(o, i) ((o) + 16 + 4 * (i))          // field address
#define FG(o, i) G32(F(o, i))
#define FS(o, i, v) P32(F(o, i), (v))
static uint32_t vt[K_COUNT];
static uint32_t live[K_COUNT], made[K_COUNT];

static uint32_t newobj(int kind, uint32_t dev, int nfields) {
    uint32_t o = gmalloc(16 + 4u * (uint32_t)nfields);
    memset(MEM + o, 0, 16 + 4u * (uint32_t)nfields);
    P32(o, vt[kind]); P32(o + 4, 1); P32(o + 8, (uint32_t)kind); P32(o + 12, dev);
    __atomic_fetch_add(&live[kind], 1, __ATOMIC_RELAXED); __atomic_fetch_add(&made[kind], 1, __ATOMIC_RELAXED);
    return o;
}
static void addref(uint32_t o) { if (o) __atomic_fetch_add((uint32_t *)(void *)(MEM + o + 4), 1, __ATOMIC_RELAXED); }
static void destroy(uint32_t o);
static uint32_t release(uint32_t o) {
    if (!o) return 0;
    uint32_t *ref = (uint32_t *)(void *)(MEM + o + 4), r = __atomic_load_n(ref, __ATOMIC_RELAXED);
    do { if (!r) return 0; } while (!__atomic_compare_exchange_n(ref, &r, r - 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED));
    if (r == 1) destroy(o);
    return r - 1;
}
static void Unk_AddRef(CPU *c) { addref(COM_THIS(c)); RET(c, G32(COM_THIS(c) + 4), 1); }
static void Unk_Release(CPU *c) { RET(c, release(COM_THIS(c)), 1); }

static int iid_is(uint32_t g, const uint32_t iid[4]) { return g && !memcmp(MEM + g, iid, 16); }
static const uint32_t IID_IUnknown_[4] = {0x00000000, 0x00000000, 0x000000c0, 0x46000000};
static void log_iid(const char *who, uint32_t g) {
    if (!g) return;
    uint32_t d1 = G32(g); uint8_t *b = MEM + g;
    fprintf(stderr, "[d3d11] %s QueryInterface: unknown IID {%08x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x}\n", who, d1,
            b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
}

// ---- DXGI formats ---------------------------------------------------------------------------------------
// bytes per pixel, or bytes per 4x4 block for BC formats (block = 1)
static void fmt_info(uint32_t f, uint32_t *bytes, int *block) {
    *block = 0;
    switch (f) {
    case 1: case 2: case 3: case 4: *bytes = 16; return;                       // R32G32B32A32
    case 5: case 6: case 7: case 8: *bytes = 12; return;                       // R32G32B32
    case 9: case 10: case 11: case 12: case 13: case 14: case 15: case 16: case 17: case 18: case 19: case 20: case 21: case 22:
        *bytes = 8; return;                                                    // R16G16B16A16, R32G32, D32S8
    case 70: case 71: case 72: case 73: case 74: case 75: case 76: case 77: case 78: case 79: case 80: case 81: case 82: case 83: case 84:
        *block = 1; *bytes = (f >= 70 && f <= 72) || (f >= 79 && f <= 81) ? 8 : 16; return;   // BC1-BC5
    case 94: case 95: case 96: case 97: case 98: case 99: *block = 1; *bytes = 16; return;     // BC6H/BC7
    case 49: case 50: case 51: case 52: case 53: case 54: case 55: case 56: case 57: case 58: case 59: case 60: case 61:
    case 62: case 63: case 64: case 65: *bytes = f >= 60 ? 1 : 2; return;     // R8G8, R16, R8, A8
    case 85: case 86: *bytes = 2; return;                                      // B5G6R5, B5G5R5A1
    case 115: *bytes = 2; return;                                              // B4G4R4A4
    default: *bytes = 4; return;                                               // 32-bit formats
    }
}
static uint32_t mip_dim(uint32_t d, uint32_t lv) { d >>= lv; return d ? d : 1; }
static void sub_layout(uint32_t fmt, uint32_t w, uint32_t h, uint32_t *row, uint32_t *rows) {
    uint32_t b; int blk; fmt_info(fmt, &b, &blk);
    if (blk) { *row = ((w + 3) / 4) * b; *rows = (h + 3) / 4; } else { *row = w * b; *rows = h; }
}

// ---- display modes ----------------------------------------------------------------------------------------
static const struct { unsigned w, h; } mode_list[] = {{1280, 720}, {1366, 768}, {1600, 900}, {1920, 1080}, {2560, 1440}, {3840, 2160}};
static int modes(unsigned *w, unsigned *h, int max) {
    unsigned nw = ao_display_width(), nh = ao_display_height(); int n = 0;
    for (size_t i = 0; i < sizeof mode_list / sizeof *mode_list && n < max; i++)
        if (mode_list[i].w <= nw && mode_list[i].h <= nh && !(mode_list[i].w == nw && mode_list[i].h == nh)) { w[n] = mode_list[i].w; h[n] = mode_list[i].h; n++; }
    if (n < max && nw && nh) { w[n] = nw; h[n] = nh; n++; }
    return n;
}
static void put_mode(uint32_t m, unsigned w, unsigned h, uint32_t fmt) {
    int hz = ao_display_refresh(); if (hz <= 0) hz = 60;
    P32(m, w); P32(m + 4, h); P32(m + 8, (uint32_t)hz); P32(m + 12, 1); P32(m + 16, fmt); P32(m + 20, 1 /* PROGRESSIVE */); P32(m + 24, 0);
}
static void put_wstr(uint32_t dst, const char *s, int maxchars) {
    int i = 0;
    for (; s[i] && i < maxchars - 1; i++) { MEM[dst + 2 * i] = (uint8_t)s[i]; MEM[dst + 2 * i + 1] = 0; }
    MEM[dst + 2 * i] = 0; MEM[dst + 2 * i + 1] = 0;
}

// ---- singletons -----------------------------------------------------------------------------------------
static uint32_t g_factory, g_adapter, g_output, g_device, g_dxgidev, g_context, g_swap, g_backbuffer;
static uint32_t g_feature_level = 0xb000, g_create_flags;

static void ensure_vtables(void);
static uint32_t factory_get(void) { ensure_vtables(); if (!g_factory) g_factory = newobj(K_FACTORY, 0, 0); return g_factory; }
static uint32_t adapter_get(void) { ensure_vtables(); if (!g_adapter) g_adapter = newobj(K_ADAPTER, 0, 0); return g_adapter; }
static uint32_t output_get(void) { ensure_vtables(); if (!g_output) g_output = newobj(K_OUTPUT, 0, 0); return g_output; }

// ---- IDXGIObject pieces -------------------------------------------------------------------------------------
static void Obj_GetParent(CPU *c) {          // (riid, ppParent)
    uint32_t o = COM_THIS(c), p = 0;
    switch (OBJ_KIND(o)) {
    case K_ADAPTER: p = factory_get(); break;
    case K_OUTPUT: p = adapter_get(); break;
    case K_SWAP: p = factory_get(); break;
    case K_DXGIDEVICE: p = adapter_get(); break;
    default: break;
    }
    if (p) addref(p);
    P32(ARG(c, 2), p); RET(c, p ? S_OK : E_NOINTERFACE, 3);
}
static void Obj_SetPrivateData(CPU *c) { RET(c, S_OK, 4); }
static void Obj_GetPrivateData(CPU *c) { if (ARG(c, 2)) P32(ARG(c, 2), 0); RET(c, DXGI_ERROR_NOT_FOUND, 4); }

// ---- private data (SetPrivateData / GetPrivateData / SetPrivateDataInterface on any object) ----------------------------
// hash table: key = object + GUID, value = bytes (UE3 / the NVIDIA libs query this per draw; every resource has entries)
typedef struct { uint32_t o; uint32_t g[4]; uint32_t n; uint8_t *d; uint8_t used, iface; } PrivEnt;   // used: 0 empty, 1 live, 2 deleted; iface: d holds an AddRef'd object
static PrivEnt *priv; static uint32_t cappriv, npriv, usedpriv;
static pthread_mutex_t priv_lock = PTHREAD_MUTEX_INITIALIZER;
static inline uint32_t priv_hash(uint32_t o, const uint32_t *g) { return (o * 2654435761u) ^ (g[0] * 40503u) ^ g[1] ^ (g[2] >> 3) ^ (g[3] * 97u); }
// GUIDs ever used, so a destroyed object's entries can be found without scanning the table
static uint32_t priv_guids[32][4]; static int npriv_guids;
static PrivEnt *priv_find_w(uint32_t o, const uint32_t *w) {
    if (!cappriv) return NULL;
    uint32_t m = cappriv - 1, i = priv_hash(o, w) & m;
    for (;;) {
        PrivEnt *e = &priv[i];
        if (!e->used) return NULL;
        if (e->used == 1 && e->o == o && !memcmp(e->g, w, 16)) return e;
        i = (i + 1) & m;
    }
}
static PrivEnt *priv_find(uint32_t o, uint32_t gaddr) { return priv_find_w(o, (const uint32_t *)(void *)(MEM + gaddr)); }
// remove an entry; returns the interface it held (to Release once priv_lock is dropped), else 0
static uint32_t priv_drop(PrivEnt *e) {
    uint32_t u = e->iface && e->n == 4 ? *(uint32_t *)(void *)e->d : 0;
    free(e->d); e->d = NULL; e->used = 2; e->iface = 0; npriv--;
    return u;
}
static void priv_insert_raw(PrivEnt *src) {
    uint32_t m = cappriv - 1, i = priv_hash(src->o, src->g) & m;
    while (priv[i].used == 1) i = (i + 1) & m;
    if (!priv[i].used) usedpriv++;
    priv[i] = *src; priv[i].used = 1; npriv++;
}
static uint32_t priv_set(uint32_t o, uint32_t g, const void *data, uint32_t n, int iface) {   // returns an interface to Release
    PrivEnt *e = priv_find(o, g);
    if (!data || !n) return e ? priv_drop(e) : 0;
    if (e) {
        uint32_t u = e->iface && e->n == 4 ? *(uint32_t *)(void *)e->d : 0;
        free(e->d); e->d = malloc(n); memcpy(e->d, data, n); e->n = n; e->iface = (uint8_t)iface; return u;
    }
    {
        const uint32_t *w = (const uint32_t *)(void *)(MEM + g); int k = 0;
        while (k < npriv_guids && memcmp(priv_guids[k], w, 16)) k++;
        if (k == npriv_guids && k < 32) memcpy(priv_guids[npriv_guids++], w, 16);
    }
    if ((usedpriv + 1) * 4 >= cappriv * 3) {
        PrivEnt *old = priv; uint32_t oc = cappriv;
        cappriv = oc ? (npriv * 2 >= oc ? oc * 2 : oc) : 1024;
        priv = calloc(cappriv, sizeof *priv); npriv = usedpriv = 0;
        for (uint32_t j = 0; j < oc; j++) if (old[j].used == 1) priv_insert_raw(&old[j]);
        free(old);
    }
    PrivEnt ne = { .o = o, .n = n, .d = malloc(n), .iface = (uint8_t)iface };
    memcpy(ne.g, MEM + g, 16); memcpy(ne.d, data, n);
    priv_insert_raw(&ne);
    return 0;
}
static uint32_t release(uint32_t o);
// a destroyed object's private data goes with it (its address is reused by later objects)
static void priv_forget(uint32_t o) {
    uint32_t drop[32]; int nd = 0;
    pthread_mutex_lock(&priv_lock);
    if (npriv) for (int k = 0; k < npriv_guids; k++) {
        PrivEnt *e = priv_find_w(o, priv_guids[k]);
        if (e) { uint32_t u = priv_drop(e); if (u) drop[nd++] = u; }
    }
    pthread_mutex_unlock(&priv_lock);
    for (int i = 0; i < nd; i++) release(drop[i]);
}
static void Any_SetPrivateData(CPU *c) {            // (guid, size, data)
    uint32_t o = COM_THIS(c), g = ARG(c, 1), n = ARG(c, 2), p = ARG(c, 3);
    pthread_mutex_lock(&priv_lock);
    uint32_t old = g ? priv_set(o, g, p ? MEM + p : NULL, p ? n : 0, 0) : 0;
    pthread_mutex_unlock(&priv_lock);
    release(old);
    RET(c, S_OK, 4);
}
static void Any_SetPrivateDataInterface(CPU *c) {   // (guid, IUnknown *)
    uint32_t o = COM_THIS(c), g = ARG(c, 1), u = ARG(c, 2);
    uint32_t old = 0;
    pthread_mutex_lock(&priv_lock);
    if (g) { if (u) addref(u); old = priv_set(o, g, u ? &u : NULL, u ? 4 : 0, 1); }
    pthread_mutex_unlock(&priv_lock);
    release(old);
    RET(c, S_OK, 3);
}
static void Any_GetPrivateData(CPU *c) {            // (guid, UINT *pSize, data)
    uint32_t o = COM_THIS(c), g = ARG(c, 1), ps = ARG(c, 2), p = ARG(c, 3), r = DXGI_ERROR_NOT_FOUND;
    pthread_mutex_lock(&priv_lock);
    PrivEnt *d = g ? priv_find(o, g) : NULL;
    if (d && ps) {
        uint32_t cap = G32(ps);
        if (!p) { P32(ps, d->n); r = S_OK; }
        else if (cap < d->n) { P32(ps, d->n); r = 0x887A0003u; /* DXGI_ERROR_MORE_DATA */ }
        else { memcpy(MEM + p, d->d, d->n); P32(ps, d->n); r = S_OK; }
    } else if (ps) P32(ps, 0);
    pthread_mutex_unlock(&priv_lock);
    RET(c, r, 4);
}
// ---- factory ----------------------------------------------------------------------------------------------
static void Factory_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1);
    if (iid_is(g, IID_IUnknown_) || iid_is(g, IDXGIObject_iid) || iid_is(g, IDXGIFactory_iid) || iid_is(g, IDXGIFactory1_iid)) {
        addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return;
    }
    log_iid("factory", g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void Factory_EnumAdapters(CPU *c) {
    uint32_t i = ARG(c, 1), pp = ARG(c, 2);
    if (i > 0) { if (pp) P32(pp, 0); RET(c, DXGI_ERROR_NOT_FOUND, 3); return; }
    uint32_t a = adapter_get(); addref(a); P32(pp, a); RET(c, S_OK, 3);
}
static void Factory_MakeWindowAssociation(CPU *c) { RET(c, S_OK, 3); }
static void Factory_GetWindowAssociation(CPU *c) { if (ARG(c, 1)) P32(ARG(c, 1), 0); RET(c, S_OK, 2); }
static void Factory_CreateSoftwareAdapter(CPU *c) { if (ARG(c, 2)) P32(ARG(c, 2), 0); RET(c, DXGI_ERROR_UNSUPPORTED, 3); }
static void Factory_IsCurrent(CPU *c) { RET(c, 1, 1); }
static uint32_t new_texture2d(uint32_t dev, uint32_t desc, int backbuffer);
static void Factory_CreateSwapChain(CPU *c) {     // (pDevice, pDesc, ppSwapChain)
    uint32_t d = ARG(c, 2), pp = ARG(c, 3);
    uint32_t s = newobj(K_SWAP, g_device, 16);
    memcpy(MEM + F(s, 0), MEM + d, 60);            // DXGI_SWAP_CHAIN_DESC (15 words)
    if (!FG(s, 0) || !FG(s, 1)) { FS(s, 0, ao_client_width() ? ao_client_width() : 1920); FS(s, 1, ao_client_height() ? ao_client_height() : 1080); }
    fprintf(stderr, "[d3d11] CreateSwapChain %ux%u fmt %u buffers %u hwnd %#x windowed %u effect %u flags %#x\n",
            FG(s, 0), FG(s, 1), FG(s, 4), FG(s, 10), FG(s, 11), FG(s, 12), FG(s, 13), FG(s, 14));
    g_swap = s;
    @autoreleasepool { msurface(FG(s, 0), FG(s, 1)); }
    P32(pp, s); RET(c, S_OK, 4);
}

// ---- adapter / output -----------------------------------------------------------------------------------------
static void Adapter_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1);
    if (iid_is(g, IID_IUnknown_) || iid_is(g, IDXGIObject_iid) || iid_is(g, IDXGIAdapter_iid) || iid_is(g, IDXGIAdapter1_iid)) {
        addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return;
    }
    log_iid("adapter", g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void Adapter_EnumOutputs(CPU *c) {
    uint32_t i = ARG(c, 1), pp = ARG(c, 2);
    if (i > 0) { if (pp) P32(pp, 0); RET(c, DXGI_ERROR_NOT_FOUND, 3); return; }
    uint32_t o = output_get(); addref(o); P32(pp, o); RET(c, S_OK, 3);
}
static void adapter_desc(uint32_t p, int v1) {
    memset(MEM + p, 0, v1 ? 296 : 292);
    const char *name = ao_display_adapter_description();
    put_wstr(p, name && *name ? name : "Apple GPU (Metal)", 128);
    P32(p + 256, 0x106B);                        // VendorId: Apple (not NVIDIA: keeps the GFSDK/NVAPI paths off)
    P32(p + 260, 0x0001);                        // DeviceId
    P32(p + 272, 2048u << 20);                   // DedicatedVideoMemory
    P32(p + 276, 0);                             // DedicatedSystemMemory
    P32(p + 280, 2048u << 20);                   // SharedSystemMemory
    P32(p + 284, 0x1234); P32(p + 288, 0);       // AdapterLuid
    if (v1) P32(p + 292, 0);                     // Flags
}
static void Adapter_GetDesc(CPU *c) { adapter_desc(ARG(c, 1), 0); RET(c, S_OK, 2); }
static void Adapter_GetDesc1(CPU *c) { adapter_desc(ARG(c, 1), 1); RET(c, S_OK, 2); }
static void Adapter_CheckInterfaceSupport(CPU *c) {     // (REFGUID, LARGE_INTEGER *pUMDVersion)
    if (ARG(c, 2)) { P32(ARG(c, 2), 0x00010000); P32(ARG(c, 2) + 4, 0x00090000); }
    RET(c, S_OK, 3);
}
static void Output_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1);
    if (iid_is(g, IID_IUnknown_) || iid_is(g, IDXGIObject_iid) || iid_is(g, IDXGIOutput_iid)) { addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return; }
    log_iid("output", g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void Output_GetDesc(CPU *c) {
    uint32_t p = ARG(c, 1); memset(MEM + p, 0, 92);
    put_wstr(p, "\\\\.\\DISPLAY1", 32);
    P32(p + 64, 0); P32(p + 68, 0); P32(p + 72, ao_display_width()); P32(p + 76, ao_display_height());
    P32(p + 80, 1); P32(p + 84, 1 /* IDENTITY */); P32(p + 88, 0x00070001);
    RET(c, S_OK, 2);
}
static void Output_GetDisplayModeList(CPU *c) {      // (format, flags, UINT *pNumModes, DXGI_MODE_DESC *pDesc)
    uint32_t fmt = ARG(c, 1), pn = ARG(c, 3), pd = ARG(c, 4);
    unsigned w[16], h[16]; int n = modes(w, h, 16);
    if (!pd) { P32(pn, (uint32_t)n); RET(c, S_OK, 5); return; }
    uint32_t cap = G32(pn); int k = 0;
    for (; k < n && (uint32_t)k < cap; k++) put_mode(pd + 28u * (uint32_t)k, w[k], h[k], fmt);
    P32(pn, (uint32_t)k);
    RET(c, (uint32_t)k < (uint32_t)n ? 0x887A0003u /* DXGI_ERROR_MORE_DATA */ : S_OK, 5);
}
static void Output_FindClosestMatchingMode(CPU *c) {   // (pModeToMatch, pClosestMatch, pConcernedDevice)
    uint32_t m = ARG(c, 1), out = ARG(c, 2);
    unsigned w[16], h[16]; int n = modes(w, h, 16), best = n - 1;
    unsigned tw = G32(m), th = G32(m + 4);
    for (int i = 0; i < n; i++) if (w[i] >= tw && h[i] >= th) { best = i; break; }
    put_mode(out, w[best], h[best], G32(m + 16) ? G32(m + 16) : 28);
    RET(c, S_OK, 4);
}
static void Output_WaitForVBlank(CPU *c) { RET(c, S_OK, 1); }

// ---- device ---------------------------------------------------------------------------------------------
static uint32_t dxgidev_get(void) { if (!g_dxgidev) g_dxgidev = newobj(K_DXGIDEVICE, g_device, 0); return g_dxgidev; }
static void Device_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1);
    if (iid_is(g, IID_IUnknown_) || iid_is(g, ID3D11Device_iid)) { addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return; }
    if (iid_is(g, IDXGIDevice_iid) || iid_is(g, IDXGIDevice1_iid) || iid_is(g, IDXGIObject_iid)) {
        uint32_t d = dxgidev_get(); addref(d); P32(ARG(c, 2), d); RET(c, S_OK, 3); return;
    }
    log_iid("device", g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void DxgiDev_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1);
    if (iid_is(g, ID3D11Device_iid)) { addref(g_device); P32(ARG(c, 2), g_device); RET(c, S_OK, 3); return; }
    if (iid_is(g, IID_IUnknown_) || iid_is(g, IDXGIObject_iid) || iid_is(g, IDXGIDevice_iid) || iid_is(g, IDXGIDevice1_iid)) {
        addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return;
    }
    log_iid("dxgidevice", g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void DxgiDev_GetAdapter(CPU *c) { uint32_t a = adapter_get(); addref(a); P32(ARG(c, 1), a); RET(c, S_OK, 2); }
static void DxgiDev_GetMaximumFrameLatency(CPU *c) { if (ARG(c, 1)) P32(ARG(c, 1), 3); RET(c, S_OK, 2); }

// Buffers: [0..5] D3D11_BUFFER_DESC (ByteWidth, Usage, BindFlags, CPUAccessFlags, MiscFlags, StructureByteStride),
//          [6] guest storage (Map target; NULL for GPU-only buffers), [7] host storage id (backend)
static uint32_t storage_for(uint32_t usage, uint32_t cpu, uint32_t size) {
    // D3D11_USAGE_DYNAMIC = 2, STAGING = 3: the CPU maps these, so they live in guest memory
    if (usage < 2 && !cpu) return 0;
    uint32_t p = gmalloc(size ? size : 4); memset(MEM + p, 0, size); return p;
}
static void Device_CreateBuffer(CPU *c) {          // (pDesc, pInitialData, ppBuffer)
    uint32_t d = ARG(c, 1), init = ARG(c, 2), pp = ARG(c, 3);
    uint32_t b = newobj(K_BUFFER, COM_THIS(c), 8);
    memcpy(MEM + F(b, 0), MEM + d, 24);
    uint32_t size = FG(b, 0);
    // large DYNAMIC buffers: page-aligned storage the GPU reads in place (see mbuf_discard); word 7 flags them
    int zc = FG(b, 1) == 2 && size > (64u << 10);
    uint32_t st = zc ? gpages(size) : storage_for(FG(b, 1), FG(b, 3), size);
    FS(b, 6, st); FS(b, 7, zc && st);
    if (st && init && G32(init)) memcpy(MEM + st, MEM + G32(init), size);
    @autoreleasepool { mbuf_created(b, init); }
    if (trace11()) fprintf(stderr, "[d3d11] CreateBuffer %u usage %u bind %#x cpu %#x misc %#x -> %#x\n", size, FG(b, 1), FG(b, 2), FG(b, 3), FG(b, 4), b);
    if (pp) P32(pp, b); else release(b);
    RET(c, S_OK, 4);
}
// Textures: [0..] the D3D11_TEXTUREnD_DESC words, [12] guest storage, [13] storage size, [14] backbuffer flag
//   1D: Width MipLevels ArraySize Format Usage Bind CPU Misc                         (8 words)
//   2D: Width Height MipLevels ArraySize Format SampleCount SampleQuality Usage Bind CPU Misc (11 words)
//   3D: Width Height Depth MipLevels Format Usage Bind CPU Misc                        (9 words)
typedef struct { uint32_t w, h, d, mips, array, fmt, usage, bind, cpu, misc, samples; } TexDesc;
static TexDesc tex_desc(uint32_t t) {
    TexDesc x = {0};
    switch (OBJ_KIND(t)) {
    case K_TEX1D: x = (TexDesc){FG(t, 0), 1, 1, FG(t, 1), FG(t, 2), FG(t, 3), FG(t, 4), FG(t, 5), FG(t, 6), FG(t, 7), 1}; break;
    case K_TEX2D: x = (TexDesc){FG(t, 0), FG(t, 1), 1, FG(t, 2), FG(t, 3), FG(t, 4), FG(t, 7), FG(t, 8), FG(t, 9), FG(t, 10), FG(t, 5)}; break;
    case K_TEX3D: x = (TexDesc){FG(t, 0), FG(t, 1), FG(t, 2), FG(t, 3), 1, FG(t, 4), FG(t, 5), FG(t, 6), FG(t, 7), FG(t, 8), 1}; break;
    }
    if (!x.mips) { uint32_t m = x.w > x.h ? x.w : x.h; if (x.d > m) m = x.d; x.mips = 1; while (m > 1) { m >>= 1; x.mips++; } }
    return x;
}
// byte offset of a subresource inside the packed storage, and its row/depth pitch
static uint32_t sub_offset(const TexDesc *x, uint32_t sub, uint32_t *row_pitch, uint32_t *depth_pitch) {
    uint32_t off = 0, mips = x->mips, slice = sub / mips, lv = sub % mips, per_slice = 0, r, rows;
    for (uint32_t l = 0; l < mips; l++) {
        sub_layout(x->fmt, mip_dim(x->w, l), mip_dim(x->h, l), &r, &rows);
        uint32_t sz = r * rows * mip_dim(x->d, l);
        if (l < lv) off += sz;
        if (l == lv) { *row_pitch = r; *depth_pitch = r * rows; }
        per_slice += sz;
    }
    return slice * per_slice + off;
}
static uint32_t tex_bytes(const TexDesc *x) { uint32_t rp, dp; return sub_offset(x, x->mips * x->array, &rp, &dp); }
static void tex_init(uint32_t t, uint32_t init) {
    TexDesc x = tex_desc(t);
    uint32_t size = tex_bytes(&x);
    uint32_t st = storage_for(x.usage, x.cpu, size);
    FS(t, 12, st); FS(t, 13, size);
    if (st && init) {
        for (uint32_t s = 0; s < x.mips * x.array; s++) {
            uint32_t rp, dp, off = sub_offset(&x, s, &rp, &dp), lv = s % x.mips, r, rows;
            uint32_t src = G32(init + 12 * s), spitch = G32(init + 12 * s + 4), sdepth = G32(init + 12 * s + 8);
            sub_layout(x.fmt, mip_dim(x.w, lv), mip_dim(x.h, lv), &r, &rows);
            for (uint32_t z = 0; z < mip_dim(x.d, lv); z++)
                for (uint32_t y = 0; y < rows; y++) memcpy(MEM + st + off + z * dp + y * rp, MEM + src + z * sdepth + y * spitch, r);
        }
    }
    @autoreleasepool { mtex_created(t, init); }
    if (trace11()) fprintf(stderr, "[d3d11] CreateTexture%c %ux%ux%u mips %u array %u fmt %u usage %u bind %#x cpu %#x misc %#x samples %u -> %#x\n",
                           OBJ_KIND(t) == K_TEX1D ? '1' : OBJ_KIND(t) == K_TEX2D ? '2' : '3', x.w, x.h, x.d, x.mips, x.array, x.fmt, x.usage, x.bind, x.cpu, x.misc, x.samples, t);
}
static void Device_CreateTexture1D(CPU *c) {
    uint32_t t = newobj(K_TEX1D, COM_THIS(c), 16); memcpy(MEM + F(t, 0), MEM + ARG(c, 1), 32); tex_init(t, ARG(c, 2));
    if (ARG(c, 3)) P32(ARG(c, 3), t); else release(t);
    RET(c, S_OK, 4);
}
static uint32_t new_texture2d(uint32_t dev, uint32_t desc, int backbuffer) {
    uint32_t t = newobj(K_TEX2D, dev, 16); memcpy(MEM + F(t, 0), MEM + desc, 44); FS(t, 14, (uint32_t)backbuffer);
    return t;
}
static void Device_CreateTexture2D(CPU *c) {
    uint32_t t = new_texture2d(COM_THIS(c), ARG(c, 1), 0); tex_init(t, ARG(c, 2));
    if (ARG(c, 3)) P32(ARG(c, 3), t); else release(t);
    RET(c, S_OK, 4);
}
static void Device_CreateTexture3D(CPU *c) {
    uint32_t t = newobj(K_TEX3D, COM_THIS(c), 16); memcpy(MEM + F(t, 0), MEM + ARG(c, 1), 36); tex_init(t, ARG(c, 2));
    if (ARG(c, 3)) P32(ARG(c, 3), t); else release(t);
    RET(c, S_OK, 4);
}
// Views: [0] resource (referenced), [1..9] the view desc words (Format, ViewDimension, union...), [10] has desc
static uint32_t new_view(CPU *c, int kind, uint32_t res, uint32_t desc, uint32_t words) {
    uint32_t v = newobj(kind, COM_THIS(c), 12);
    addref(res); FS(v, 0, res);
    if (desc) { memcpy(MEM + F(v, 1), MEM + desc, 4 * words); FS(v, 10, 1); }
    if (trace11()) fprintf(stderr, "[d3d11] Create%s res %#x fmt %u dim %u -> %#x\n", kind == K_SRV ? "SRV" : kind == K_RTV ? "RTV" : kind == K_DSV ? "DSV" : "UAV",
                           res, desc ? G32(desc) : 0, desc ? G32(desc + 4) : 0, v);
    return v;
}
static void Device_CreateShaderResourceView(CPU *c) { uint32_t v = new_view(c, K_SRV, ARG(c, 1), ARG(c, 2), 6); if (ARG(c, 3)) P32(ARG(c, 3), v); else release(v); RET(c, S_OK, 4); }
static void Device_CreateRenderTargetView(CPU *c) { uint32_t v = new_view(c, K_RTV, ARG(c, 1), ARG(c, 2), 5); if (ARG(c, 3)) P32(ARG(c, 3), v); else release(v); RET(c, S_OK, 4); }
static void Device_CreateDepthStencilView(CPU *c) { uint32_t v = new_view(c, K_DSV, ARG(c, 1), ARG(c, 2), 6); if (ARG(c, 3)) P32(ARG(c, 3), v); else release(v); RET(c, S_OK, 4); }
static void Device_CreateUnorderedAccessView(CPU *c) { uint32_t v = new_view(c, K_UAV, ARG(c, 1), ARG(c, 2), 5); if (ARG(c, 3)) P32(ARG(c, 3), v); else release(v); RET(c, S_OK, 4); }

// Shaders: host-side copy of the DXBC bytecode. [0] host id (index into shader table), [1] size
typedef struct { uint8_t *code; uint32_t size; int kind; uint32_t obj; uint64_t used_frame; } ShaderBlob;
static ShaderBlob *shaders; static uint32_t nshaders, capshaders;
static pthread_mutex_t shader_lock = PTHREAD_MUTEX_INITIALIZER;
static const char *const stage_name[] = {[K_VS] = "vs", [K_HS] = "hs", [K_DS] = "ds", [K_GS] = "gs", [K_PS] = "ps", [K_CS] = "cs"};
static void dump_shader(const uint8_t *code, uint32_t size, int kind) {
    static const char *dir = (const char *)1;
    if (dir == (const char *)1) dir = getenv("ORIGINS_D3D11_DUMP");
    if (!dir || !*dir) return;
    uint64_t h = 1469598103934665603ull; for (uint32_t i = 0; i < size; i++) { h ^= code[i]; h *= 1099511628211ull; }
    char p[1024]; mkdir(dir, 0755);
    snprintf(p, sizeof p, "%s/%s_%016llx.dxbc", dir, stage_name[kind], (unsigned long long)h);
    FILE *f = fopen(p, "wb"); if (f) { fwrite(code, 1, size, f); fclose(f); }
}
static uint32_t new_shader(CPU *c, int kind, uint32_t code, uint32_t size) {
    uint32_t s = newobj(kind, COM_THIS(c), 4);
    if (kind == K_VS) { static int n; if (n++ < 20) fprintf(stderr, "[d3d11] CreateVertexShader(%u bytes, magic %.4s) -> %#x, caller %#x\n", size, code ? (char *)MEM + code : "-", s, G32(REG(c, R_ESP))); }
    pthread_mutex_lock(&shader_lock);
    if (nshaders == capshaders) { capshaders = capshaders ? capshaders * 2 : 1024; shaders = realloc(shaders, capshaders * sizeof *shaders); }
    uint32_t id = nshaders++;
    shaders[id].code = malloc(size); memcpy(shaders[id].code, MEM + code, size); shaders[id].size = size; shaders[id].kind = kind; shaders[id].obj = s; shaders[id].used_frame = 0;
    pthread_mutex_unlock(&shader_lock);
    FS(s, 0, id); FS(s, 1, size);
    dump_shader(MEM + code, size, kind);
    return s;
}
#define CREATE_SHADER(fn, kind) static void fn(CPU *c) { uint32_t s = new_shader(c, kind, ARG(c, 1), ARG(c, 2)); if (ARG(c, 4)) P32(ARG(c, 4), s); else release(s); RET(c, S_OK, 5); }
CREATE_SHADER(Device_CreateVertexShader, K_VS)
CREATE_SHADER(Device_CreatePixelShader, K_PS)
CREATE_SHADER(Device_CreateHullShader, K_HS)
CREATE_SHADER(Device_CreateDomainShader, K_DS)
CREATE_SHADER(Device_CreateGeometryShader, K_GS)
CREATE_SHADER(Device_CreateComputeShader, K_CS)
static void Device_CreateGeometryShaderWithStreamOutput(CPU *c) {   // 9 args, ppGS last
    fprintf(stderr, "[d3d11] CreateGeometryShaderWithStreamOutput (stream output not supported)\n");
    uint32_t s = new_shader(c, K_GS, ARG(c, 1), ARG(c, 2)); if (ARG(c, 9)) P32(ARG(c, 9), s); else release(s); RET(c, S_OK, 10);
}
// Input layout: [0] element count, [1] host pointer index into layouts; elements copied with semantic names
typedef struct { char name[32]; uint32_t index, format, slot, offset, step, rate; } LayoutElem;
typedef struct { LayoutElem e[32]; int n; } Layout;
// Identical element lists share one object (the VS bytecode is only used for validation; the vertex mapping is made
// against the bound VS at draw time). The game asks for a new layout every time it builds a bound shader state; each
// used to cost a header and a host Layout that were never freed.
static Layout *layouts; static uint32_t *layout_obj, *layout_hash, nlayouts, caplayouts, layouts_asked;
static void Device_CreateInputLayout(CPU *c) {     // (descs, num, bytecode, len, ppLayout)
    uint32_t d = ARG(c, 1), n = ARG(c, 2);
    Layout nl; memset(&nl, 0, sizeof nl);
    for (uint32_t i = 0; i < n && i < 32; i++) {
        uint32_t e = d + 28 * i; LayoutElem *x = &nl.e[i];
        snprintf(x->name, sizeof x->name, "%s", G32(e) ? (char *)MEM + G32(e) : "");
        x->index = G32(e + 4); x->format = G32(e + 8); x->slot = G32(e + 12); x->offset = G32(e + 16); x->step = G32(e + 20); x->rate = G32(e + 24);
    }
    nl.n = (int)(n < 32 ? n : 32);
    uint32_t h = 2166136261u; const uint8_t *b = (const uint8_t *)&nl;
    for (size_t i = 0; i < sizeof nl; i++) h = (h ^ b[i]) * 16777619u;
    pthread_mutex_lock(&shader_lock);
    layouts_asked++;
    for (uint32_t i = 0; i < nlayouts; i++)
        if (layout_hash[i] == h && FG(layout_obj[i], 0) == n && !memcmp(&layouts[i], &nl, sizeof nl)) {
            uint32_t o = layout_obj[i]; addref(o);
            pthread_mutex_unlock(&shader_lock);
            if (ARG(c, 5)) P32(ARG(c, 5), o); else release(o);
            RET(c, S_OK, 6); return;
        }
    uint32_t o = newobj(K_LAYOUT, COM_THIS(c), 4);
    if (nlayouts == caplayouts) {
        caplayouts = caplayouts ? caplayouts * 2 : 256;
        layouts = realloc(layouts, caplayouts * sizeof *layouts);
        layout_obj = realloc(layout_obj, caplayouts * sizeof *layout_obj); layout_hash = realloc(layout_hash, caplayouts * sizeof *layout_hash);
    }
    uint32_t id = nlayouts++; Layout *L = &layouts[id]; *L = nl;
    layout_obj[id] = o; layout_hash[id] = h; addref(o);     // the table's own reference
    pthread_mutex_unlock(&shader_lock);
    FS(o, 0, n); FS(o, 1, id);
    { static int k; if (k++ < 10) fprintf(stderr, "[d3d11] CreateInputLayout(%u elements, first %s, bytecode %u bytes) -> %#x\n", n, L->n ? L->e[0].name : "-", ARG(c, 4), o); }
    if (ARG(c, 5)) P32(ARG(c, 5), o); else release(o);
    RET(c, S_OK, 6);
}
// State objects keep their description words.
// Like real D3D11, identical state descriptions return the same object (AddRef'd). The game creates ~20 rasterizer
// states per frame; each used to be a new guest allocation that was never freed (headers are kept), which filled the
// heap's ownership ledger after ~15 minutes and aborted. The cache holds one reference, so cached objects stay alive.
#define STATE_CACHE 8192u
static uint32_t state_cache[STATE_CACHE]; static uint32_t state_cached; static pthread_mutex_t state_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t state_get(int kind, uint32_t dev, uint32_t desc, int words) {
    uint32_t h = 2166136261u ^ (uint32_t)kind;
    for (int i = 0; i < words; i++) h = (h ^ G32(desc + 4u * i)) * 16777619u;
    pthread_mutex_lock(&state_mu);
    uint32_t at = h & (STATE_CACHE - 1), o = 0;
    for (uint32_t n = 0; n < STATE_CACHE; n++, at = (at + 1) & (STATE_CACHE - 1)) {
        uint32_t e = state_cache[at];
        if (!e) break;
        if (OBJ_KIND(e) == (uint32_t)kind && !memcmp(MEM + F(e, 0), MEM + desc, 4u * words)) { o = e; addref(o); break; }
    }
    if (!o) {
        o = newobj(kind, dev, words); memcpy(MEM + F(o, 0), MEM + desc, 4u * words);
        if (state_cached < STATE_CACHE / 2 && !state_cache[at]) {
            state_cache[at] = o; addref(o); state_cached++;
            if ((state_cached & (state_cached - 1)) == 0 && state_cached >= 64)
                fprintf(stderr, "[d3d11] %u distinct state objects cached\n", state_cached);
        }
    }
    pthread_mutex_unlock(&state_mu);
    return o;
}
#define CREATE_STATE(fn, kind, words) static void fn(CPU *c) { \
    uint32_t o = state_get(kind, COM_THIS(c), ARG(c, 1), words); \
    if (ARG(c, 2)) P32(ARG(c, 2), o); else release(o); RET(c, S_OK, 3); }
CREATE_STATE(Device_CreateBlendState, K_BLEND, 66)          // AlphaToCoverage, IndependentBlend, 8 x 8 words
CREATE_STATE(Device_CreateDepthStencilState, K_DSS, 13)
CREATE_STATE(Device_CreateRasterizerState, K_RAST, 10)
CREATE_STATE(Device_CreateSamplerState, K_SAMPLER, 13)
static void Device_CreateQuery(CPU *c) {            // (D3D11_QUERY_DESC {Query, MiscFlags}, ppQuery)
    uint32_t o = newobj(K_QUERY, COM_THIS(c), 4); FS(o, 0, G32(ARG(c, 1))); FS(o, 1, G32(ARG(c, 1) + 4));
    if (ARG(c, 2)) P32(ARG(c, 2), o); else release(o);
    RET(c, S_OK, 3);
}
static void Device_CreatePredicate(CPU *c) {
    uint32_t o = newobj(K_PREDICATE, COM_THIS(c), 4); FS(o, 0, G32(ARG(c, 1))); FS(o, 1, G32(ARG(c, 1) + 4));
    if (ARG(c, 2)) P32(ARG(c, 2), o); else release(o);
    RET(c, S_OK, 3);
}
static void Device_CreateClassLinkage(CPU *c) { uint32_t o = newobj(K_LINKAGE, COM_THIS(c), 0); P32(ARG(c, 1), o); RET(c, S_OK, 2); }
static void Device_CreateDeferredContext(CPU *c) { if (ARG(c, 2)) P32(ARG(c, 2), 0); RET(c, E_NOTIMPL, 3); }
static void Device_CheckFormatSupport(CPU *c) {     // (format, UINT *pSupport)
    // texture1D/2D/3D/cube, shader load/sample/compare/mip, RT, blend, DS, MSAA, display, ...
    if (ARG(c, 2)) P32(ARG(c, 2), 0x0BFFFFFFu);
    RET(c, S_OK, 3);
}
static void Device_CheckMultisampleQualityLevels(CPU *c) {   // (format, count, UINT *pNumQualityLevels)
    uint32_t n = ARG(c, 2);
    if (ARG(c, 3)) P32(ARG(c, 3), (n == 1 || n == 2 || n == 4 || n == 8) ? 1 : 0);
    RET(c, S_OK, 4);
}
static void Device_CheckFeatureSupport(CPU *c) {     // (feature, pData, size)
    uint32_t f = ARG(c, 1), p = ARG(c, 2), n = ARG(c, 3);
    memset(MEM + p, 0, n);                           // threading, doubles, compute-on-10.x, ...: all unsupported
    fprintf(stderr, "[d3d11] CheckFeatureSupport(%u, %u bytes)\n", f, n);
    RET(c, S_OK, 4);
}
static void Device_GetFeatureLevel(CPU *c) { RET(c, g_feature_level, 1); }
static void Device_GetCreationFlags(CPU *c) { RET(c, g_create_flags, 1); }
static void Device_GetDeviceRemovedReason(CPU *c) { RET(c, S_OK, 1); }
static void Device_GetImmediateContext(CPU *c) { addref(g_context); P32(ARG(c, 1), g_context); RET(c, 0, 2); }
static void Device_GetPrivateData(CPU *c) { if (ARG(c, 2)) P32(ARG(c, 2), 0); RET(c, DXGI_ERROR_NOT_FOUND, 4); }

// ---- immediate context ------------------------------------------------------------------------------------------
enum { ST_VS, ST_HS, ST_DS, ST_GS, ST_PS, ST_CS, NSTAGE };
typedef struct D11Ctx {
    uint32_t vb[32], vb_stride[32], vb_off[32];
    uint32_t ib, ib_fmt, ib_off;
    uint32_t layout, topology;
    uint32_t shader[NSTAGE];
    uint32_t cb[NSTAGE][14], cb_first[NSTAGE][14], cb_num[NSTAGE][14];
    uint32_t srv[NSTAGE][128];
    uint32_t samp[NSTAGE][16];
    uint32_t rtv[8], dsv;
    uint32_t blend, sample_mask; float blend_factor[4];
    uint32_t dss, stencil_ref;
    uint32_t rast;
    uint32_t nviewports; float viewport[16][6];
    uint32_t nscissors; int32_t scissor[16][4];
    uint32_t predicate, pred_value;
    uint64_t draws, frame_draws, frames;
} D11Ctx;
static D11Ctx ctx;

// generic slot binders: [StartSlot, NumX, ppX]
static void bind_slots(uint32_t *slots, uint32_t max, uint32_t start, uint32_t n, uint32_t arr) {
    for (uint32_t i = 0; i < n && start + i < max; i++) {
        uint32_t o = arr ? G32(arr + 4 * i) : 0;
        if (slots[start + i] != o) { addref(o); release(slots[start + i]); slots[start + i] = o; }
    }
}
static void get_slots(const uint32_t *slots, uint32_t max, uint32_t start, uint32_t n, uint32_t arr) {
    for (uint32_t i = 0; i < n; i++) { uint32_t o = start + i < max ? slots[start + i] : 0; addref(o); P32(arr + 4 * i, o); }
}
static void set_one(uint32_t *slot, uint32_t o) { if (*slot != o) { addref(o); release(*slot); *slot = o; } }

static void log_vs_bind(uint32_t o, uint32_t caller);
#define STAGE_FNS(P, st) \
static void Ctx_##P##SetShaderResources(CPU *c) { bind_slots(ctx.srv[st], 128, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); } \
static void Ctx_##P##SetSamplers(CPU *c) { bind_slots(ctx.samp[st], 16, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); } \
static void Ctx_##P##SetConstantBuffers(CPU *c) { bind_slots(ctx.cb[st], 14, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); } \
static void Ctx_##P##SetShader(CPU *c) { if (st == ST_VS) log_vs_bind(ARG(c, 1), G32(REG(c, R_ESP))); set_one(&ctx.shader[st], ARG(c, 1)); RET(c, 0, 4); } \
static void Ctx_##P##GetShaderResources(CPU *c) { get_slots(ctx.srv[st], 128, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); } \
static void Ctx_##P##GetSamplers(CPU *c) { get_slots(ctx.samp[st], 16, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); } \
static void Ctx_##P##GetConstantBuffers(CPU *c) { get_slots(ctx.cb[st], 14, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); } \
static void Ctx_##P##GetShader(CPU *c) { addref(ctx.shader[st]); P32(ARG(c, 1), ctx.shader[st]); if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, 0, 4); }
STAGE_FNS(VS, ST_VS) STAGE_FNS(HS, ST_HS) STAGE_FNS(DS, ST_DS) STAGE_FNS(GS, ST_GS) STAGE_FNS(PS, ST_PS) STAGE_FNS(CS, ST_CS)

// first values the game binds as vertex shader (diagnostics for missing VS)
static void log_vs_bind(uint32_t o, uint32_t caller) {
    static uint32_t seen[24]; static int n; static pthread_mutex_t l = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&l);
    int known = 0; for (int i = 0; i < n; i++) if (seen[i] == o) known = 1;
    if (!known && n < 24) {
        seen[n++] = o;
        uint32_t kind = o && o < 0xFFFF0000u ? OBJ_KIND(o) : 0, vtp = o ? G32(o) : 0;
        fprintf(stderr, "[d3d11] VSSetShader(%#x): kind %u, vtable %#x (ours %#x), caller %#x\n", o, kind, vtp, vt[K_VS], caller);
    }
    pthread_mutex_unlock(&l);
}
static void Ctx_IASetInputLayout(CPU *c) { set_one(&ctx.layout, ARG(c, 1)); RET(c, 0, 2); }
static void Ctx_IASetVertexBuffers(CPU *c) {       // (start, n, ppVB, pStrides, pOffsets)
    uint32_t s = ARG(c, 1), n = ARG(c, 2), vb = ARG(c, 3), st = ARG(c, 4), of = ARG(c, 5);
    bind_slots(ctx.vb, 32, s, n, vb);
    for (uint32_t i = 0; i < n && s + i < 32; i++) { ctx.vb_stride[s + i] = st ? G32(st + 4 * i) : 0; ctx.vb_off[s + i] = of ? G32(of + 4 * i) : 0; }
    RET(c, 0, 6);
}
static void Ctx_IASetIndexBuffer(CPU *c) { set_one(&ctx.ib, ARG(c, 1)); ctx.ib_fmt = ARG(c, 2); ctx.ib_off = ARG(c, 3); RET(c, 0, 4); }
static void Ctx_IASetPrimitiveTopology(CPU *c) { ctx.topology = ARG(c, 1); RET(c, 0, 2); }
static void Ctx_IAGetInputLayout(CPU *c) { addref(ctx.layout); P32(ARG(c, 1), ctx.layout); RET(c, 0, 2); }
static void Ctx_IAGetPrimitiveTopology(CPU *c) { P32(ARG(c, 1), ctx.topology); RET(c, 0, 2); }
static void Ctx_OMSetRenderTargets(CPU *c) {       // (n, ppRTV, pDSV)
    uint32_t n = ARG(c, 1), arr = ARG(c, 2);
    for (uint32_t i = 0; i < 8; i++) set_one(&ctx.rtv[i], i < n && arr ? G32(arr + 4 * i) : 0);
    set_one(&ctx.dsv, ARG(c, 3));
    RET(c, 0, 4);
}
static void Ctx_OMGetRenderTargets(CPU *c) {
    uint32_t n = ARG(c, 1), arr = ARG(c, 2);
    if (arr) for (uint32_t i = 0; i < n; i++) { uint32_t o = i < 8 ? ctx.rtv[i] : 0; addref(o); P32(arr + 4 * i, o); }
    if (ARG(c, 3)) { addref(ctx.dsv); P32(ARG(c, 3), ctx.dsv); }
    RET(c, 0, 4);
}
static void Ctx_OMSetBlendState(CPU *c) {
    set_one(&ctx.blend, ARG(c, 1));
    if (ARG(c, 2)) memcpy(ctx.blend_factor, MEM + ARG(c, 2), 16); else for (int i = 0; i < 4; i++) ctx.blend_factor[i] = 1.0f;
    ctx.sample_mask = ARG(c, 3);
    RET(c, 0, 4);
}
static void Ctx_OMSetDepthStencilState(CPU *c) { set_one(&ctx.dss, ARG(c, 1)); ctx.stencil_ref = ARG(c, 2); RET(c, 0, 3); }
static void Ctx_RSSetState(CPU *c) { set_one(&ctx.rast, ARG(c, 1)); RET(c, 0, 2); }
static void Ctx_RSSetViewports(CPU *c) {
    uint32_t n = ARG(c, 1); if (n > 16) n = 16;
    ctx.nviewports = n; memcpy(ctx.viewport, MEM + ARG(c, 2), 24 * n);
    RET(c, 0, 3);
}
static void Ctx_RSSetScissorRects(CPU *c) {
    uint32_t n = ARG(c, 1); if (n > 16) n = 16;
    ctx.nscissors = n; memcpy(ctx.scissor, MEM + ARG(c, 2), 16 * n);
    RET(c, 0, 3);
}
// state getters (NVIDIA's HBAO+ / ShadowLib save and restore the pipeline around their passes)
static void put_ref(uint32_t p, uint32_t o) { if (p) { addref(o); P32(p, o); } }
static void Ctx_OMGetBlendState(CPU *c) {           // (ppBlend, BlendFactor[4], pSampleMask)
    put_ref(ARG(c, 1), ctx.blend);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), ctx.blend_factor, 16);
    if (ARG(c, 3)) P32(ARG(c, 3), ctx.sample_mask);
    RET(c, 0, 4);
}
static void Ctx_OMGetDepthStencilState(CPU *c) { put_ref(ARG(c, 1), ctx.dss); if (ARG(c, 2)) P32(ARG(c, 2), ctx.stencil_ref); RET(c, 0, 3); }
static void Ctx_RSGetState(CPU *c) { put_ref(ARG(c, 1), ctx.rast); RET(c, 0, 2); }
static void Ctx_RSGetScissorRects(CPU *c) {
    uint32_t pn = ARG(c, 1), p = ARG(c, 2);
    if (p && pn) memcpy(MEM + p, ctx.scissor, 16 * (G32(pn) < ctx.nscissors ? G32(pn) : ctx.nscissors));
    if (pn) P32(pn, ctx.nscissors);
    RET(c, 0, 3);
}
static void Ctx_IAGetVertexBuffers(CPU *c) {        // (start, n, ppVB, pStrides, pOffsets)
    uint32_t s = ARG(c, 1), n = ARG(c, 2);
    for (uint32_t i = 0; i < n; i++) {
        uint32_t k = s + i, ok = k < 32;
        if (ARG(c, 3)) put_ref(ARG(c, 3) + 4 * i, ok ? ctx.vb[k] : 0);
        if (ARG(c, 4)) P32(ARG(c, 4) + 4 * i, ok ? ctx.vb_stride[k] : 0);
        if (ARG(c, 5)) P32(ARG(c, 5) + 4 * i, ok ? ctx.vb_off[k] : 0);
    }
    RET(c, 0, 6);
}
static void Ctx_IAGetIndexBuffer(CPU *c) {
    put_ref(ARG(c, 1), ctx.ib);
    if (ARG(c, 2)) P32(ARG(c, 2), ctx.ib_fmt);
    if (ARG(c, 3)) P32(ARG(c, 3), ctx.ib_off);
    RET(c, 0, 4);
}
static void Ctx_GetPredication(CPU *c) { put_ref(ARG(c, 1), ctx.predicate); if (ARG(c, 2)) P32(ARG(c, 2), ctx.pred_value); RET(c, 0, 3); }
static void Ctx_OMSetRenderTargetsAndUnorderedAccessViews(CPU *c) {   // UAVs are not supported; render targets are
    uint32_t n = ARG(c, 1), arr = ARG(c, 2);
    if (n != 0xFFFFFFFFu) {                       // D3D11_KEEP_RENDER_TARGETS_AND_DEPTH_STENCIL
        for (uint32_t i = 0; i < 8; i++) set_one(&ctx.rtv[i], i < n && arr ? G32(arr + 4 * i) : 0);
        set_one(&ctx.dsv, ARG(c, 3));
    }
    RET(c, 0, 8);
}
static void Ctx_OMGetRenderTargetsAndUnorderedAccessViews(CPU *c) {
    uint32_t n = ARG(c, 1), arr = ARG(c, 2);
    if (arr) for (uint32_t i = 0; i < n; i++) put_ref(arr + 4 * i, i < 8 ? ctx.rtv[i] : 0);
    put_ref(ARG(c, 3), ctx.dsv);
    if (ARG(c, 6)) for (uint32_t i = 0; i < ARG(c, 5); i++) P32(ARG(c, 6) + 4 * i, 0);
    RET(c, 0, 7);
}
static void Ctx_SOGetTargets(CPU *c) { if (ARG(c, 2)) for (uint32_t i = 0; i < ARG(c, 1); i++) P32(ARG(c, 2) + 4 * i, 0); RET(c, 0, 3); }
static void Ctx_CSGetUnorderedAccessViews(CPU *c) { if (ARG(c, 3)) for (uint32_t i = 0; i < ARG(c, 2); i++) P32(ARG(c, 3) + 4 * i, 0); RET(c, 0, 4); }
static void Ctx_RSGetViewports(CPU *c) {
    uint32_t pn = ARG(c, 1), p = ARG(c, 2);
    if (p) memcpy(MEM + p, ctx.viewport, 24 * (G32(pn) < ctx.nviewports ? G32(pn) : ctx.nviewports));
    P32(pn, ctx.nviewports); RET(c, 0, 3);
}
static void Ctx_SetPredication(CPU *c) { set_one(&ctx.predicate, ARG(c, 1)); ctx.pred_value = ARG(c, 2); RET(c, 0, 3); }

static void draw_common(const char *what) {
    ctx.draws++; ctx.frame_draws++;
    if (ctx.draws == 1) fprintf(stderr, "[d3d11] first %s (vs %#x ps %#x hs %#x ds %#x topology %u)\n", what,
                                ctx.shader[ST_VS], ctx.shader[ST_PS], ctx.shader[ST_HS], ctx.shader[ST_DS], ctx.topology);
    if (ctx.shader[ST_HS] && ctx.topology >= 33) {
        static int seen; if (!seen++) fprintf(stderr, "[d3d11] first tessellated draw (topology %u: %u control points)\n", ctx.topology, ctx.topology - 32);
    }
}
static void Ctx_Draw(CPU *c) { draw_common("Draw"); mdraw(0, ARG(c, 1), 1, ARG(c, 2), 0, 0); RET(c, 0, 3); }
static void Ctx_DrawIndexed(CPU *c) { draw_common("DrawIndexed"); mdraw(1, ARG(c, 1), 1, ARG(c, 2), (int32_t)ARG(c, 3), 0); RET(c, 0, 4); }
static void Ctx_DrawInstanced(CPU *c) { draw_common("DrawInstanced"); mdraw(0, ARG(c, 1), ARG(c, 2), ARG(c, 3), 0, ARG(c, 4)); RET(c, 0, 5); }
static void Ctx_DrawIndexedInstanced(CPU *c) { draw_common("DrawIndexedInstanced"); mdraw(1, ARG(c, 1), ARG(c, 2), ARG(c, 3), (int32_t)ARG(c, 4), ARG(c, 5)); RET(c, 0, 6); }
static void Ctx_DrawAuto(CPU *c) { draw_common("DrawAuto"); RET(c, 0, 1); }

// Map: (pResource, Subresource, MapType, MapFlags, D3D11_MAPPED_SUBRESOURCE *pMapped {pData, RowPitch, DepthPitch})
static void Ctx_Map(CPU *c) {
    uint32_t r = ARG(c, 1), sub = ARG(c, 2), m = ARG(c, 5), base = 0, rp = 0, dp = 0;
    if (OBJ_KIND(r) == K_BUFFER) {
        if (FG(r, 7) && ARG(c, 3) == 4 /* WRITE_DISCARD */) FS(r, 6, mbuf_discard(r));
        base = FG(r, 6); rp = dp = FG(r, 0);
    }
    else if (OBJ_KIND(r) >= K_TEX1D && OBJ_KIND(r) <= K_TEX3D && FG(r, 12)) {
        TexDesc x = tex_desc(r); base = FG(r, 12) + sub_offset(&x, sub, &rp, &dp);
    }
    if (!base) {
        static int warned; if (warned++ < 8) fprintf(stderr, "[d3d11] Map of a resource without CPU storage (%#x kind %u)\n", r, OBJ_KIND(r));
        if (m) { P32(m, 0); P32(m + 4, 0); P32(m + 8, 0); }
        RET(c, E_INVALIDARG, 6); return;
    }
    if (m) { P32(m, base); P32(m + 4, rp); P32(m + 8, dp); }
    RET(c, S_OK, 6);
}
static void Ctx_Unmap(CPU *c) {                   // (pResource, Subresource)
    uint32_t r = ARG(c, 1), k = OBJ_KIND(r);
    if (k == K_BUFFER && FG(r, 6)) mbuf_dirty(r);
    else if (k >= K_TEX1D && k <= K_TEX3D && FG(r, 12) && tex_desc(r).usage != 3) { @autoreleasepool { mtex_from_storage(r, ARG(c, 2)); } }
    RET(c, 0, 3);
}
// UpdateSubresource(pDst, DstSubresource, pDstBox, pSrcData, SrcRowPitch, SrcDepthPitch): into CPU storage when there is
// some; GPU-only resources get their data from the backend (milestone 2).
static void Ctx_UpdateSubresource(CPU *c) {
    uint32_t r = ARG(c, 1), box = ARG(c, 3), src = ARG(c, 4);
    if (OBJ_KIND(r) == K_BUFFER) {
        uint32_t lo = box ? G32(box) : 0, hi = box ? G32(box + 12) : FG(r, 0);
        if (hi > FG(r, 0)) hi = FG(r, 0);
        if (hi > lo) {
            if (FG(r, 6)) { memcpy(MEM + FG(r, 6) + lo, MEM + src, hi - lo); mbuf_dirty(r); }
            else mbuf_write(r, lo, MEM + src, hi - lo);
        }
    } else if (OBJ_KIND(r) >= K_TEX1D && OBJ_KIND(r) <= K_TEX3D) {
        @autoreleasepool { mupdate_tex(r, ARG(c, 2), box, src, ARG(c, 5), ARG(c, 6)); }
    }
    RET(c, 0, 7);
}
static int occ_type(uint32_t q) { uint32_t k = OBJ_KIND(q), t = FG(q, 0); return (k == K_QUERY || k == K_PREDICATE) && (t == 1 || t == 5); }
static void Ctx_Begin(CPU *c) { uint32_t q = ARG(c, 1); if (q && occ_type(q)) mquery_begin(q); RET(c, 0, 2); }
static void Ctx_End(CPU *c) { uint32_t q = ARG(c, 1); if (q && occ_type(q)) mquery_end(q); RET(c, 0, 2); }
static void Ctx_GetData(CPU *c) {                   // (pAsync, pData, DataSize, flags)
    uint32_t q = ARG(c, 1), p = ARG(c, 2), n = ARG(c, 3);
    if (p && n) {
        memset(MEM + p, 0, n);
        uint32_t type = FG(q, 0);
        switch (type) {
        case 0: P32(p, 1); break;                                          // EVENT: done
        case 1: if (n >= 8) { uint64_t v; if (mquery_get(q, &v)) { P32(p, (uint32_t)v); P32(p + 4, (uint32_t)(v >> 32)); } else P32(p, 100000); } break;  // OCCLUSION
        case 3: if (n >= 12) { P32(p, 1000000000); P32(p + 8, 0); } break; // TIMESTAMP_DISJOINT: 1 GHz, not disjoint
        case 5: { uint64_t v; P32(p, mquery_get(q, &v) ? v != 0 : 1); } break;   // OCCLUSION_PREDICATE
        default: break;
        }
    }
    RET(c, S_OK, 5);
}
static void Ctx_GetType(CPU *c) { RET(c, 0 /* IMMEDIATE */, 1); }
static void Ctx_GetContextFlags(CPU *c) { RET(c, 0, 1); }
static void Ctx_Flush(CPU *c) { RET(c, 0, 1); }
static void Ctx_ClearState(CPU *c) {
    for (int s = 0; s < NSTAGE; s++) {
        set_one(&ctx.shader[s], 0);
        for (int i = 0; i < 14; i++) set_one(&ctx.cb[s][i], 0);
        for (int i = 0; i < 128; i++) set_one(&ctx.srv[s][i], 0);
        for (int i = 0; i < 16; i++) set_one(&ctx.samp[s][i], 0);
    }
    for (int i = 0; i < 32; i++) set_one(&ctx.vb[i], 0);
    for (int i = 0; i < 8; i++) set_one(&ctx.rtv[i], 0);
    set_one(&ctx.ib, 0); set_one(&ctx.layout, 0); set_one(&ctx.dsv, 0);
    set_one(&ctx.blend, 0); set_one(&ctx.dss, 0); set_one(&ctx.rast, 0); set_one(&ctx.predicate, 0);
    ctx.topology = 0; ctx.nviewports = ctx.nscissors = 0;
    RET(c, 0, 1);
}
static void Ctx_ClearRenderTargetView(CPU *c) { float col[4]; memcpy(col, MEM + ARG(c, 2), 16); @autoreleasepool { mclear_rtv(ARG(c, 1), col); } RET(c, 0, 3); }
static void Ctx_ClearDepthStencilView(CPU *c) {    // (dsv, flags, FLOAT depth, UINT8 stencil)
    uint32_t zb = ARG(c, 3); float z; memcpy(&z, &zb, 4);
    @autoreleasepool { mclear_dsv(ARG(c, 1), ARG(c, 2), z, (uint8_t)ARG(c, 4)); } RET(c, 0, 5);
}
static void Ctx_CopyResource(CPU *c) { @autoreleasepool { mcopy_resource(ARG(c, 1), ARG(c, 2)); } RET(c, 0, 3); }
static void Ctx_CopySubresourceRegion(CPU *c) {    // (dst, dstSub, x, y, z, src, srcSub, pSrcBox)
    @autoreleasepool { mcopy_region(ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), ARG(c, 5), ARG(c, 6), ARG(c, 7), ARG(c, 8)); } RET(c, 0, 9);
}
static void Ctx_GenerateMips(CPU *c) { @autoreleasepool { mgenerate_mips(ARG(c, 1)); } RET(c, 0, 2); }
static void Ctx_GetDevice(CPU *c) { addref(g_device); P32(ARG(c, 1), g_device); RET(c, 0, 2); }

// ---- resources / views / shaders: small accessors -----------------------------------------------------------------
static void Child_GetDevice(CPU *c) { uint32_t d = OBJ_DEV(COM_THIS(c)); if (!d) d = g_device; addref(d); P32(ARG(c, 1), d); RET(c, 0, 2); }
static void Res_GetType(CPU *c) {
    uint32_t k = OBJ_KIND(COM_THIS(c));
    P32(ARG(c, 1), k == K_BUFFER ? 1 : k == K_TEX1D ? 2 : k == K_TEX2D ? 3 : k == K_TEX3D ? 4 : 0); RET(c, 0, 2);
}
static void Res_SetEvictionPriority(CPU *c) { RET(c, 0, 2); }
static void Res_GetEvictionPriority(CPU *c) { RET(c, 0, 1); }
static void Buffer_GetDesc(CPU *c) { memcpy(MEM + ARG(c, 1), MEM + F(COM_THIS(c), 0), 24); RET(c, 0, 2); }
static void Tex1D_GetDesc(CPU *c) { memcpy(MEM + ARG(c, 1), MEM + F(COM_THIS(c), 0), 32); RET(c, 0, 2); }
static void Tex2D_GetDesc(CPU *c) { memcpy(MEM + ARG(c, 1), MEM + F(COM_THIS(c), 0), 44); RET(c, 0, 2); }
static void Tex3D_GetDesc(CPU *c) { memcpy(MEM + ARG(c, 1), MEM + F(COM_THIS(c), 0), 36); RET(c, 0, 2); }
static void View_GetResource(CPU *c) { uint32_t r = FG(COM_THIS(c), 0); addref(r); P32(ARG(c, 1), r); RET(c, 0, 2); }
static void View_GetDesc(CPU *c) {
    uint32_t v = COM_THIS(c), out = ARG(c, 1), words = OBJ_KIND(v) == K_SRV || OBJ_KIND(v) == K_DSV ? 6 : 5;
    memset(MEM + out, 0, 4 * words);
    if (FG(v, 10)) memcpy(MEM + out, MEM + F(v, 1), 4 * words);
    else {   // NULL desc at creation: the resource's own format, whole-resource view
        uint32_t r = FG(v, 0); TexDesc x = OBJ_KIND(r) == K_BUFFER ? (TexDesc){0} : tex_desc(r);
        P32(out, x.fmt);
        P32(out + 4, OBJ_KIND(r) == K_BUFFER ? 1 : OBJ_KIND(r) == K_TEX1D ? 2 : OBJ_KIND(r) == K_TEX3D ? (OBJ_KIND(v) == K_SRV ? 7 : 8) :
                     x.samples > 1 ? (OBJ_KIND(v) == K_SRV ? 6 : OBJ_KIND(v) == K_DSV ? 5 : 6) : (OBJ_KIND(v) == K_SRV ? 4 : OBJ_KIND(v) == K_DSV ? 3 : 4));
    }
    RET(c, 0, 2);
}
static void State_GetDesc(CPU *c) {
    uint32_t o = COM_THIS(c), k = OBJ_KIND(o), words = k == K_BLEND ? 66 : k == K_DSS ? 13 : k == K_RAST ? 10 : 13;
    memcpy(MEM + ARG(c, 1), MEM + F(o, 0), 4 * words); RET(c, 0, 2);
}
static void Query_GetDesc(CPU *c) { P32(ARG(c, 1), FG(COM_THIS(c), 0)); P32(ARG(c, 1) + 4, FG(COM_THIS(c), 1)); RET(c, 0, 2); }
static void Query_GetDataSize(CPU *c) {
    static const uint32_t sz[] = {4, 8, 8, 16, 88, 4, 16, 4, 16, 16, 16, 16, 4, 4, 4, 4};   // D3D11_QUERY_EVENT ..
    uint32_t t = FG(COM_THIS(c), 0); RET(c, t < sizeof sz / sizeof *sz ? sz[t] : 0, 1);
}

// QueryInterface for device children: the object itself for its own IID / ID3D11DeviceChild / IUnknown; textures and
// buffers also answer IDXGIResource / IDXGISurface (UE3 asks the back buffer for a surface).
static const uint32_t IID_ID3D11DeviceChild_[4] = {0x1841e5c8, 0x4a3b16b0, 0x8e700cbc, 0xae86a2ee};
static const uint32_t IID_ID3D11Resource_[4] = {0xdc8e63f3, 0x47c1d1d2, 0x1ecc6f8b, 0xd52e4bd4};
static void Child_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1), k = OBJ_KIND(o);
    static const uint32_t *const own[K_COUNT] = {
        [K_BUFFER] = ID3D11Buffer_iid, [K_TEX1D] = ID3D11Texture1D_iid, [K_TEX2D] = ID3D11Texture2D_iid, [K_TEX3D] = ID3D11Texture3D_iid,
        [K_SRV] = ID3D11ShaderResourceView_iid, [K_RTV] = ID3D11RenderTargetView_iid, [K_DSV] = ID3D11DepthStencilView_iid,
        [K_UAV] = ID3D11UnorderedAccessView_iid, [K_VS] = ID3D11VertexShader_iid, [K_HS] = ID3D11HullShader_iid,
        [K_DS] = ID3D11DomainShader_iid, [K_GS] = ID3D11GeometryShader_iid, [K_PS] = ID3D11PixelShader_iid,
        [K_CS] = ID3D11ComputeShader_iid, [K_LAYOUT] = ID3D11InputLayout_iid, [K_SAMPLER] = ID3D11SamplerState_iid,
        [K_BLEND] = ID3D11BlendState_iid, [K_DSS] = ID3D11DepthStencilState_iid, [K_RAST] = ID3D11RasterizerState_iid,
        [K_QUERY] = ID3D11Query_iid, [K_PREDICATE] = ID3D11Predicate_iid, [K_CONTEXT] = ID3D11DeviceContext_iid,
        [K_LINKAGE] = ID3D11ClassLinkage_iid};
    int is_res = k == K_BUFFER || k == K_TEX1D || k == K_TEX2D || k == K_TEX3D;
    if (iid_is(g, IID_IUnknown_) || iid_is(g, IID_ID3D11DeviceChild_) || (own[k] && iid_is(g, own[k])) || (is_res && iid_is(g, IID_ID3D11Resource_))) {
        addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return;
    }
    if (is_res && (iid_is(g, IDXGIResource_iid) || iid_is(g, IDXGISurface_iid) || iid_is(g, IDXGISurface1_iid) || iid_is(g, IDXGIObject_iid))) {
        // companion DXGI surface: [0] the resource
        uint32_t s = newobj(K_SURFACE, OBJ_DEV(o), 2); addref(o); FS(s, 0, o);
        P32(ARG(c, 2), s); RET(c, S_OK, 3); return;
    }
    char who[32]; snprintf(who, sizeof who, "object kind %u", k);
    log_iid(who, g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void Surface_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1), r = FG(o, 0);
    if (iid_is(g, IDXGIResource_iid) || iid_is(g, IDXGISurface_iid) || iid_is(g, IDXGISurface1_iid) || iid_is(g, IDXGIObject_iid) || iid_is(g, IID_IUnknown_)) {
        addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return;
    }
    addref(r); P32(ARG(c, 2), r); RET(c, S_OK, 3);      // back to the D3D11 resource
}
static void Surface_GetDesc(CPU *c) {                    // DXGI_SURFACE_DESC {Width, Height, Format, SampleDesc}
    TexDesc x = tex_desc(FG(COM_THIS(c), 0)); uint32_t p = ARG(c, 1);
    P32(p, x.w); P32(p + 4, x.h); P32(p + 8, x.fmt); P32(p + 12, x.samples); P32(p + 16, 0); RET(c, S_OK, 2);
}

// Destroyed objects' headers are freed GRAVE_DELAY presents later (a draw already encoded may still name the handle).
// They used to be kept forever: texture streaming creates and drops textures and views all the time, so after about an
// hour the guest heap's ownership ledger (one entry per block ever carved) overflowed and the game aborted.
// ~/Library/Logs/ArkhamOrigins/keep-headers (read at launch) restores the old behaviour.
#define GRAVE_DELAY 4
static uint32_t *grave; static uint64_t *grave_at; static uint32_t ngrave, capgrave; static uint64_t grave_freed, present_count;
static pthread_mutex_t grave_mu = PTHREAD_MUTEX_INITIALIZER;
static int keep_headers(void) {
    static int v = -1;
    if (v < 0) {
        const char *home = getenv("HOME"); char fp[1024];
        snprintf(fp, sizeof fp, "%s/Library/Logs/ArkhamOrigins/keep-headers", home ? home : "/tmp");
        v = access(fp, F_OK) == 0;
        if (v) fprintf(stderr, "[d3d11] keep-headers: destroyed objects are never freed\n");
    }
    return v;
}
static void grave_push(uint32_t o) {
    if (keep_headers()) return;
    pthread_mutex_lock(&grave_mu);
    if (ngrave == capgrave) {
        capgrave = capgrave ? capgrave * 2 : 1024;
        grave = realloc(grave, capgrave * sizeof *grave); grave_at = realloc(grave_at, capgrave * sizeof *grave_at);
    }
    grave[ngrave] = o; grave_at[ngrave++] = __atomic_load_n(&present_count, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&grave_mu);
}
static void grave_sweep(void) {          // at Present
    uint64_t now = __atomic_add_fetch(&present_count, 1, __ATOMIC_RELAXED);
    pthread_mutex_lock(&grave_mu);
    uint32_t keep = 0;
    for (uint32_t i = 0; i < ngrave; i++) {
        uint32_t o = grave[i];
        if (grave_at[i] + GRAVE_DELAY <= now && G32(o + 4) == 0) { gfree(o); grave_freed++; }   // contents stay until reused
        else if (grave_at[i] + GRAVE_DELAY <= now) { /* revived (should not happen): keep the header for good */ }
        else { grave[keep] = o; grave_at[keep++] = grave_at[i]; }
    }
    ngrave = keep;
    pthread_mutex_unlock(&grave_mu);
}

static void destroy(uint32_t o) {
    uint32_t k = OBJ_KIND(o);
    if (k < K_COUNT) __atomic_fetch_sub(&live[k], 1, __ATOMIC_RELAXED);
    switch (k) {
    case K_SRV: case K_RTV: case K_DSV: case K_UAV: case K_SURFACE: release(FG(o, 0)); break;
    case K_BUFFER:
        if (FG(o, 7)) { mbuf_free_versions(o); FS(o, 6, 0); }
        else if (FG(o, 6)) { gfree(FG(o, 6)); FS(o, 6, 0); }
        break;
    case K_TEX1D: case K_TEX2D: case K_TEX3D: if (FG(o, 12)) { gfree(FG(o, 12)); FS(o, 12, 0); } break;
    case K_VS: case K_HS: case K_DS: case K_GS: case K_PS: case K_CS: case K_LAYOUT: return;   // cached by address, kept
    default: break;   // singletons and shaders stay (the backend's caches are keyed by them)
    }
    @autoreleasepool { mrelease(o); }
    priv_forget(o);
    switch (k) {   // the header is freed a few frames later; device singletons and the backbuffer are never destroyed
    case K_BUFFER: case K_TEX1D: case K_TEX2D: case K_TEX3D: case K_SRV: case K_RTV: case K_DSV: case K_UAV: case K_SURFACE:
    case K_SAMPLER: case K_BLEND: case K_DSS: case K_RAST: case K_QUERY: case K_PREDICATE: case K_COUNTER:
        grave_push(o); break;
    default: break;
    }
}

// ---- swap chain ---------------------------------------------------------------------------------------------------
static uint32_t backbuffer_get(void) {
    if (!g_backbuffer) {
        uint32_t s = g_swap, d = gmalloc(44);
        uint32_t w[11] = {FG(s, 0), FG(s, 1), 1, 1, FG(s, 4), FG(s, 7) ? FG(s, 7) : 1, FG(s, 8), 0 /* DEFAULT */, 0x20 /* RENDER_TARGET */ | 0x8, 0, 0};
        memcpy(MEM + d, w, 44);
        g_backbuffer = new_texture2d(g_device, d, 1);
        gfree(d);
        addref(g_backbuffer);            // the swap chain's own reference
    }
    return g_backbuffer;
}
static void Swap_QI(CPU *c) {
    uint32_t o = COM_THIS(c), g = ARG(c, 1);
    if (iid_is(g, IID_IUnknown_) || iid_is(g, IDXGIObject_iid) || iid_is(g, IDXGISwapChain_iid)) { addref(o); P32(ARG(c, 2), o); RET(c, S_OK, 3); return; }
    log_iid("swapchain", g); P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3);
}
static void Swap_GetBuffer(CPU *c) { uint32_t b = backbuffer_get(); addref(b); P32(ARG(c, 3), b); RET(c, S_OK, 4); }
static void Swap_GetDesc(CPU *c) { memcpy(MEM + ARG(c, 1), MEM + F(COM_THIS(c), 0), 60); RET(c, S_OK, 2); }
static void Swap_SetFullscreenState(CPU *c) { FS(COM_THIS(c), 15, ARG(c, 1)); RET(c, S_OK, 3); }
static void Swap_GetFullscreenState(CPU *c) {
    if (ARG(c, 1)) P32(ARG(c, 1), FG(COM_THIS(c), 15));
    if (ARG(c, 2)) { uint32_t o = FG(COM_THIS(c), 15) ? output_get() : 0; addref(o); P32(ARG(c, 2), o); }
    RET(c, S_OK, 3);
}
static void Swap_ResizeBuffers(CPU *c) {          // (count, w, h, fmt, flags)
    uint32_t s = COM_THIS(c);
    if (ARG(c, 1)) FS(s, 10, ARG(c, 1));
    if (ARG(c, 2)) FS(s, 0, ARG(c, 2));
    if (ARG(c, 3)) FS(s, 1, ARG(c, 3));
    if (ARG(c, 4)) FS(s, 4, ARG(c, 4));
    FS(s, 14, ARG(c, 5));
    if (g_backbuffer) { release(g_backbuffer); g_backbuffer = 0; }
    mresize(FG(s, 0), FG(s, 1));
    fprintf(stderr, "[d3d11] ResizeBuffers %ux%u fmt %u\n", FG(s, 0), FG(s, 1), FG(s, 4));
    RET(c, S_OK, 6);
}
static void Swap_ResizeTarget(CPU *c) { RET(c, S_OK, 2); }
static void Swap_GetContainingOutput(CPU *c) { uint32_t o = output_get(); addref(o); P32(ARG(c, 1), o); RET(c, S_OK, 2); }
static void Swap_GetDevice(CPU *c) { addref(g_device); P32(ARG(c, 2), g_device); RET(c, S_OK, 3); }
static void Swap_GetFrameStatistics(CPU *c) { RET(c, DXGI_ERROR_UNSUPPORTED, 2); }
static void Swap_GetLastPresentCount(CPU *c) { P32(ARG(c, 1), (uint32_t)ctx.frames); RET(c, S_OK, 2); }

void gheap_report(void);
static void Swap_Present(CPU *c) {                // (SyncInterval, Flags)
    ctx.frames++;
    if (ctx.frames == 1) fprintf(stderr, "[checkpoint] first D3D11 Present (%llu draws)\n", (unsigned long long)ctx.frame_draws);
    { extern void origins_report_language(void) __attribute__((weak)); if ((ctx.frames == 300 || ctx.frames == 3000) && origins_report_language) origins_report_language(); }
    if (ctx.frames == 1 || ctx.frames == 300 || ctx.frames == 1200 || ctx.frames == 1500 || ctx.frames % 3000 == 0) {
        char w[48]; snprintf(w, sizeof w, "up to frame %llu", (unsigned long long)ctx.frames); dump_calls(w);
    }
    if (ctx.frames % 300 == 0) {
        fprintf(stderr, "[d3d11] frame %llu: %llu draws; live buffers %u tex2d %u srv %u rtv %u shaders vs %u ps %u hs %u ds %u gs %u\n",
                (unsigned long long)ctx.frames, (unsigned long long)ctx.frame_draws, live[K_BUFFER], live[K_TEX2D], live[K_SRV], live[K_RTV],
                made[K_VS], made[K_PS], made[K_HS], made[K_DS], made[K_GS]);
    }
    if (ctx.frames % 3000 == 0) {
        fprintf(stderr, "[d3d11]   created so far: buffers %u tex2d %u srv %u rtv %u dsv %u samplers %u states %u/%u/%u queries %u layouts %u (%u distinct); headers freed %llu, waiting %u\n",
                made[K_BUFFER], made[K_TEX2D], made[K_SRV], made[K_RTV], made[K_DSV], made[K_SAMPLER], made[K_BLEND], made[K_DSS], made[K_RAST],
                made[K_QUERY], layouts_asked, made[K_LAYOUT], (unsigned long long)grave_freed, ngrave);
        gheap_report();
    }
    ctx.frame_draws = 0;
    mpresent(g_backbuffer);
    if (pace_mode == 2) pace_wait();
    grave_sweep();
    if (0) {   // (pre-Metal pacing, kept for reference)
        static double next; struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        double now = ts.tv_sec + ts.tv_nsec * 1e-9, period = 1.0 / (ao_display_refresh() > 0 ? ao_display_refresh() : 60);
        if (next > now) { struct timespec d = {0, (long)((next - now) * 1e9)}; nanosleep(&d, NULL); now = next; }
        next = (next > now - period ? next : now) + period;
    }
    RET(c, S_OK, 3);
}

// =====================================================================================================================
// ---- Metal backend ----------------------------------------------------------------------------------------------------
// =====================================================================================================================
// Host objects (MTLBuffer/MTLTexture/views/states/shader functions) hang off the guest object's address in `hobj`.
// One recursive lock covers the backend: resources can be created on loading threads while the render thread draws.
//
// Buffers: every buffer has CPU contents (guest storage for DYNAMIC/STAGING, a host shadow otherwise). A changed
// buffer is re-uploaded when a draw next uses it: small ones into this frame's ring (rename on every change, which is
// exactly D3D's WRITE_DISCARD semantics), large ones into a fresh MTLBuffer.
// Textures: MTLTexture per resource; uploads and copies go through blit encoders in command order.

static id<MTLDevice> mdev;
static id<MTLCommandQueue> mqueue;
static CAMetalLayer *mlayer;
static id<MTLCommandBuffer> mcmd;
static id<MTLRenderCommandEncoder> menc;
static id<MTLBlitCommandEncoder> mblit;
static MTLCompileOptions *mcopts;
static dispatch_semaphore_t minflight;
// open-addressing table guest handle -> retained host object (was an NSDictionary keyed by NSNumber: ~10% of the
// render thread went to boxing, hashing and autoreleasing in the lookups)
typedef struct { uint32_t key; CFTypeRef val; } HSlot;     // key 0 = empty, 1 = deleted (guest handles are never 0/1)
static HSlot *htab; static uint32_t hcap, hcount, hused;
static void htab_put_raw(uint32_t k, CFTypeRef v) {
    uint32_t m = hcap - 1, i = (k * 2654435761u) & m;
    while (htab[i].key > 1) i = (i + 1) & m;
    if (htab[i].key == 0) hused++;
    htab[i].key = k; htab[i].val = v; hcount++;
}
static void htab_grow(void) {
    HSlot *old = htab; uint32_t oc = hcap;
    hcap = hcap ? (hcount * 4 > hcap ? hcap * 2 : hcap) : 4096;
    htab = calloc(hcap, sizeof *htab); hcount = hused = 0;
    for (uint32_t i = 0; i < oc; i++) if (old[i].key > 1) htab_put_raw(old[i].key, old[i].val);
    free(old);
}
static inline CFTypeRef htab_get(uint32_t k) {
    if (!hcap || k < 2) return NULL;
    uint32_t m = hcap - 1, i = (k * 2654435761u) & m;
    for (;;) { uint32_t kk = htab[i].key; if (kk == k) return htab[i].val; if (!kk) return NULL; i = (i + 1) & m; }
}
static void htab_del(uint32_t k) {
    if (!hcap || k < 2) return;
    uint32_t m = hcap - 1, i = (k * 2654435761u) & m;
    for (;;) { uint32_t kk = htab[i].key; if (!kk) return; if (kk == k) { CFRelease(htab[i].val); htab[i].val = NULL; htab[i].key = 1; hcount--; return; } i = (i + 1) & m; }
}
static void htab_set(uint32_t k, id v) {
    if (k < 2) return;
    if (!v) { htab_del(k); return; }
    CFTypeRef nv = CFBridgingRetain(v);
    if (hcap) {
        uint32_t m = hcap - 1, i = (k * 2654435761u) & m;
        for (;;) { uint32_t kk = htab[i].key; if (kk == k) { CFRelease(htab[i].val); htab[i].val = nv; return; } if (!kk) break; i = (i + 1) & m; }
    }
    if ((hused + 1) * 4 >= hcap * 3) htab_grow();
    htab_put_raw(k, nv);
}
// uint64 -> retained object (pipeline cache); no boxing on the per-draw lookup
typedef struct { uint64_t k; CFTypeRef v; } U64Slot;
typedef struct { U64Slot *t; uint32_t cap, n; } U64Map;
static U64Map pso_cache;
static CFTypeRef u64_get(U64Map *m, uint64_t k) {
    if (!m->cap) return NULL;
    uint32_t mask = m->cap - 1, i = (uint32_t)(k ^ (k >> 29)) & mask;
    for (;;) { if (!m->t[i].v) return NULL; if (m->t[i].k == k) return m->t[i].v; i = (i + 1) & mask; }
}
static void u64_set(U64Map *m, uint64_t k, id v) {
    if ((m->n + 1) * 4 >= m->cap * 3) {
        U64Slot *old = m->t; uint32_t oc = m->cap;
        m->cap = oc ? oc * 2 : 1024; m->t = calloc(m->cap, sizeof *m->t); m->n = 0;
        for (uint32_t j = 0; j < oc; j++) if (old[j].v) {
            uint32_t mask = m->cap - 1, i = (uint32_t)(old[j].k ^ (old[j].k >> 29)) & mask;
            while (m->t[i].v) i = (i + 1) & mask;
            m->t[i] = old[j]; m->n++;
        }
        free(old);
    }
    uint32_t mask = m->cap - 1, i = (uint32_t)(k ^ (k >> 29)) & mask;
    while (m->t[i].v && m->t[i].k != k) i = (i + 1) & mask;
    CFTypeRef nv = CFBridgingRetain(v);
    if (m->t[i].v) CFRelease(m->t[i].v); else m->n++;
    m->t[i].k = k; m->t[i].v = nv;
}
static id<MTLBuffer> mring[3]; static uint32_t ring_i, ring_off;
#define MRING_SIZE (96u << 20)
static uint64_t mframe;               // frame counter (ring generation)
static id<MTLBuffer> zero_vb;         // VS attributes the input layout does not feed
static id<MTLTexture> dummy_tex[4];   // 2D, 2D array, cube, 3D
static id<MTLSamplerState> default_samp;
static id<MTLDepthStencilState> dss_off;
static int mtrace;
static uint64_t m_draws_done, m_draws_skipped;
enum { SK_STATE, SK_PASS, SK_PIPE, SK_SCISSOR, SK_COMPILING, SK_N };
static uint64_t m_skip[SK_N];
static const char *const sk_name[SK_N] = {"state", "no-target", "pipeline", "scissor", "compiling"};
static void skip(int why) {
    m_draws_skipped++; m_skip[why]++;
    if (m_skip[why] == 1) fprintf(stderr, "[d3d11-metal] first draw skipped: %s (vs %#x ps %#x hs %#x gs %#x topology %u ib %#x rtv0 %#x dsv %#x)\n", sk_name[why],
                                  ctx.shader[ST_VS], ctx.shader[ST_PS], ctx.shader[ST_HS], ctx.shader[ST_GS], ctx.topology, ctx.ib, ctx.rtv[0], ctx.dsv);
}
static volatile int m_phase; static volatile uint64_t m_phase_ns;   // watchdog: what the renderer is doing
static void phase(int p) { m_phase = p; m_phase_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static pthread_mutex_t m11lock;
static void m11lock_init(void) { pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&m11lock, &a); }
static pthread_once_t m11lock_once = PTHREAD_ONCE_INIT;
#define MLOCK pthread_once(&m11lock_once, m11lock_init); pthread_mutex_lock(&m11lock);
#define MUNLOCK pthread_mutex_unlock(&m11lock);

@interface D11Buf : NSObject { @public
    uint32_t size; uint8_t *shadow; int own; int dirty;
    id<MTLBuffer> cur; NSUInteger off; uint64_t cur_frame; int in_ring; uint64_t version; uint32_t nup;
    int zc, nv, cv; uint32_t vg[24]; uint64_t vframe[24]; id<MTLBuffer> vb[24];
    id<MTLTexture> tb; uint64_t tb_version; uint32_t tb_key;
}
@end
@implementation D11Buf
- (void)dealloc { if (own) free(shadow); }
@end
@interface D11Tex : NSObject { @public id<MTLTexture> tex; TexDesc d; MTLPixelFormat pf; int depth, stencil, kind; } @end
@implementation D11Tex @end
@interface D11View : NSObject { @public id<MTLTexture> tex; NSUInteger level, slice, plane; uint32_t res; int is_buffer; uint32_t first, num, fmt; } @end
@implementation D11View @end
@interface D11Shader : NSObject { @public DxInfo info; int ok; int ntex; uint8_t texslot[DX_MAX_SRV]; uint32_t user_in; uint64_t hash; id kpso; NSMutableDictionary<NSNumber *, id<MTLFunction>> *fns; } @end
@implementation D11Shader @end

static inline id hget(uint32_t o) { return (__bridge id)htab_get(o); }
static void hput(uint32_t o, id v) { htab_set(o, v); }

// ---- formats ------------------------------------------------------------------------------------------------------------
static MTLPixelFormat pf_of(uint32_t f, int depth_bind) {
    switch (f) {
    case 1: case 2: case 5: case 6: return MTLPixelFormatRGBA32Float;
    case 3: case 7: return MTLPixelFormatRGBA32Uint;
    case 4: case 8: return MTLPixelFormatRGBA32Sint;
    case 9: case 10: return MTLPixelFormatRGBA16Float;
    case 11: return MTLPixelFormatRGBA16Unorm;
    case 12: return MTLPixelFormatRGBA16Uint;
    case 13: return MTLPixelFormatRGBA16Snorm;
    case 14: return MTLPixelFormatRGBA16Sint;
    case 15: case 16: return MTLPixelFormatRG32Float;
    case 17: return MTLPixelFormatRG32Uint;
    case 18: return MTLPixelFormatRG32Sint;
    case 19: case 20: case 21: return MTLPixelFormatDepth32Float_Stencil8;
    case 22: return MTLPixelFormatX32_Stencil8;
    case 23: case 24: return MTLPixelFormatRGB10A2Unorm;
    case 25: return MTLPixelFormatRGB10A2Uint;
    case 26: return MTLPixelFormatRG11B10Float;
    case 27: case 28: return MTLPixelFormatRGBA8Unorm;
    case 29: return MTLPixelFormatRGBA8Unorm_sRGB;
    case 30: return MTLPixelFormatRGBA8Uint;
    case 31: return MTLPixelFormatRGBA8Snorm;
    case 32: return MTLPixelFormatRGBA8Sint;
    case 33: case 34: return MTLPixelFormatRG16Float;
    case 35: return MTLPixelFormatRG16Unorm;
    case 36: return MTLPixelFormatRG16Uint;
    case 37: return MTLPixelFormatRG16Snorm;
    case 38: return MTLPixelFormatRG16Sint;
    case 39: return depth_bind ? MTLPixelFormatDepth32Float : MTLPixelFormatR32Float;
    case 40: return MTLPixelFormatDepth32Float;
    case 41: return MTLPixelFormatR32Float;
    case 42: return MTLPixelFormatR32Uint;
    case 43: return MTLPixelFormatR32Sint;
    case 44: case 45: case 46: return MTLPixelFormatDepth32Float_Stencil8;   // no D24S8 on Apple GPUs
    case 47: return MTLPixelFormatX32_Stencil8;
    case 48: case 49: return MTLPixelFormatRG8Unorm;
    case 50: return MTLPixelFormatRG8Uint;
    case 51: return MTLPixelFormatRG8Snorm;
    case 52: return MTLPixelFormatRG8Sint;
    case 53: return depth_bind ? MTLPixelFormatDepth16Unorm : MTLPixelFormatR16Float;
    case 54: return MTLPixelFormatR16Float;
    case 55: return MTLPixelFormatDepth16Unorm;
    case 56: return MTLPixelFormatR16Unorm;
    case 57: return MTLPixelFormatR16Uint;
    case 58: return MTLPixelFormatR16Snorm;
    case 59: return MTLPixelFormatR16Sint;
    case 60: case 61: return MTLPixelFormatR8Unorm;
    case 62: return MTLPixelFormatR8Uint;
    case 63: return MTLPixelFormatR8Snorm;
    case 64: return MTLPixelFormatR8Sint;
    case 65: return MTLPixelFormatA8Unorm;
    case 67: return MTLPixelFormatRGB9E5Float;
    case 70: case 71: return MTLPixelFormatBC1_RGBA;
    case 72: return MTLPixelFormatBC1_RGBA_sRGB;
    case 73: case 74: return MTLPixelFormatBC2_RGBA;
    case 75: return MTLPixelFormatBC2_RGBA_sRGB;
    case 76: case 77: return MTLPixelFormatBC3_RGBA;
    case 78: return MTLPixelFormatBC3_RGBA_sRGB;
    case 79: case 80: return MTLPixelFormatBC4_RUnorm;
    case 81: return MTLPixelFormatBC4_RSnorm;
    case 82: case 83: return MTLPixelFormatBC5_RGUnorm;
    case 84: return MTLPixelFormatBC5_RGSnorm;
    case 85: return MTLPixelFormatB5G6R5Unorm;
    case 86: return MTLPixelFormatBGR5A1Unorm;
    case 87: case 88: case 90: case 92: return MTLPixelFormatBGRA8Unorm;
    case 91: case 93: return MTLPixelFormatBGRA8Unorm_sRGB;
    case 94: case 95: return MTLPixelFormatBC6H_RGBUfloat;
    case 96: return MTLPixelFormatBC6H_RGBFloat;
    case 97: case 98: return MTLPixelFormatBC7_RGBAUnorm;
    case 99: return MTLPixelFormatBC7_RGBAUnorm_sRGB;
    case 115: return MTLPixelFormatABGR4Unorm;
    default: return MTLPixelFormatInvalid;
    }
}
static int pf_is_depth(MTLPixelFormat p) {
    return p == MTLPixelFormatDepth32Float || p == MTLPixelFormatDepth16Unorm || p == MTLPixelFormatDepth32Float_Stencil8;
}
static int fmt_no_alpha(uint32_t f) { return f == 88 || f == 92 || f == 93; }   // B8G8R8X8: alpha reads as 1

// ---- frame ring ---------------------------------------------------------------------------------------------------------
static int ring_fits(uint32_t n) { return ((ring_off + 255u) & ~255u) + n <= MRING_SIZE; }
static NSUInteger ring_put(const void *p, uint32_t n) {     // caller checked ring_fits
    uint32_t a = (ring_off + 255u) & ~255u;
    memcpy((uint8_t *)mring[ring_i].contents + a, p, n);
    ring_off = a + n;
    return a;
}

// ---- command buffer / encoders ------------------------------------------------------------------------------------------
static int cap_on; static FILE *cap_txt; static void cap_pass_end(void);
// GPU timing of every encoder in the frame after a capture (Metal stage-boundary timestamps, ns on Apple GPUs)
typedef struct { char desc[200]; int draws; uint32_t vs, ps; int compute; } TsInfo;
static int ts_state;                      // 0 idle, 1 armed (start with the next frame), 2 timing this frame
static id<MTLCounterSampleBuffer> ts_sb; static TsInfo ts_info[1024]; static int ts_n, ts_cur = -1;
static const char *pf_name(MTLPixelFormat p);
static int ts_slot(void) {                // next sample pair, or -1
    if (ts_state != 2 || ts_n >= 1024) return -1;
    if (!ts_sb) return -1;
    ts_cur = ts_n++; memset(&ts_info[ts_cur], 0, sizeof ts_info[ts_cur]);
    return ts_cur;
}
static void end_render(void) { if (menc) { [menc endEncoding]; menc = nil; if (cap_on) cap_pass_end(); } }
static void end_blit(void) { if (mblit) { [mblit endEncoding]; mblit = nil; } }
static void end_all(void) { end_render(); end_blit(); }
// GPU fault/hang diagnostics: every command buffer reports per-encoder execution status; encoders are labelled with their
// pass, and every draw leaves a signpost naming its shaders, so a failing or stuck buffer can be traced to the draw.
static id<MTLCommandBuffer> last_cmd; static uint64_t last_cmd_frame, m_gpu_us, m_cpu_ns, m_frame_start;
static void cmd_report(id<MTLCommandBuffer> b, const char *why) {
    fprintf(stderr, "[d3d11-metal] GPU %s: frame %llu status %ld error %s\n", why, (unsigned long long)last_cmd_frame, (long)b.status,
            b.error ? b.error.localizedDescription.UTF8String : "none");
    NSArray *infos = b.error.userInfo[MTLCommandBufferEncoderInfoErrorKey];
    for (id<MTLCommandBufferEncoderInfo> i in infos) {
        if (i.errorState == MTLCommandEncoderErrorStateCompleted) continue;
        NSArray<NSString *> *sp = i.debugSignposts;
        fprintf(stderr, "[d3d11-metal]   encoder \"%s\" state %ld, %lu draws; last:", i.label.UTF8String ?: "", (long)i.errorState, (unsigned long)sp.count);
        for (NSUInteger k = sp.count > 6 ? sp.count - 6 : 0; k < sp.count; k++) fprintf(stderr, " [%s]", sp[k].UTF8String);
        fprintf(stderr, "\n");
    }
}
static NSMutableArray<id<MTLCommandBuffer>> *inflight; static pthread_mutex_t inflight_lock = PTHREAD_MUTEX_INITIALIZER;
#include <mach/mach.h>
void gheap_report(void);
static void mem_report(void) {
    task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    uint64_t foot = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint : 0;
    fprintf(stderr, "[d3d11-metal]   memory: metal allocated %llu MB (working set limit %llu MB), process footprint %llu MB\n",
            (unsigned long long)(mdev.currentAllocatedSize >> 20), (unsigned long long)(mdev.recommendedMaxWorkingSetSize >> 20), (unsigned long long)(foot >> 20));
}
static void ensure_cmd11(void) {
    if (mcmd) return;
    MTLCommandBufferDescriptor *d = [MTLCommandBufferDescriptor new];
    d.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
    mcmd = [mqueue commandBufferWithDescriptor:d];
    [mcmd addCompletedHandler:^(id<MTLCommandBuffer> b) {
        pthread_mutex_lock(&inflight_lock); [inflight removeObjectIdenticalTo:b]; pthread_mutex_unlock(&inflight_lock);
        if (b.GPUEndTime > b.GPUStartTime) __atomic_fetch_add(&m_gpu_us, (uint64_t)((b.GPUEndTime - b.GPUStartTime) * 1e6), __ATOMIC_RELAXED);
        static int n; if (b.error && n++ < 10) cmd_report(b, "command buffer failed");
    }];
}
static void flush_clears(void);
static id<MTLBlitCommandEncoder> blit_enc(void) { flush_clears(); end_render(); ensure_cmd11(); if (!mblit) mblit = [mcmd blitCommandEncoder]; return mblit; }
static void submit(int wait) {
    end_all();
    if (!mcmd) return;
    id<MTLCommandBuffer> b = mcmd; mcmd = nil;
    pthread_mutex_lock(&inflight_lock); if (!inflight) inflight = [NSMutableArray array]; [inflight addObject:b]; pthread_mutex_unlock(&inflight_lock);
    [b commit];
    last_cmd = b; last_cmd_frame = mframe;
    if (wait) [b waitUntilCompleted];
}

// ---- buffers ------------------------------------------------------------------------------------------------------------
static void zc_init(uint32_t b, D11Buf *h);
__attribute__((noinline)) static D11Buf *hbuf_slow(uint32_t b) {
    D11Buf *h = hget(b);
    if (h) return h;
    h = [D11Buf new];
    h->size = FG(b, 0);
    if (FG(b, 6)) { h->shadow = MEM + FG(b, 6); h->own = 0; }
    else { h->shadow = calloc(1, h->size ? h->size : 4); h->own = 1; }
    h->dirty = 1;
    hput(b, h);
    if (FG(b, 7)) zc_init(b, h);
    return h;
}
static inline __attribute__((always_inline)) D11Buf *hbuf(uint32_t b) { CFTypeRef p_ = htab_get(b); return p_ ? (__bridge D11Buf *)p_ : hbuf_slow(b); }
static void mbuf_created(uint32_t b, uint32_t init) {
    MLOCK
    D11Buf *h = hbuf(b);
    if (h->own && init && G32(init)) memcpy(h->shadow, MEM + G32(init), h->size);
    MUNLOCK
}
static void mbuf_dirty(uint32_t b) { MLOCK D11Buf *h = hget(b); if (h && !h->zc) { h->dirty = 1; h->version++; } else if (h) h->version++; MUNLOCK }
static void mbuf_write(uint32_t b, uint32_t off, const void *p, uint32_t n) {
    MLOCK
    D11Buf *h = hbuf(b);
    if (off < h->size) { if (off + n > h->size) n = h->size - off; memcpy(h->shadow + off, p, n); }
    h->dirty = 1; h->version++;
    MUNLOCK
}
// current GPU copy of a buffer (uploads if changed since its last use)
static uint64_t m_up_ring, m_up_dedicated, m_up_bytes, m_renames;   // upload statistics
// Zero-copy DYNAMIC buffers: the GPU reads the guest storage directly (no upload). WRITE_DISCARD switches to a storage
// version no in-flight frame uses (allocating one, up to 24) so the game never overwrites data the GPU still reads;
// NO_OVERWRITE writes go straight into the current version, as D3D11 allows.
static id<MTLBuffer> zc_wrap(uint32_t g, uint32_t size) {
    NSUInteger len = ((NSUInteger)size + 0xFFFFu) & ~(NSUInteger)0xFFFFu;
    return [mdev newBufferWithBytesNoCopy:MEM + g length:len options:MTLResourceStorageModeShared deallocator:nil];
}
static void zc_init(uint32_t b, D11Buf *h) {
    h->zc = 1; h->nv = 1; h->cv = 0; h->vg[0] = FG(b, 6); h->vframe[0] = 0;
    h->vb[0] = zc_wrap(h->vg[0], h->size);
    if (!h->vb[0]) { h->zc = 0; static int w; if (w++ < 4) fprintf(stderr, "[d3d11-metal] zero-copy buffer wrap failed (%u bytes)\n", h->size); }
}
static uint32_t mbuf_discard(uint32_t b) {
    uint32_t r;
    MLOCK
    D11Buf *h = hbuf(b);
    if (!h->zc) { r = FG(b, 6); h->dirty = 1; MUNLOCK return r; }
    int pick = -1;
    for (int k = 1; k <= h->nv; k++) {               // next version not used by the last 3 frames
        int v = (h->cv + k) % h->nv;
        if (v != h->cv && h->vframe[v] + 3 <= mframe) { pick = v; break; }
    }
    if (pick < 0 && h->nv < 24) {
        uint32_t g = gpages(h->size);
        id<MTLBuffer> mb = g ? zc_wrap(g, h->size) : nil;
        if (mb) { pick = h->nv++; h->vg[pick] = g; h->vb[pick] = mb; h->vframe[pick] = 0; }
        else if (g) gpages_release(g);
    }
    if (pick < 0) {                                  // out of versions: oldest one (may glitch, never hangs)
        pick = (h->cv + 1) % h->nv;
        static int w; if (w++ < 4) fprintf(stderr, "[d3d11-metal] dynamic buffer %#x: all %d versions in flight\n", b, h->nv);
    }
    h->cv = pick; h->shadow = MEM + h->vg[pick]; m_renames++;
    r = h->vg[pick];
    MUNLOCK
    return r;
}
// pages of a destroyed zero-copy buffer go back to the guest heap only once no in-flight frame can read them
static uint32_t *zc_dead; static uint64_t *zc_dead_frame; static int zc_ndead, zc_capdead;
static void zc_defer(uint32_t g) {
    if (zc_ndead == zc_capdead) { zc_capdead = zc_capdead ? zc_capdead * 2 : 256; zc_dead = realloc(zc_dead, zc_capdead * 4); zc_dead_frame = realloc(zc_dead_frame, zc_capdead * 8); }
    zc_dead[zc_ndead] = g; zc_dead_frame[zc_ndead++] = mframe;
}
static void zc_collect(void) {   // at Present, under the lock
    int k = 0;
    for (int i = 0; i < zc_ndead; i++) {
        if (zc_dead_frame[i] + 3 <= mframe) gpages_release(zc_dead[i]);
        else { zc_dead[k] = zc_dead[i]; zc_dead_frame[k++] = zc_dead_frame[i]; }
    }
    zc_ndead = k;
}
static void mbuf_free_versions(uint32_t b) {
    MLOCK
    D11Buf *h = hget(b);
    if (h && h->zc) { for (int v = 0; v < h->nv; v++) { h->vb[v] = nil; zc_defer(h->vg[v]); } h->nv = 0; h->zc = 0; }
    else if (FG(b, 6)) zc_defer(FG(b, 6));
    MUNLOCK
}
static void buf_dedicated(D11Buf *h) {
    h->cur = [mdev newBufferWithBytes:h->shadow length:h->size ? h->size : 4 options:MTLResourceStorageModeShared];
    h->off = 0; h->in_ring = 0; m_up_dedicated++; m_up_bytes += h->size;
}
// (re)upload a changed buffer: per-frame ring for small often-rewritten buffers, else its own MTLBuffer
__attribute__((noinline)) static void buf_gpu_update(D11Buf *h) {
    if (h->dirty || !h->cur) {
        // buffers rewritten often (constants, dynamic geometry) go through the per-frame ring; the rest get their own
        // MTLBuffer once, so unchanged geometry is not copied again every frame
        if (h->nup++ >= 2 && h->size <= (256u << 10) && ring_fits(h->size)) {
            h->off = ring_put(h->shadow, h->size); h->cur = mring[ring_i]; h->in_ring = 1; h->cur_frame = mframe; m_up_ring++; m_up_bytes += h->size;
        } else buf_dedicated(h);
        h->dirty = 0; h->version++;
    } else buf_dedicated(h);       // unchanged since an earlier frame: stop re-copying it, keep a dedicated copy
}
// returns the buffer unretained (owned by the D11Buf, which the handle table holds): no ARC traffic per binding
static inline __attribute__((always_inline)) void *buf_gpu_raw(uint32_t b, NSUInteger *off) {
    __unsafe_unretained D11Buf *h = hbuf(b);
    if (h->zc) { h->vframe[h->cv] = mframe; *off = 0; return (__bridge void *)h->vb[h->cv]; }
    if (h->dirty || !h->cur || (h->in_ring && h->cur_frame != mframe)) buf_gpu_update(h);
    *off = h->off;
    return (__bridge void *)h->cur;
}
#define buf_gpu(b, off) ((__bridge id<MTLBuffer>)buf_gpu_raw((b), (off)))

// ---- bandwidth optimisations (Apple GPUs are tile based: every attachment load/store is full-size memory traffic) -------
// On unless ~/Library/Logs/ArkhamOrigins/no-pass-opt exists at launch:
//  - textures get MTLTextureUsagePixelFormatView only when D3D could view them with another format (typeless), so the
//    rest keep lossless framebuffer compression;
//  - ClearRenderTargetView / ClearDepthStencilView become the load action of the next pass using the target;
//  - a pass whose draws use neither depth nor stencil leaves the bound depth buffer unattached.
static int popt = -1;
static int popt_on(void) {
    if (popt < 0) {
        const char *home = getenv("HOME"); char fp[1024];
        snprintf(fp, sizeof fp, "%s/Library/Logs/ArkhamOrigins/no-pass-opt", home ? home : "/tmp");
        popt = access(fp, F_OK) != 0;
        fprintf(stderr, "[d3d11-metal] pass/bandwidth optimisations %s\n", popt ? "on" : "OFF (no-pass-opt file)");
    }
    return popt;
}
static int dxgi_typeless(uint32_t f) {
    switch (f) {
    case 1: case 5: case 9: case 15: case 19: case 23: case 27: case 33: case 39: case 44: case 48: case 53: case 60:
    case 70: case 73: case 76: case 79: case 82: case 87: case 91: case 94: case 97: return 1;
    default: return 0;
    }
}
static uint64_t m_clears_folded, m_clears_flushed, m_depth_dropped, m_pass_kept;

// ---- redundant state filter -----------------------------------------------------------------------------------------
// What the open render encoder already has bound/set, so draws only send changes to Metal (UE3 re-applies most state on
// every draw). Reset whenever a new encoder starts. Pointers are safe keys: the command buffer retains everything bound
// to it (retainedReferences), so a bound object cannot be freed and its address reused while the encoder is open.
// Off when ~/Library/Logs/ArkhamOrigins/no-state-cache exists at launch.
typedef struct {
    void *pso, *dss; int cull, wind, fill, clip, sref, have_bias, have_bc, have_vp, have_sr;
    float bias[3], bc[4]; MTLViewport vp; MTLScissorRect sr;
    void *buf[2][31]; NSUInteger boff[2][31];
    void *tex[2][DX_MAX_SRV]; void *smp[2][16];
} EncCache;
static EncCache ec;
static int ec_on = -1;
static uint64_t m_ec_skipped, m_ec_sent;
static void ec_reset(void) {
    if (ec_on < 0) {
        const char *home = getenv("HOME"); char fp[1024];
        snprintf(fp, sizeof fp, "%s/Library/Logs/ArkhamOrigins/no-state-cache", home ? home : "/tmp");
        ec_on = access(fp, F_OK) != 0;
        fprintf(stderr, "[d3d11-metal] redundant state filter %s\n", ec_on ? "on" : "OFF (no-state-cache file)");
    }
    memset(&ec, 0, sizeof ec);
    ec.cull = ec.wind = ec.fill = ec.clip = ec.sref = -1;
}
// slot written directly (not through the cache): forget what it held
static inline void ec_forget_vbuf(int i) { ec.buf[0][i] = NULL; }
static inline void ec_buf(int frag, id<MTLBuffer> b, NSUInteger off, int i) {
    void *k = (__bridge void *)b;
    if (ec_on && k && ec.buf[frag][i] == k) {
        if (ec.boff[frag][i] == off) { m_ec_skipped++; return; }
        ec.boff[frag][i] = off; m_ec_sent++;
        if (frag) [menc setFragmentBufferOffset:off atIndex:i]; else [menc setVertexBufferOffset:off atIndex:i];
        return;
    }
    ec.buf[frag][i] = k; ec.boff[frag][i] = off; m_ec_sent++;
    if (frag) [menc setFragmentBuffer:b offset:off atIndex:i]; else [menc setVertexBuffer:b offset:off atIndex:i];
}
static inline void ec_tex(int frag, id<MTLTexture> t, int i) {
    void *k = (__bridge void *)t;
    if (ec_on && ec.tex[frag][i] == k) { m_ec_skipped++; return; }
    ec.tex[frag][i] = k; m_ec_sent++;
    if (frag) [menc setFragmentTexture:t atIndex:i]; else [menc setVertexTexture:t atIndex:i];
}
static inline void ec_smp(int frag, id<MTLSamplerState> ss, int i) {
    void *k = (__bridge void *)ss;
    if (ec_on && k && ec.smp[frag][i] == k) { m_ec_skipped++; return; }
    ec.smp[frag][i] = k; m_ec_sent++;
    if (frag) [menc setFragmentSamplerState:ss atIndex:i]; else [menc setVertexSamplerState:ss atIndex:i];
}
#define EC_INT(field, val, call) do { int v_ = (int)(val); if (ec_on && ec.field == v_) m_ec_skipped++; else { ec.field = v_; m_ec_sent++; call; } } while (0)
#define EC_OBJ(field, obj, call) do { void *k_ = (__bridge void *)(obj); if (ec_on && k_ && ec.field == k_) m_ec_skipped++; else { ec.field = k_; m_ec_sent++; call; } } while (0)
#define EC_MEM(have, field, val, call) do { if (ec_on && ec.have && !memcmp(&ec.field, &(val), sizeof ec.field)) m_ec_skipped++; \
                                            else { ec.have = 1; memcpy(&ec.field, &(val), sizeof ec.field); m_ec_sent++; call; } } while (0)

// ---- textures -----------------------------------------------------------------------------------------------------------
__attribute__((noinline)) static D11Tex *htex_slow(uint32_t t) {
    D11Tex *h = hget(t);
    if (h) return h;
    TexDesc d = tex_desc(t);
    int kind = OBJ_KIND(t);
    MTLPixelFormat pf = pf_of(d.fmt, (d.bind & 0x40) != 0);
    if (pf == MTLPixelFormatInvalid) { static int w; if (w++ < 16) fprintf(stderr, "[d3d11-metal] unsupported texture format %u\n", d.fmt); pf = MTLPixelFormatRGBA8Unorm; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.pixelFormat = pf;
    td.width = d.w; td.height = d.h; td.depth = 1;
    td.mipmapLevelCount = d.mips;
    td.arrayLength = 1;
    int cube = (d.misc & 0x4) != 0;
    if (kind == K_TEX3D) { td.textureType = MTLTextureType3D; td.depth = d.d; }
    else if (d.samples > 1) { td.textureType = d.array > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample; td.sampleCount = d.samples; td.arrayLength = d.array; td.mipmapLevelCount = 1; }
    else if (cube) { td.textureType = d.array > 6 ? MTLTextureTypeCubeArray : MTLTextureTypeCube; td.arrayLength = d.array / 6 ? d.array / 6 : 1; }
    else if (d.array > 1) { td.textureType = MTLTextureType2DArray; td.arrayLength = d.array; }
    else td.textureType = MTLTextureType2D;
    td.usage = MTLTextureUsageShaderRead;
    // sRGB-only, swizzle and mip/slice/type views don't need PixelFormatView (checked with Metal API validation); it
    // disables lossless compression, so only typeless resources (views may reinterpret the format) get it
    // typeless depth (R24G8 / R32G8X24): the game only views it as depth with the same Metal format (stencil SRVs were
    // never created in play, logged below if they ever are), so it stays compressible too
    int depth_family = (d.fmt == 44 || d.fmt == 19) && (d.bind & 0x40);
    if (!popt_on() || (dxgi_typeless(d.fmt) && !depth_family)) td.usage |= MTLTextureUsagePixelFormatView;
    if (d.bind & (0x20 | 0x40)) td.usage |= MTLTextureUsageRenderTarget;
    if ((d.bind & (0x20 | 0x40)) && d.w >= 1280) {
        static int nlog; if (nlog++ < 40)
            fprintf(stderr, "[d3d11-metal] target %ux%u dxgi %u bind %#x: %s\n", d.w, d.h, d.fmt, d.bind,
                    (td.usage & MTLTextureUsagePixelFormatView) ? "format views allowed (uncompressed)" : "compressible");
    }
    td.storageMode = MTLStorageModePrivate;
    h = [D11Tex new];
    h->tex = [mdev newTextureWithDescriptor:td];
    if (!h->tex) fprintf(stderr, "[d3d11-metal] texture creation failed %ux%ux%u fmt %u mips %u array %u\n", d.w, d.h, d.d, d.fmt, d.mips, d.array);
    h->d = d; h->pf = pf; h->kind = kind;
    h->depth = pf_is_depth(pf); h->stencil = pf == MTLPixelFormatDepth32Float_Stencil8;
    hput(t, h);
    return h;
}
static inline __attribute__((always_inline)) D11Tex *htex(uint32_t t) { CFTypeRef p_ = htab_get(t); return p_ ? (__bridge D11Tex *)p_ : htex_slow(t); }
// upload one subresource from guest memory (rows of `pitch` bytes) through the ring and a blit
static void tex_upload(D11Tex *h, uint32_t sub, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t hh, uint32_t dd,
                       const uint8_t *src, uint32_t pitch, uint32_t dpitch) {
    if (!h->tex || h->d.samples > 1) return;
    uint32_t lv = sub % h->d.mips, slice = sub / h->d.mips;
    uint32_t bpp; int blk; fmt_info(h->d.fmt, &bpp, &blk);
    uint32_t row = blk ? ((w + 3) / 4) * bpp : w * bpp, rows = blk ? (hh + 3) / 4 : hh;
    if (pf_is_depth(h->pf)) return;      // depth data uploads: not needed by UE3
    if (h->d.fmt >= 5 && h->d.fmt <= 8) {   // R32G32B32: no 96-bit texture format in Metal; widen to RGBA32 (A = 1)
        uint32_t one = h->d.fmt == 6 ? 0x3f800000u : 1u, n = w * hh * dd;
        uint32_t *tmp = malloc((size_t)n * 16);
        for (uint32_t k = 0; k < dd; k++) for (uint32_t r = 0; r < hh; r++) for (uint32_t i = 0; i < w; i++) {
            uint32_t *o = tmp + 4 * ((size_t)(k * hh + r) * w + i);
            memcpy(o, src + k * dpitch + r * pitch + 12 * i, 12); o[3] = one;
        }
        uint32_t orig = h->d.fmt;
        h->d.fmt = 2;                       // describe as RGBA32 for the copy below
        tex_upload(h, sub, x, y, z, w, hh, dd, (const uint8_t *)tmp, w * 16, w * hh * 16);
        h->d.fmt = orig;
        free(tmp);
        return;
    }
    uint32_t total = row * rows * dd;
    if (total > MRING_SIZE / 4 || !ring_fits(total)) {
        id<MTLBuffer> tmp = [mdev newBufferWithLength:total options:MTLResourceStorageModeShared];
        for (uint32_t k = 0; k < dd; k++) for (uint32_t r = 0; r < rows; r++)
            memcpy((uint8_t *)tmp.contents + (k * rows + r) * row, src + k * dpitch + r * pitch, row);
        uint32_t lw0 = mip_dim(h->d.w, lv), lh0 = mip_dim(h->d.h, lv);
        uint32_t cw0 = x + w > lw0 ? lw0 - x : w, ch0 = y + hh > lh0 ? lh0 - y : hh;
        if (!cw0 || !ch0) return;
        [blit_enc() copyFromBuffer:tmp sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * rows sourceSize:MTLSizeMake(cw0, ch0, dd)
                         toTexture:h->tex destinationSlice:slice destinationLevel:lv destinationOrigin:MTLOriginMake(x, y, z)];
        return;
    }
    uint32_t a = (ring_off + 255u) & ~255u;
    uint8_t *dst = (uint8_t *)mring[ring_i].contents + a;
    for (uint32_t k = 0; k < dd; k++) for (uint32_t r = 0; r < rows; r++) memcpy(dst + (k * rows + r) * row, src + k * dpitch + r * pitch, row);
    ring_off = a + total;
    // clamp the copy to the level size (BC formats: whole blocks may exceed a 1x1/2x2 mip)
    uint32_t lw = mip_dim(h->d.w, lv), lh = mip_dim(h->d.h, lv);
    uint32_t cw = w, ch = hh;
    if (x + cw > lw) cw = lw - x;
    if (y + ch > lh) ch = lh - y;
    if (!cw || !ch) return;
    [blit_enc() copyFromBuffer:mring[ring_i] sourceOffset:a sourceBytesPerRow:row sourceBytesPerImage:row * rows sourceSize:MTLSizeMake(cw, ch, dd)
                     toTexture:h->tex destinationSlice:slice destinationLevel:lv destinationOrigin:MTLOriginMake(x, y, z)];
}
static void mtex_created(uint32_t t, uint32_t init) {
    MLOCK
    D11Tex *h = htex(t);
    if (init) {
        TexDesc *d = &h->d;
        for (uint32_t s = 0; s < d->mips * d->array; s++) {
            uint32_t lv = s % d->mips, src = G32(init + 12 * s);
            if (!src) continue;
            tex_upload(h, s, 0, 0, 0, mip_dim(d->w, lv), mip_dim(d->h, lv), mip_dim(d->d, lv), MEM + src, G32(init + 12 * s + 4), G32(init + 12 * s + 8));
        }
    }
    MUNLOCK
}
// whole subresource from the resource's guest storage (Unmap of a DYNAMIC texture)
static void mtex_from_storage(uint32_t t, uint32_t sub) {
    MLOCK
    D11Tex *h = htex(t);
    uint32_t rp, dp, off = sub_offset(&h->d, sub, &rp, &dp), lv = sub % h->d.mips;
    if (FG(t, 12)) tex_upload(h, sub, 0, 0, 0, mip_dim(h->d.w, lv), mip_dim(h->d.h, lv), mip_dim(h->d.d, lv), MEM + FG(t, 12) + off, rp, dp);
    MUNLOCK
}

// ---- views --------------------------------------------------------------------------------------------------------------
__attribute__((noinline)) static D11View *hview_slow(uint32_t v) {
    D11View *h = hget(v);
    if (h) return h;
    h = [D11View new];
    uint32_t r = FG(v, 0), k = OBJ_KIND(v), has = FG(v, 10);
    h->res = r;
    if (OBJ_KIND(r) == K_BUFFER) {
        h->is_buffer = 1; h->fmt = has ? FG(v, 1) : 0; h->first = has ? FG(v, 3) : 0; h->num = has ? FG(v, 4) : 0;
        hput(v, h); return h;
    }
    D11Tex *t = htex(r);
    uint32_t fmt = has ? FG(v, 1) : t->d.fmt, dim = has ? FG(v, 2) : 0;
    MTLPixelFormat pf = pf_of(fmt, t->depth);
    if (k == K_DSV || pf == MTLPixelFormatInvalid) pf = t->pf;
    if (t->depth && k == K_SRV && pf != MTLPixelFormatX32_Stencil8) pf = t->pf;     // R24_UNORM_X8 etc.: sample depth
    NSUInteger mip0 = 0, nmips = t->d.mips, slice0 = 0, nslices = t->tex ? t->tex.arrayLength : 1;
    if (t->tex && (t->tex.textureType == MTLTextureTypeCube || t->tex.textureType == MTLTextureTypeCubeArray)) nslices *= 6;
    MTLTextureType tt = t->tex ? t->tex.textureType : MTLTextureType2D;
    if (has) {
        const uint32_t *u = (const uint32_t *)(void *)(MEM + F(v, 3));
        if (k == K_SRV) {
            switch (dim) {
            case 2: case 4: mip0 = u[0]; nmips = u[1]; tt = MTLTextureType2D; nslices = 1; break;               // TEX1D / TEX2D
            case 3: case 5: mip0 = u[0]; nmips = u[1]; slice0 = u[2]; nslices = u[3]; tt = MTLTextureType2DArray; break;
            case 6: tt = MTLTextureType2DMultisample; nslices = 1; break;
            case 7: slice0 = u[0]; nslices = u[1]; tt = MTLTextureType2DMultisampleArray; break;
            case 8: mip0 = u[0]; nmips = u[1]; tt = MTLTextureType3D; break;
            case 9: mip0 = u[0]; nmips = u[1]; tt = MTLTextureTypeCube; nslices = 6; break;
            case 10: mip0 = u[0]; nmips = u[1]; slice0 = u[2]; nslices = u[3] * 6; tt = MTLTextureTypeCubeArray; break;
            }
            if (nmips == 0xFFFFFFFFu || mip0 + nmips > t->d.mips) nmips = t->d.mips - mip0;
        } else if (k == K_RTV) {
            switch (dim) {
            case 2: case 4: h->level = u[0]; break;
            case 3: case 5: h->level = u[0]; h->slice = u[1]; break;
            case 7: h->slice = u[0]; break;
            case 8: h->level = u[0]; h->plane = u[1]; break;
            }
        } else if (k == K_DSV) {
            const uint32_t *w = u + 1;   // after Flags
            switch (dim) {
            case 1: case 3: h->level = w[0]; break;
            case 2: case 4: h->level = w[0]; h->slice = w[1]; break;
            case 6: h->slice = w[0]; break;
            }
        }
    }
    if (!t->tex) { hput(v, h); return h; }
    if (k == K_SRV) {
        if (pf != t->pf && t->depth) {
            static int nlog; if (nlog++ < 8)
                fprintf(stderr, "[d3d11-metal] depth texture %ux%u (dxgi %u) read through a %s view (dxgi %u)\n", t->d.w, t->d.h, t->d.fmt,
                        pf == MTLPixelFormatX32_Stencil8 ? "stencil" : "different-format", fmt);
        }
        if (pf != t->pf && !(t->tex.usage & MTLTextureUsagePixelFormatView) &&
            !(pf == MTLPixelFormatRGBA8Unorm_sRGB || pf == MTLPixelFormatBGRA8Unorm_sRGB || t->pf == MTLPixelFormatRGBA8Unorm_sRGB || t->pf == MTLPixelFormatBGRA8Unorm_sRGB)) {
            static int nw; if (nw++ < 8) fprintf(stderr, "[d3d11-metal] view format %lu of texture format %lu not possible (no format views): using the texture as is\n",
                                                 (unsigned long)pf, (unsigned long)t->pf);
            pf = t->pf;
        }
        int same = pf == t->pf && tt == t->tex.textureType && mip0 == 0 && nmips == t->tex.mipmapLevelCount && slice0 == 0;
        if (same) h->tex = t->tex;
        else {
            if (tt == MTLTextureType2D && (t->tex.textureType == MTLTextureType2DArray || t->tex.textureType == MTLTextureTypeCube)) nslices = 1;
            if (!nslices) nslices = 1;
            h->tex = [t->tex newTextureViewWithPixelFormat:pf textureType:tt levels:NSMakeRange(mip0, nmips ? nmips : 1) slices:NSMakeRange(slice0, nslices)];
            if (!h->tex) h->tex = t->tex;
        }
        if (fmt_no_alpha(fmt) && h->tex) {
            MTLTextureSwizzleChannels sw = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleOne);
            id<MTLTexture> s = [h->tex newTextureViewWithPixelFormat:h->tex.pixelFormat textureType:h->tex.textureType
                                                             levels:NSMakeRange(0, h->tex.mipmapLevelCount) slices:NSMakeRange(0, h->tex.textureType == MTLTextureTypeCube ? 6 : h->tex.arrayLength) swizzle:sw];
            if (s) h->tex = s;
        }
    } else {
        // RTV/DSV: attach the resource itself (level/slice in the pass); a different format (sRGB) needs a view
        if (pf != t->pf && !t->depth) {
            h->tex = [t->tex newTextureViewWithPixelFormat:pf textureType:t->tex.textureType levels:NSMakeRange(0, t->tex.mipmapLevelCount)
                                                    slices:NSMakeRange(0, t->tex.textureType == MTLTextureTypeCube || t->tex.textureType == MTLTextureTypeCubeArray ? t->tex.arrayLength * 6 : t->tex.arrayLength)];
        }
        if (!h->tex) h->tex = t->tex;
    }
    hput(v, h);
    return h;
}
static inline __attribute__((always_inline)) D11View *hview(uint32_t v) { CFTypeRef p_ = htab_get(v); return p_ ? (__bridge D11View *)p_ : hview_slow(v); }
// texture for a buffer SRV (texture_buffer), rebuilt when the buffer's GPU copy changes
static id<MTLTexture> buffer_srv_tex(D11View *v) {
    NSUInteger off; id<MTLBuffer> b = buf_gpu(v->res, &off);
    D11Buf *h = hget(v->res);
    if (h->tb && h->tb_version == h->version && h->tb_key == (v->first ^ (v->fmt << 20))) return h->tb;
    MTLPixelFormat pf = pf_of(v->fmt ? v->fmt : 2, 0);
    if (pf == MTLPixelFormatInvalid) pf = MTLPixelFormatRGBA32Float;
    uint32_t bpp; int blk; fmt_info(v->fmt ? v->fmt : 2, &bpp, &blk);
    NSUInteger start = off + (NSUInteger)v->first * bpp;
    NSUInteger n = v->num ? v->num : (h->size / bpp);
    if (start % 16) { static int w; if (!w++) fprintf(stderr, "[d3d11-metal] misaligned buffer SRV offset %lu\n", (unsigned long)start); }
    MTLTextureDescriptor *td = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:pf width:n resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    h->tb = [b newTextureWithDescriptor:td offset:start bytesPerRow:((n * bpp) + 255) & ~(NSUInteger)255];
    h->tb_version = h->version; h->tb_key = v->first ^ (v->fmt << 20);
    return h->tb;
}

// ---- state objects ------------------------------------------------------------------------------------------------------
static MTLCompareFunction cmp11(uint32_t f) {
    static const MTLCompareFunction m[] = {MTLCompareFunctionAlways, MTLCompareFunctionNever, MTLCompareFunctionLess, MTLCompareFunctionEqual,
        MTLCompareFunctionLessEqual, MTLCompareFunctionGreater, MTLCompareFunctionNotEqual, MTLCompareFunctionGreaterEqual, MTLCompareFunctionAlways};
    return f <= 8 ? m[f] : MTLCompareFunctionAlways;
}
static MTLStencilOperation sop11(uint32_t o) {
    static const MTLStencilOperation m[] = {MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationZero, MTLStencilOperationReplace,
        MTLStencilOperationIncrementClamp, MTLStencilOperationDecrementClamp, MTLStencilOperationInvert, MTLStencilOperationIncrementWrap, MTLStencilOperationDecrementWrap};
    return o <= 8 ? m[o] : MTLStencilOperationKeep;
}
__attribute__((noinline)) static id<MTLDepthStencilState> dss_state_slow(uint32_t o) {
    if (!o) {   // D3D11 default: depth test LESS + write, no stencil
        static id<MTLDepthStencilState> def;
        if (!def) { MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new]; d.depthCompareFunction = MTLCompareFunctionLess; d.depthWriteEnabled = YES; def = [mdev newDepthStencilStateWithDescriptor:d]; }
        return def;
    }
    id s = hget(o);
    if (s) return s;
    const uint32_t *w = (const uint32_t *)(void *)(MEM + F(o, 0));
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    if (w[0]) { d.depthCompareFunction = cmp11(w[2]); d.depthWriteEnabled = w[1] != 0; }
    if (w[3]) {
        uint32_t rm = w[4] & 0xFF, wm = (w[4] >> 8) & 0xFF;
        for (int face = 0; face < 2; face++) {
            const uint32_t *f = w + 5 + 4 * face;
            MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
            sd.stencilFailureOperation = sop11(f[0]); sd.depthFailureOperation = sop11(f[1]); sd.depthStencilPassOperation = sop11(f[2]);
            sd.stencilCompareFunction = cmp11(f[3]); sd.readMask = rm; sd.writeMask = wm;
            if (face == 0) d.frontFaceStencil = sd; else d.backFaceStencil = sd;
        }
    }
    s = [mdev newDepthStencilStateWithDescriptor:d];
    hput(o, s);
    return s;
}
static inline __attribute__((always_inline)) id<MTLDepthStencilState> dss_state(uint32_t o) { CFTypeRef p_ = htab_get(o); return p_ ? (__bridge id<MTLDepthStencilState>)p_ : dss_state_slow(o); }
static MTLSamplerAddressMode addr11(uint32_t a) {
    switch (a) {
    case 1: return MTLSamplerAddressModeRepeat;
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 4: return MTLSamplerAddressModeClampToBorderColor;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeClampToEdge;
    }
}
__attribute__((noinline)) static id<MTLSamplerState> samp_state_slow(uint32_t o) {
    if (!o) return default_samp;
    id s = hget(o);
    if (s) return s;
    const uint32_t *w = (const uint32_t *)(void *)(MEM + F(o, 0));
    uint32_t f = w[0];
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    if ((f & 0x55) == 0x55 || (f & 0x40)) { d.minFilter = d.magFilter = MTLSamplerMinMagFilterLinear; d.mipFilter = MTLSamplerMipFilterLinear; d.maxAnisotropy = w[5] < 1 ? 1 : w[5] > 16 ? 16 : w[5]; }
    else {
        d.mipFilter = (f & 0x1) ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
        d.magFilter = (f & 0x4) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        d.minFilter = (f & 0x10) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    }
    d.sAddressMode = addr11(w[1]); d.tAddressMode = addr11(w[2]); d.rAddressMode = addr11(w[3]);
    if (f & 0x80) d.compareFunction = cmp11(w[6]);
    float bc[4]; memcpy(bc, w + 7, 16);
    d.borderColor = bc[3] < 0.5f ? MTLSamplerBorderColorTransparentBlack : (bc[0] > 0.5f ? MTLSamplerBorderColorOpaqueWhite : MTLSamplerBorderColorOpaqueBlack);
    float mn, mx; memcpy(&mn, w + 11, 4); memcpy(&mx, w + 12, 4);
    d.lodMinClamp = mn < 0 ? 0 : mn; d.lodMaxClamp = mx > 1000.f ? FLT_MAX : (mx < d.lodMinClamp ? d.lodMinClamp : mx);
    s = [mdev newSamplerStateWithDescriptor:d];
    hput(o, s);
    return s;
}
static inline __attribute__((always_inline)) id<MTLSamplerState> samp_state(uint32_t o) { CFTypeRef p_ = htab_get(o); return p_ ? (__bridge id<MTLSamplerState>)p_ : samp_state_slow(o); }
static MTLBlendFactor bf11(uint32_t b) {
    switch (b) {
    case 1: return MTLBlendFactorZero; case 2: return MTLBlendFactorOne;
    case 3: return MTLBlendFactorSourceColor; case 4: return MTLBlendFactorOneMinusSourceColor;
    case 5: return MTLBlendFactorSourceAlpha; case 6: return MTLBlendFactorOneMinusSourceAlpha;
    case 7: return MTLBlendFactorDestinationAlpha; case 8: return MTLBlendFactorOneMinusDestinationAlpha;
    case 9: return MTLBlendFactorDestinationColor; case 10: return MTLBlendFactorOneMinusDestinationColor;
    case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 14: return MTLBlendFactorBlendColor; case 15: return MTLBlendFactorOneMinusBlendColor;
    case 16: return MTLBlendFactorSource1Color; case 17: return MTLBlendFactorOneMinusSource1Color;
    case 18: return MTLBlendFactorSource1Alpha; case 19: return MTLBlendFactorOneMinusSource1Alpha;
    default: return MTLBlendFactorOne;
    }
}
static MTLBlendOperation bop11(uint32_t o) {
    switch (o) { case 2: return MTLBlendOperationSubtract; case 3: return MTLBlendOperationReverseSubtract;
                 case 4: return MTLBlendOperationMin; case 5: return MTLBlendOperationMax; default: return MTLBlendOperationAdd; }
}

// ---- shaders ------------------------------------------------------------------------------------------------------------
static uint64_t shader_hash(const uint8_t *code, uint32_t size);
__attribute__((noinline)) static D11Shader *hshader_slow(uint32_t s) {
    if (!s) return nil;
    D11Shader *h = hget(s);
    if (h) return h;
    h = [D11Shader new];
    h->ntex = -1;
    h->fns = [NSMutableDictionary dictionary];
    char err[256];
    pthread_mutex_lock(&shader_lock); ShaderBlob sb = shaders[FG(s, 0)]; pthread_mutex_unlock(&shader_lock);
    ShaderBlob *b = &sb;
    h->ok = dx_reflect(b->code, b->size, &h->info, err, sizeof err);
    h->hash = shader_hash(b->code, b->size);
    if (!h->ok) fprintf(stderr, "[d3d11-metal] shader reflect failed: %s\n", err);
    for (int i = 0; i < h->info.n_in; i++)
        if (!h->info.in[i].sv && (h->info.in_regs >> h->info.in[i].reg & 1)) h->user_in |= 1u << h->info.in[i].reg;
    if (h->info.stage == DX_PS && h->info.pos_reg >= 0) h->user_in &= ~(1u << h->info.pos_reg);
    hput(s, h);
    return h;
}
static inline __attribute__((always_inline)) D11Shader *hshader(uint32_t s) { CFTypeRef p_ = htab_get(s); return p_ ? (__bridge D11Shader *)p_ : hshader_slow(s); }
static void dump_msl(const char *msl, const char *why) {
    static int n; if (n >= 20) return;
    const char *dir = getenv("ORIGINS_D3D11_DUMP");
    char p[1024];
    snprintf(p, sizeof p, "%s/failed_%d.metal", dir && *dir ? dir : "/tmp", n++);
    FILE *f = fopen(p, "w"); if (f) { fputs(msl, f); fprintf(f, "\n/* %s */\n", why); fclose(f); }
    fprintf(stderr, "[d3d11-metal] wrote %s\n", p);
}

// ---- persistent shader / pipeline cache ---------------------------------------------------------------------------------
// ~/Library/Caches/ArkhamOrigins/shadercache-<translator stamp>/: <dxbc hash>_<extra>.metal (translated MSL) and
// pipelines.bin (one Recipe per pipeline the game used). At startup every recorded pipeline is compiled in the background,
// so the shader compiles that used to stall frames happen once per installation instead of once per run.
extern const char dx_translator_stamp[];
static uint64_t shader_hash(const uint8_t *code, uint32_t size) {
    uint64_t h = 1469598103934665603ull;
    if (size >= 20 && !memcmp(code, "DXBC", 4)) { for (int i = 4; i < 20; i++) h = (h ^ code[i]) * 1099511628211ull; return h; }
    for (uint32_t i = 0; i < size; i++) h = (h ^ code[i]) * 1099511628211ull;
    return h;
}
typedef struct {
    uint32_t magic, extra, samples, a2c, dpf, spf, lmask, pad;
    uint64_t vs, ps;
    uint32_t cpf[8], blend[8][8];
    struct { uint16_t fmt; uint8_t buf, used; uint32_t off; } attr[31];
    struct { uint32_t stride, step, rate; } lay[31];
} Recipe;
#define RECIPE_MAGIC 0x52434431u
static char pc_dir[1024]; static FILE *pc_out; static int pc_ok;
static pthread_mutex_t pc_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, id> *pc_fns;                 // "hash_extra" -> MTLFunction / NSNull
static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *pc_psos;   // recipe hash -> pipeline
static NSMutableSet<NSNumber *> *pc_recorded;
static uint64_t pc_hits, pc_misses;
static uint64_t recipe_hash(const Recipe *r) {
    uint64_t h = 1469598103934665603ull; const uint8_t *p = (const uint8_t *)r;
    for (size_t i = 0; i < sizeof *r; i++) h = (h ^ p[i]) * 1099511628211ull;
    return h;
}
static void pc_init(void) {
    const char *home = getenv("HOME");
    uint64_t st = 1469598103934665603ull; for (const char *c = dx_translator_stamp; *c; c++) st = (st ^ (uint8_t)*c) * 1099511628211ull;
    char base[900]; snprintf(base, sizeof base, "%s/Library/Caches/ArkhamOrigins", home ? home : "/tmp");
    mkdir(base, 0755);
    snprintf(pc_dir, sizeof pc_dir, "%s/shadercache-%016llx", base, (unsigned long long)st);
    @autoreleasepool {   // caches of older translator builds are stale
        NSString *b = @(base);
        for (NSString *n in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:b error:nil])
            if ([n hasPrefix:@"shadercache-"] && strcmp([b stringByAppendingPathComponent:n].UTF8String, pc_dir))
                [[NSFileManager defaultManager] removeItemAtPath:[b stringByAppendingPathComponent:n] error:nil];
    }
    mkdir(pc_dir, 0755);
    pc_fns = [NSMutableDictionary dictionary]; pc_psos = [NSMutableDictionary dictionary]; pc_recorded = [NSMutableSet set];
    char p[1100]; snprintf(p, sizeof p, "%s/pipelines.bin", pc_dir);
    pc_out = fopen(p, "ab");
    pc_ok = pc_out != NULL;
}
// function for (hash, extra): from the cache, else compiled from `msl` (or the cached .metal file) and saved
static id<MTLFunction> pc_function_mode(uint64_t hash, uint32_t extra, int mode, const char *msl) {
    NSString *k = mode ? [NSString stringWithFormat:@"%016llx_%x_m%d", (unsigned long long)hash, extra, mode]
                       : [NSString stringWithFormat:@"%016llx_%x", (unsigned long long)hash, extra];
    pthread_mutex_lock(&pc_lock); id f = pc_fns[k]; pthread_mutex_unlock(&pc_lock);
    if (f) return f == (id)[NSNull null] ? nil : f;
    char path[1200]; snprintf(path, sizeof path, "%s/%s.metal", pc_dir, k.UTF8String);
    NSString *src = nil;
    if (msl) src = @(msl);
    else if (pc_ok) src = [NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:nil];
    if (!src) return nil;
    NSError *e = nil;
    id<MTLLibrary> lib = [mdev newLibraryWithSource:src options:mcopts error:&e];
    id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"main0"] : nil;
    if (!fn) {
        fprintf(stderr, "[d3d11-metal] MSL compile failed: %s\n", e.localizedDescription.UTF8String);
        if (msl) dump_msl(msl, e.localizedDescription.UTF8String);
    } else if (msl && pc_ok && access(path, F_OK)) {
        [src writeToFile:@(path) atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    pthread_mutex_lock(&pc_lock); if (!pc_fns[k] || pc_fns[k] == (id)[NSNull null]) pc_fns[k] = fn ?: (id)[NSNull null]; f = pc_fns[k]; pthread_mutex_unlock(&pc_lock);
    return f == (id)[NSNull null] ? nil : f;
}
static void recipe_of(MTLRenderPipelineDescriptor *pd, uint64_t vs, uint64_t ps, uint32_t extra, Recipe *r) {
    memset(r, 0, sizeof *r);
    r->magic = RECIPE_MAGIC; r->vs = vs; r->ps = ps; r->extra = extra;
    r->samples = (uint32_t)pd.rasterSampleCount; r->a2c = pd.alphaToCoverageEnabled;
    r->dpf = (uint32_t)pd.depthAttachmentPixelFormat; r->spf = (uint32_t)pd.stencilAttachmentPixelFormat;
    for (int i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *a = pd.colorAttachments[i];
        r->cpf[i] = (uint32_t)a.pixelFormat;
        if (!a.pixelFormat) continue;
        uint32_t *b = r->blend[i];
        b[0] = a.blendingEnabled; b[7] = (uint32_t)a.writeMask;
        if (b[0]) { b[1] = (uint32_t)a.sourceRGBBlendFactor; b[2] = (uint32_t)a.destinationRGBBlendFactor; b[3] = (uint32_t)a.rgbBlendOperation;
                    b[4] = (uint32_t)a.sourceAlphaBlendFactor; b[5] = (uint32_t)a.destinationAlphaBlendFactor; b[6] = (uint32_t)a.alphaBlendOperation; }
    }
    MTLVertexDescriptor *vd = pd.vertexDescriptor;
    for (int i = 0; i < 31; i++) {
        MTLVertexAttributeDescriptor *at = vd.attributes[i];
        if (at.format == MTLVertexFormatInvalid) continue;
        r->attr[i].fmt = (uint16_t)at.format; r->attr[i].buf = (uint8_t)at.bufferIndex; r->attr[i].used = 1; r->attr[i].off = (uint32_t)at.offset;
        r->lmask |= 1u << at.bufferIndex;
    }
    for (int b = 0; b < 31; b++) if (r->lmask >> b & 1) {
        MTLVertexBufferLayoutDescriptor *l = vd.layouts[b];
        r->lay[b].stride = (uint32_t)l.stride; r->lay[b].step = (uint32_t)l.stepFunction; r->lay[b].rate = (uint32_t)l.stepRate;
    }
}
static MTLRenderPipelineDescriptor *desc_of(const Recipe *r, id<MTLFunction> vf, id<MTLFunction> ff) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vf; pd.fragmentFunction = ff;
    pd.rasterSampleCount = r->samples; pd.alphaToCoverageEnabled = r->a2c != 0;
    pd.depthAttachmentPixelFormat = r->dpf; pd.stencilAttachmentPixelFormat = r->spf;
    for (int i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *a = pd.colorAttachments[i];
        a.pixelFormat = r->cpf[i];
        if (!r->cpf[i]) continue;
        const uint32_t *b = r->blend[i];
        a.blendingEnabled = b[0] != 0; a.writeMask = b[7];
        if (b[0]) { a.sourceRGBBlendFactor = b[1]; a.destinationRGBBlendFactor = b[2]; a.rgbBlendOperation = b[3];
                    a.sourceAlphaBlendFactor = b[4]; a.destinationAlphaBlendFactor = b[5]; a.alphaBlendOperation = b[6]; }
    }
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    for (int i = 0; i < 31; i++) if (r->attr[i].used) {
        vd.attributes[i].format = r->attr[i].fmt; vd.attributes[i].bufferIndex = r->attr[i].buf; vd.attributes[i].offset = r->attr[i].off;
    }
    for (int b = 0; b < 31; b++) if (r->lmask >> b & 1) {
        vd.layouts[b].stride = r->lay[b].stride; vd.layouts[b].stepFunction = r->lay[b].step; vd.layouts[b].stepRate = r->lay[b].rate;
    }
    pd.vertexDescriptor = vd;
    return pd;
}
// background compile of every recorded pipeline (called once from minit)
static void pc_precompile(void) {
    if (!pc_ok) return;
    char p[1100]; snprintf(p, sizeof p, "%s/pipelines.bin", pc_dir);
    NSData *d = [NSData dataWithContentsOfFile:@(p)];
    size_t n = d.length / sizeof(Recipe);
    if (!n) return;
    Recipe *all = malloc(n * sizeof(Recipe)); memcpy(all, d.bytes, n * sizeof(Recipe));
    fprintf(stderr, "[d3d11-metal] shader cache: precompiling %zu recorded pipelines in the background\n", n);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        __block int done = 0, failed = 0;
        dispatch_semaphore_t lim = dispatch_semaphore_create(3);
        dispatch_group_t g = dispatch_group_create();
        for (size_t i = 0; i < n; i++) {
            const Recipe *r = &all[i];
            if (r->magic != RECIPE_MAGIC) continue;
            uint64_t h = recipe_hash(r);
            pthread_mutex_lock(&pc_lock); int have = pc_psos[@(h)] != nil; if (!have) [pc_recorded addObject:@(h)]; pthread_mutex_unlock(&pc_lock);
            if (have) continue;
            dispatch_semaphore_wait(lim, DISPATCH_TIME_FOREVER);
            dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool {
                    id<MTLFunction> vf = pc_function_mode(r->vs, r->extra, 0, NULL), ff = r->ps ? pc_function_mode(r->ps, 0, 0, NULL) : nil;
                    id<MTLRenderPipelineState> ps = nil;
                    if (vf && (ff || !r->ps)) ps = [mdev newRenderPipelineStateWithDescriptor:desc_of(r, vf, ff) error:nil];
                    if (ps) { pthread_mutex_lock(&pc_lock); if (!pc_psos[@(h)]) pc_psos[@(h)] = ps; pthread_mutex_unlock(&pc_lock); __atomic_fetch_add(&done, 1, __ATOMIC_RELAXED); }
                    else __atomic_fetch_add(&failed, 1, __ATOMIC_RELAXED);
                }
                dispatch_semaphore_signal(lim);
            });
        }
        dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
        fprintf(stderr, "[d3d11-metal] shader cache: %d pipelines ready (%d failed) in %.1f s\n", done, failed,
                (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e9);
        free(all);
    });
}
static pthread_mutex_t fns_lock = PTHREAD_MUTEX_INITIALIZER;   // D11Shader.fns: pipelines also compile on background threads
// `code`/`size`: the DXBC (a private copy when called off the render thread; NULL = read the shader table)
static id<MTLFunction> shader_fn_blob(uint32_t s, D11Shader *h, uint32_t extra, int mode, const uint8_t *code, uint32_t size) {
    NSNumber *key = @((uint64_t)extra | ((uint64_t)mode << 32));
    pthread_mutex_lock(&fns_lock); id f = h->fns[key]; pthread_mutex_unlock(&fns_lock);
    if (f) return f == (id)[NSNull null] ? nil : f;
    id<MTLFunction> fn = pc_function_mode(h->hash, extra, mode, NULL);       // precompiled / shared with an identical shader
    if (!fn) {
        char err[512];
        ShaderBlob sb = {0};
        if (code) { sb.code = (uint8_t *)code; sb.size = size; }
        else { pthread_mutex_lock(&shader_lock); sb = shaders[FG(s, 0)]; pthread_mutex_unlock(&shader_lock); }
        DxInfo info;
        char *msl = dx_translate_mode(sb.code, sb.size, &info, extra, mode, err, sizeof err);
        if (!msl) {
            static int w; if (w++ < 32) fprintf(stderr, "[d3d11-metal] translate failed (stage %d mode %d): %s\n", h->info.stage, mode, err);
        } else {
            fn = pc_function_mode(h->hash, extra, mode, msl);
            free(msl);
        }
    }
    pthread_mutex_lock(&fns_lock); h->fns[key] = fn ?: (id)[NSNull null]; pthread_mutex_unlock(&fns_lock);
    return fn;
}
static id<MTLFunction> shader_fn_mode(uint32_t s, D11Shader *h, uint32_t extra, int mode) { return shader_fn_blob(s, h, extra, mode, NULL, 0); }
static id<MTLFunction> shader_fn(uint32_t s, D11Shader *h, uint32_t extra) { return shader_fn_mode(s, h, extra, DX_MODE_NORMAL); }
static int fn_ready(D11Shader *h, uint32_t extra) {
    pthread_mutex_lock(&fns_lock); id f = h->fns[@((uint64_t)extra)]; pthread_mutex_unlock(&fns_lock);
    return f != nil;
}
static NSData *blob_copy(uint32_t s) {
    pthread_mutex_lock(&shader_lock); ShaderBlob sb = shaders[FG(s, 0)]; NSData *d = [NSData dataWithBytes:sb.code length:sb.size]; pthread_mutex_unlock(&shader_lock);
    return d;
}

// ---- vertex input -------------------------------------------------------------------------------------------------------
static MTLVertexFormat vfmt11(uint32_t f) {
    switch (f) {
    case 2: return MTLVertexFormatFloat4; case 3: return MTLVertexFormatUInt4; case 4: return MTLVertexFormatInt4;
    case 6: return MTLVertexFormatFloat3; case 7: return MTLVertexFormatUInt3; case 8: return MTLVertexFormatInt3;
    case 10: return MTLVertexFormatHalf4; case 11: return MTLVertexFormatUShort4Normalized; case 12: return MTLVertexFormatUShort4;
    case 13: return MTLVertexFormatShort4Normalized; case 14: return MTLVertexFormatShort4;
    case 16: return MTLVertexFormatFloat2; case 17: return MTLVertexFormatUInt2; case 18: return MTLVertexFormatInt2;
    case 24: return MTLVertexFormatUInt1010102Normalized;
    case 28: return MTLVertexFormatUChar4Normalized; case 30: return MTLVertexFormatUChar4;
    case 31: return MTLVertexFormatChar4Normalized; case 32: return MTLVertexFormatChar4;
    case 34: return MTLVertexFormatHalf2; case 35: return MTLVertexFormatUShort2Normalized; case 36: return MTLVertexFormatUShort2;
    case 37: return MTLVertexFormatShort2Normalized; case 38: return MTLVertexFormatShort2;
    case 41: return MTLVertexFormatFloat; case 42: return MTLVertexFormatUInt; case 43: return MTLVertexFormatInt;
    case 49: return MTLVertexFormatUChar2Normalized; case 50: return MTLVertexFormatUChar2;
    case 51: return MTLVertexFormatChar2Normalized; case 52: return MTLVertexFormatChar2;
    case 54: return MTLVertexFormatHalf; case 56: return MTLVertexFormatUShortNormalized; case 57: return MTLVertexFormatUShort;
    case 58: return MTLVertexFormatShortNormalized; case 59: return MTLVertexFormatShort;
    case 61: return MTLVertexFormatUCharNormalized; case 62: return MTLVertexFormatUChar;
    case 63: return MTLVertexFormatCharNormalized; case 64: return MTLVertexFormatChar;
    case 87: case 88: return MTLVertexFormatUChar4Normalized_BGRA;
    default: return MTLVertexFormatInvalid;
    }
}
static uint32_t vfmt_size(uint32_t f) { uint32_t b; int blk; fmt_info(f, &b, &blk); return b; }
#define VB_BASE 16
#define VB_MAX 14            // D3D slots 0..13 -> buffer(16..29)
#define ZERO_VB 30
// builds the vertex descriptor for (layout, vs) and the set of slots it reads; key accumulates what it depends on
// per-draw key path: what vdesc() derives from (layout, VS) is fixed, so remember it; only strides vary per draw
typedef struct { uint8_t r, slot, step, zero; uint32_t fmt, off; } VPlanE;
typedef struct { uint32_t lay, lidx, vsh; uint64_t vhash; int n; VPlanE e[32]; } VPlan;
static VPlan vplans[512];
static MTLVertexDescriptor *vdesc(uint32_t lay, D11Shader *vs, uint32_t *slots, uint64_t *key, int build);
static void vkey(uint32_t lay, D11Shader *vs, uint32_t *slots, uint64_t *key) {
    uint32_t vsh = ctx.shader[ST_VS], lidx = lay ? FG(lay, 1) : 0;
    VPlan *P = &vplans[((lay * 2654435761u) ^ (vsh * 40503u)) & 511];
    if (!(P->lay == lay && P->lidx == lidx && P->vsh == vsh && P->vhash == vs->hash && P->n >= 0 && (P->lay || P->vsh))) {
        // build the plan with the full routine, recording its key contributions
        P->lay = lay; P->lidx = lidx; P->vsh = vsh; P->vhash = vs->hash; P->n = 0;
        Layout lcopy, *L = NULL;
        if (lay) { pthread_mutex_lock(&shader_lock); lcopy = layouts[lidx]; pthread_mutex_unlock(&shader_lock); L = &lcopy; }
        uint32_t append[32] = {0}, eoff[32] = {0};
        if (L) for (int i = 0; i < L->n; i++) {
            const LayoutElem *x = &L->e[i]; uint32_t sl = x->slot & 31;
            eoff[i] = x->offset == 0xFFFFFFFFu ? append[sl] : x->offset; append[sl] = eoff[i] + vfmt_size(x->format);
        }
        for (int r = 0; r < 32; r++) {
            if (!(vs->info.in_regs >> r & 1)) continue;
            int sv = 0; const DxSigElem *se = NULL;
            for (int i = 0; i < vs->info.n_in; i++) if (vs->info.in[i].reg == r) { se = &vs->info.in[i]; sv = se->sv; }
            if (sv) continue;
            const LayoutElem *e = NULL; uint32_t off = 0;
            if (L && se) for (int i = 0; i < L->n; i++) {
                const LayoutElem *x = &L->e[i];
                if (!e && x->index == se->index && !strcasecmp(x->name, se->name)) { e = x; off = eoff[i]; }
            }
            VPlanE *pe = &P->e[P->n++];
            pe->r = (uint8_t)r;
            if (!e || vfmt11(e->format) == MTLVertexFormatInvalid || e->slot >= VB_MAX) { pe->zero = 1; continue; }
            pe->zero = 0; pe->slot = (uint8_t)e->slot; pe->step = (uint8_t)e->step; pe->fmt = e->format; pe->off = off;
        }
    }
    *slots = 0;
    for (int i = 0; i < P->n; i++) {
        const VPlanE *pe = &P->e[i];
        if (pe->zero) { *key = (*key ^ (0xEEu + pe->r)) * 1099511628211ull; continue; }
        uint32_t stride = ctx.vb_stride[pe->slot];
        *slots |= 1u << pe->slot;
        *key = (*key ^ (((uint64_t)pe->r << 40) | ((uint64_t)pe->fmt << 32) | ((uint64_t)pe->slot << 24) | pe->off)) * 1099511628211ull;
        *key = (*key ^ (((uint64_t)stride << 8) | pe->step)) * 1099511628211ull;
    }
}
static MTLVertexDescriptor *vdesc(uint32_t lay, D11Shader *vs, uint32_t *slots, uint64_t *key, int build) {
    MTLVertexDescriptor *vd = build ? [MTLVertexDescriptor vertexDescriptor] : nil;   // nil: key and slots only
    *slots = 0;
    Layout lcopy, *L = NULL;
    if (lay) { pthread_mutex_lock(&shader_lock); lcopy = layouts[FG(lay, 1)]; pthread_mutex_unlock(&shader_lock); L = &lcopy; }
    uint32_t append[32] = {0}, eoff[32] = {0};
    int need_zero = 0;
    if (L) for (int i = 0; i < L->n; i++) {
        const LayoutElem *x = &L->e[i];
        uint32_t sl = x->slot & 31;
        eoff[i] = x->offset == 0xFFFFFFFFu ? append[sl] : x->offset;
        append[sl] = eoff[i] + vfmt_size(x->format);
    }
    for (int r = 0; r < 32; r++) {
        if (!(vs->info.in_regs >> r & 1)) continue;
        int sv = 0; const DxSigElem *se = NULL;
        for (int i = 0; i < vs->info.n_in; i++) if (vs->info.in[i].reg == r) { se = &vs->info.in[i]; sv = se->sv; }
        if (sv) continue;
        const LayoutElem *e = NULL;
        uint32_t off = 0;
        if (L && se) {
            for (int i = 0; i < L->n; i++) {
                const LayoutElem *x = &L->e[i];
                if (!e && x->index == se->index && !strcasecmp(x->name, se->name)) { e = x; off = eoff[i]; }
            }
        }
        MTLVertexFormat vf = e ? vfmt11(e->format) : MTLVertexFormatInvalid;
        if (!e || vf == MTLVertexFormatInvalid || e->slot >= VB_MAX) {
            vd.attributes[r].format = se && se->comp == 1 ? MTLVertexFormatUInt4 : se && se->comp == 2 ? MTLVertexFormatInt4 : MTLVertexFormatFloat4;
            vd.attributes[r].offset = 0; vd.attributes[r].bufferIndex = ZERO_VB; need_zero = 1;
            *key = (*key ^ (0xEEu + r)) * 1099511628211ull;
            continue;
        }
        vd.attributes[r].format = vf; vd.attributes[r].offset = off; vd.attributes[r].bufferIndex = VB_BASE + e->slot;
        uint32_t stride = ctx.vb_stride[e->slot];
        MTLVertexBufferLayoutDescriptor *ld = vd.layouts[VB_BASE + e->slot];
        if (stride == 0) { ld.stepFunction = MTLVertexStepFunctionConstant; ld.stepRate = 0; ld.stride = 4; }
        else if (e->step == 1) { ld.stepFunction = MTLVertexStepFunctionPerInstance; ld.stepRate = e->rate ? e->rate : 1; ld.stride = stride; }
        else { ld.stepFunction = MTLVertexStepFunctionPerVertex; ld.stride = stride; }
        *slots |= 1u << e->slot;
        *key = (*key ^ (((uint64_t)r << 40) | ((uint64_t)e->format << 32) | ((uint64_t)e->slot << 24) | off)) * 1099511628211ull;
        *key = (*key ^ (((uint64_t)stride << 8) | e->step)) * 1099511628211ull;
    }
    if (need_zero) { vd.layouts[ZERO_VB].stepFunction = MTLVertexStepFunctionConstant; vd.layouts[ZERO_VB].stepRate = 0; vd.layouts[ZERO_VB].stride = 16; }
    return vd;
}

// ---- render passes ------------------------------------------------------------------------------------------------------
static uint32_t pass_rtv[8], pass_dsv;
static uint32_t pass_w, pass_h, pass_samples;
static MTLPixelFormat pass_cpf[8], pass_dpf, pass_spf;

static void level_size(D11View *v, uint32_t *w, uint32_t *h) {
    D11Tex *t = hget(v->res);
    *w = t ? mip_dim(t->d.w, (uint32_t)v->level) : 1; *h = t ? mip_dim(t->d.h, (uint32_t)v->level) : 1;
}
// opens a render pass on (rtv[], dsv); cmask/colors: colour clears, dclear: 1 depth 2 stencil
typedef struct { id<MTLTexture> tex; NSUInteger level, slice, plane; uint32_t res; int depth; int flags; float col[4]; float z; uint8_t s; int stencil; } PendClear;
static PendClear pend[16]; static int npend;
static int pend_find(D11View *v, int depth) {
    for (int i = 0; i < npend; i++)
        if (pend[i].depth == depth && pend[i].res == v->res && pend[i].level == v->level && pend[i].slice == v->slice && pend[i].plane == v->plane) return i;
    return -1;
}
static void pend_drop(int i) { pend[i] = pend[--npend]; pend[npend].tex = nil; }
// ---- occlusion queries ----------------------------------------------------------------------------------------------------
// Begin/End bracket draws with Metal visibility counting into slots of one shared buffer (a query spanning several render
// passes gets one slot per pass, summed). Results are read once the command buffer completed; a query of the current frame
// that isn't done yet answers "visible" (no CPU stall), one from an earlier frame waits for its already-submitted work.
// Experimental, off by default: ~/Library/Logs/ArkhamOrigins/occlusion-on enables it (read at launch).
@interface D11Query : NSObject { @public uint32_t slots[16]; int nslots, overflow, active, done; uint64_t frame, result; id<MTLCommandBuffer> cb; } @end
@implementation D11Query @end
#define VIS_SLOTS 65536u
static id<MTLBuffer> visbuf; static uint32_t vis_next; static D11Query *cur_query; static int occ_on = -1;
static uint32_t cur_query_handle; static uint64_t cap_query_frame = ~0ull;
static int menc_vis;      // the open render encoder was created with visbuf attached
static uint64_t m_q_issued, m_q_real, m_q_young, m_q_waited, m_q_zero;
static int occ_enabled(void) {
    if (occ_on < 0) {
        const char *home = getenv("HOME"); char fp[1024];
        // OFF by default: in play ~90% of queries came back "hidden" (world objects and Batman vanished / popped) and
        // reading last frame's results stalled the CPU every frame. Opt in with the file occlusion-on.
        snprintf(fp, sizeof fp, "%s/Library/Logs/ArkhamOrigins/occlusion-on", home ? home : "/tmp");
        occ_on = access(fp, F_OK) == 0;
        fprintf(stderr, "[d3d11-metal] occlusion queries %s\n", occ_on ? "ON (occlusion-on file: real GPU results, experimental)" : "off (always visible)");
    }
    return occ_on && mdev;
}
static void query_slot_open(void) {      // the open render encoder starts counting for cur_query
    if (!cur_query || !menc) return;
    if (!visbuf || !menc_vis) { cur_query->overflow = 1; return; }   // can't count in this pass: the query answers "visible"
    if (cur_query->nslots >= 16) { cur_query->overflow = 1; return; }
    uint32_t sl = vis_next++ % VIS_SLOTS;
    ((uint64_t *)visbuf.contents)[sl] = 0;
    cur_query->slots[cur_query->nslots++] = sl;
    [menc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:sl * 8];
}
static void mquery_begin(uint32_t q) {
    MLOCK
    if (occ_enabled()) {
        D11Query *h = hget(q);
        if (!h || ![h isKindOfClass:[D11Query class]]) { h = [D11Query new]; hput(q, h); }
        h->nslots = 0; h->overflow = 0; h->done = 0; h->active = 1; h->result = 0; h->cb = nil; h->frame = mframe;
        if (cur_query && menc && menc_vis) [menc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
        cur_query = h; cur_query_handle = q; m_q_issued++;
        query_slot_open();
    }
    MUNLOCK
}
static void mquery_end(uint32_t q) {
    MLOCK
    D11Query *h = occ_on > 0 ? hget(q) : nil;
    if (h && [h isKindOfClass:[D11Query class]] && h->active) {
        if (cur_query == h) { if (menc && menc_vis) [menc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0]; cur_query = nil; }
        h->active = 0;
        ensure_cmd11();
        h->cb = mcmd;       // all its slots are in this or earlier command buffers of the same queue
        if (!h->nslots) { h->done = 1; h->result = 0; }
    }
    MUNLOCK
}
static int mquery_get(uint32_t q, uint64_t *count) {
    int r = 0;
    MLOCK
    D11Query *h = occ_on > 0 ? hget(q) : nil;
    if (h && [h isKindOfClass:[D11Query class]] && !h->active && !h->overflow) {
        if (!h->done && h->cb) {
            MTLCommandBufferStatus st = h->cb.status;
            if (st < MTLCommandBufferStatusCompleted && h->frame < mframe && st >= MTLCommandBufferStatusCommitted) {
                [h->cb waitUntilCompleted]; m_q_waited++; st = h->cb.status;
            }
            if (st >= MTLCommandBufferStatusCompleted) {
                uint64_t sum = 0; const uint64_t *v = visbuf.contents;
                for (int i = 0; i < h->nslots; i++) sum += v[h->slots[i]];
                h->result = sum; h->done = 1; h->cb = nil;
                if (!sum) m_q_zero++;
            }
        }
        if (h->done) { *count = h->result; r = 1; m_q_real++; } else m_q_young++;
        if (h->done && h->frame == cap_query_frame) fprintf(stderr, "[occl] captured frame query %#x -> %llu samples (%d slots)\n", q, (unsigned long long)h->result, h->nslots);
    }
    MUNLOCK
    return r;
}
static int begin_pass(const uint32_t *rtv, uint32_t dsv, uint32_t cmask, const float (*colors)[4], int dclear, float z, uint8_t st) {
    end_all(); ensure_cmd11();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    int any = 0;
    pass_w = pass_h = 0; pass_samples = 1;
    for (int i = 0; i < 8; i++) {
        pass_rtv[i] = rtv[i]; pass_cpf[i] = MTLPixelFormatInvalid;
        if (!rtv[i]) continue;
        D11View *v = hview(rtv[i]);
        if (!v->tex) continue;
        MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[i];
        a.texture = v->tex; a.level = v->level; a.slice = v->slice; a.depthPlane = v->plane;
        int pc = npend ? pend_find(v, 0) : -1;
        if (cmask >> i & 1) { a.loadAction = MTLLoadActionClear; a.clearColor = MTLClearColorMake(colors[i][0], colors[i][1], colors[i][2], colors[i][3]); }
        else if (pc >= 0) { a.loadAction = MTLLoadActionClear; a.clearColor = MTLClearColorMake(pend[pc].col[0], pend[pc].col[1], pend[pc].col[2], pend[pc].col[3]); }
        else a.loadAction = MTLLoadActionLoad;
        if (pc >= 0) { pend_drop(pc); m_clears_folded++; }
        a.storeAction = MTLStoreActionStore;
        pass_cpf[i] = v->tex.pixelFormat;
        if (!any) { level_size(v, &pass_w, &pass_h); pass_samples = (uint32_t)v->tex.sampleCount; }
        any = 1;
    }
    pass_dsv = dsv; pass_dpf = pass_spf = MTLPixelFormatInvalid;
    if (dsv) {
        D11View *v = hview(dsv);
        D11Tex *t = hget(v->res);
        if (v->tex && t) {
            int pc = npend ? pend_find(v, 1) : -1;
            if (pc >= 0) {
                if (dclear == 0) { dclear = pend[pc].flags; z = pend[pc].z; st = pend[pc].s; }
                pend_drop(pc); m_clears_folded++;
            }
            rp.depthAttachment.texture = v->tex; rp.depthAttachment.level = v->level; rp.depthAttachment.slice = v->slice;
            rp.depthAttachment.loadAction = (dclear & 1) ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.depthAttachment.clearDepth = z; rp.depthAttachment.storeAction = MTLStoreActionStore;
            pass_dpf = v->tex.pixelFormat;
            if (t->stencil) {
                rp.stencilAttachment.texture = v->tex; rp.stencilAttachment.level = v->level; rp.stencilAttachment.slice = v->slice;
                rp.stencilAttachment.loadAction = (dclear & 2) ? MTLLoadActionClear : MTLLoadActionLoad;
                rp.stencilAttachment.clearStencil = st; rp.stencilAttachment.storeAction = MTLStoreActionStore;
                pass_spf = v->tex.pixelFormat;
            }
            if (!any) { level_size(v, &pass_w, &pass_h); pass_samples = (uint32_t)v->tex.sampleCount; }
            any = 1;
        }
    }
    if (!any) return 0;
    int tsi = ts_slot();
    if (tsi >= 0) {
        rp.sampleBufferAttachments[0].sampleBuffer = ts_sb;
        rp.sampleBufferAttachments[0].startOfVertexSampleIndex = 2 * tsi; rp.sampleBufferAttachments[0].endOfVertexSampleIndex = MTLCounterDontSample;
        rp.sampleBufferAttachments[0].startOfFragmentSampleIndex = MTLCounterDontSample; rp.sampleBufferAttachments[0].endOfFragmentSampleIndex = 2 * tsi + 1;
        char *d = ts_info[tsi].desc; int o = snprintf(d, sizeof ts_info[tsi].desc, "%ux%u", pass_w, pass_h);
        for (int i = 0; i < 8; i++) if (rp.colorAttachments[i].texture)
            o += snprintf(d + o, sizeof ts_info[tsi].desc - o, " c%d=%s%s", i, pf_name(rp.colorAttachments[i].texture.pixelFormat),
                          rp.colorAttachments[i].loadAction == MTLLoadActionClear ? "(clear)" : "");
        if (rp.depthAttachment.texture) snprintf(d + o, sizeof ts_info[tsi].desc - o, " depth%s", rp.depthAttachment.loadAction == MTLLoadActionClear ? "(clear)" : "");
    }
    if (!visbuf && occ_enabled()) visbuf = [mdev newBufferWithLength:VIS_SLOTS * 8 options:MTLResourceStorageModeShared];
    if (visbuf) rp.visibilityResultBuffer = visbuf;
    menc = [mcmd renderCommandEncoderWithDescriptor:rp];
    ec_reset();
    menc_vis = visbuf != nil;
    if (menc && cur_query) query_slot_open();
    if (menc) {
        static uint32_t passno; static uint64_t pass_frame;
        if (pass_frame != mframe) { pass_frame = mframe; passno = 0; }
        passno++;
        if (cap_on) menc.label = [NSString stringWithFormat:@"frame %llu pass %u %ux%u rtv0 %x dsv %x", (unsigned long long)mframe, passno - 1, pass_w, pass_h, rtv[0], dsv];
    }
    return menc != nil;
}
// deferred clears: folded into the next pass that attaches the same texture/level/slice, else flushed as a clear pass
static void flush_clears(void) {
    if (!npend) return;
    end_all(); ensure_cmd11();
    while (npend) {
        PendClear *c = &pend[npend - 1];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        if (!c->depth) {
            MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[0];
            a.texture = c->tex; a.level = c->level; a.slice = c->slice; a.depthPlane = c->plane;
            a.loadAction = MTLLoadActionClear; a.storeAction = MTLStoreActionStore; a.clearColor = MTLClearColorMake(c->col[0], c->col[1], c->col[2], c->col[3]);
        } else {
            rp.depthAttachment.texture = c->tex; rp.depthAttachment.level = c->level; rp.depthAttachment.slice = c->slice;
            rp.depthAttachment.loadAction = (c->flags & 1) ? MTLLoadActionClear : MTLLoadActionLoad; rp.depthAttachment.clearDepth = c->z;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (c->stencil) {
                rp.stencilAttachment.texture = c->tex; rp.stencilAttachment.level = c->level; rp.stencilAttachment.slice = c->slice;
                rp.stencilAttachment.loadAction = (c->flags & 2) ? MTLLoadActionClear : MTLLoadActionLoad; rp.stencilAttachment.clearStencil = c->s;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }
        id<MTLRenderCommandEncoder> e = [mcmd renderCommandEncoderWithDescriptor:rp];
        [e endEncoding];
        m_clears_flushed++;
        pend_drop(npend - 1);
    }
    memset(pass_rtv, 0xFF, sizeof pass_rtv);
}
// a draw about to sample a texture whose clear is still pending
static void flush_clears_for_srvs(void) {
    if (!npend) return;
    for (int st = 0; st < NSTAGE; st++) for (int i = 0; i < 128; i++) {
        uint32_t sv = ctx.srv[st][i];
        if (!sv) continue;
        D11View *v = hview(sv);
        if (!v || v->is_buffer) continue;
        for (int k = 0; k < npend; k++) if (pend[k].res == v->res) { flush_clears(); return; }
    }
}
static int draw_uses_depth(void) {
    if (!ctx.dss) return 1;                                   // default state: depth test on
    const uint32_t *dw = (const uint32_t *)(void *)(MEM + F(ctx.dss, 0));
    return dw[0] != 0 || dw[3] != 0;                          // DepthEnable / StencilEnable
}
static int pass_nodepth;   // the open pass left ctx.dsv unattached
// does any bound SRV read the texture of depth view `dsv`?
static int srvs_read_dsv(uint32_t dsv) {
    D11View *d = dsv ? hview(dsv) : NULL;
    if (!d) return 0;
    for (int st = 0; st < NSTAGE; st++) for (int i = 0; i < 128; i++) {
        uint32_t sv = ctx.srv[st][i];
        if (!sv) continue;
        D11View *v = hview(sv);
        if (v && v->res == d->res) return 1;
    }
    return 0;
}
static int ensure_pass(void) {
    int uses_depth = !ctx.dsv || draw_uses_depth();
    int want_depth = !popt_on() || uses_depth;
    if (menc && !memcmp(pass_rtv, ctx.rtv, sizeof pass_rtv) && pass_dsv == ctx.dsv && !(pass_nodepth && want_depth)) return 1;
    // Same colour targets, only the depth view changed, and this draw neither tests nor writes depth/stencil: draw into
    // the open pass. (UE3's per-light loop switches between the read-only and writable depth views around a full-screen
    // draw with depth off; a new pass there costs a full load/store of the 1440p targets, twelve times a frame.)
    if (menc && popt_on() && !uses_depth && !memcmp(pass_rtv, ctx.rtv, sizeof pass_rtv) && !srvs_read_dsv(pass_dsv)) { m_pass_kept++; return 1; }
    // a pass without colour targets must keep its depth buffer
    int anyc = 0; for (int i = 0; i < 8; i++) anyc |= ctx.rtv[i] != 0;
    if (!anyc) want_depth = 1;
    int r = begin_pass(ctx.rtv, want_depth ? ctx.dsv : 0, 0, NULL, 0, 0, 0);
    pass_dsv = ctx.dsv; pass_nodepth = !want_depth && ctx.dsv;
    if (pass_nodepth) m_depth_dropped++;
    return r;
}

static void mclear_rtv(uint32_t rtv, const float *c) {
    MLOCK
    if (mdev && rtv) {
        uint32_t r[8] = {rtv}; float col[8][4]; memcpy(col[0], c, 16);
        if (cap_on) fprintf(cap_txt, "ClearRenderTargetView %#x to %g %g %g %g\n", rtv, c[0], c[1], c[2], c[3]);
        D11View *v = popt_on() ? hview(rtv) : nil;
        if (v && v->tex && !cap_on) {
            int i = pend_find(v, 0);
            if (i < 0) { if (npend == 16) flush_clears(); i = npend++; }
            pend[i] = (PendClear){ .tex = v->tex, .level = v->level, .slice = v->slice, .plane = v->plane, .res = v->res, .depth = 0 };
            memcpy(pend[i].col, c, 16);
            // the open pass renders to it: end it so the next draw reopens with the clear as load action
            for (int k = 0; k < 8; k++) if (menc && pass_rtv[k] && pass_rtv[k] != 0xFFFFFFFFu) {
                D11View *pv = hview(pass_rtv[k]);
                if (pv && pv->res == v->res && pv->level == v->level && pv->slice == v->slice) { end_render(); memset(pass_rtv, 0xFF, sizeof pass_rtv); break; }
            }
        } else {
            if (begin_pass(r, 0, 1, col, 0, 0, 0)) end_render();
            memset(pass_rtv, 0xFF, sizeof pass_rtv);     // next draw reopens with the bound targets
        }
    }
    MUNLOCK
}
static void mclear_dsv(uint32_t dsv, uint32_t flags, float z, uint8_t s) {
    MLOCK
    if (mdev && dsv) {
        uint32_t r[8] = {0};
        if (cap_on) fprintf(cap_txt, "ClearDepthStencilView %#x flags %u depth %g stencil %u\n", dsv, flags, z, s);
        D11View *v = popt_on() ? hview(dsv) : nil;
        D11Tex *t = v ? hget(v->res) : nil;
        if (v && v->tex && t && !cap_on && (flags & 3)) {
            int i = pend_find(v, 1);
            if (i >= 0) {   // merge with an earlier pending clear of the same view
                if (flags & 1) pend[i].z = z;
                if (flags & 2) pend[i].s = s;
                pend[i].flags |= (int)(flags & 3);
            } else {
                if (npend == 16) flush_clears();
                i = npend++;
                pend[i] = (PendClear){ .tex = v->tex, .level = v->level, .slice = v->slice, .plane = 0, .res = v->res, .depth = 1,
                                       .flags = (int)(flags & 3), .z = z, .s = s, .stencil = t->stencil };
            }
            if (menc && pass_dsv && !pass_nodepth) {
                D11View *pv = hview(pass_dsv);
                if (pv && pv->res == v->res && pv->level == v->level && pv->slice == v->slice) { end_render(); memset(pass_rtv, 0xFF, sizeof pass_rtv); }
            }
        } else {
            if (begin_pass(r, dsv, 0, NULL, (int)(flags & 3), z, s)) end_render();
            memset(pass_rtv, 0xFF, sizeof pass_rtv);
        }
    }
    MUNLOCK
}


// ---- frame capture (diagnostics) ----------------------------------------------------------------------------------------
// Captures one whole frame: every render pass's targets as PNG + value statistics, a per-draw state listing, and the DXBC
// of every shader used. Triggered automatically (first menu-like and first gameplay-like frame) or by creating the file
// ~/Library/Logs/ArkhamOrigins/capture-now. Output: ~/Library/Logs/ArkhamOrigins/capture-N/
@interface CapImg : NSObject { @public id<MTLBuffer> buf; uint32_t w, h, bpr; MTLPixelFormat pf; int pass, att; } @end
@implementation CapImg @end
static NSMutableArray<CapImg *> *cap_imgs;
static void cap_dump_vb_impl(uint32_t count, uint32_t start, int32_t basev);
static char cap_dir[1024]; static int cap_pass, cap_pass_draws, cap_n; static size_t cap_bytes;
static NSMutableSet<NSNumber *> *cap_shaders;
static NSMutableArray *cap_tess;   // per tessellated draw: @[factors copy, patch-constant copy, npatch, pcs]
static int pf_bpp(MTLPixelFormat p) {
    switch (p) {
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatRG11B10Float: case MTLPixelFormatR32Float: case MTLPixelFormatRG16Float:
    case MTLPixelFormatRG16Unorm: case MTLPixelFormatDepth32Float: case MTLPixelFormatDepth32Float_Stencil8: case MTLPixelFormatR32Uint: return 4;
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRG32Float: return 8;
    case MTLPixelFormatRGBA32Float: return 16;
    case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatRG8Unorm: case MTLPixelFormatDepth16Unorm: return 2;
    case MTLPixelFormatR8Unorm: case MTLPixelFormatA8Unorm: return 1;
    default: return 0;
    }
}
static void cap_snap(id<MTLTexture> t, NSUInteger level, NSUInteger slice, NSUInteger plane, int att) {
    if (!t) return;
    MTLPixelFormat pf = t.pixelFormat; int bpp = pf_bpp(pf);
    uint32_t w = (uint32_t)MAX(1, t.width >> level), h = (uint32_t)MAX(1, t.height >> level);
    if (!bpp || t.sampleCount > 1) { fprintf(cap_txt, "    att %d: %ux%u pf %lu samples %lu not captured\n", att, w, h, (unsigned long)pf, (unsigned long)t.sampleCount); return; }
    CapImg *ci = [CapImg new];
    ci->w = w; ci->h = h; ci->bpr = w * (uint32_t)bpp; ci->pf = pf; ci->pass = cap_pass; ci->att = att;
    ci->buf = [mdev newBufferWithLength:(NSUInteger)ci->bpr * h options:MTLResourceStorageModeShared];
    cap_bytes += (size_t)ci->bpr * h;
    id<MTLBlitCommandEncoder> b = [mcmd blitCommandEncoder];
    MTLBlitOption opt = pf == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
    if (t.textureType == MTLTextureType3D) slice = 0; else plane = 0;
    [b copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, plane) sourceSize:MTLSizeMake(w, h, 1)
              toBuffer:ci->buf destinationOffset:0 destinationBytesPerRow:ci->bpr destinationBytesPerImage:(NSUInteger)ci->bpr * h options:opt];
    [b endEncoding];
    [cap_imgs addObject:ci];
}
static void cap_pass_end(void) {
    if (!cap_pass_draws) return;
    fprintf(cap_txt, "  end of pass %d: %d draws\n", cap_pass, cap_pass_draws);
    if (cap_imgs.count < 600 && cap_bytes < ((size_t)3600 << 20)) {   // enough for a whole 1440p frame (~95 passes)
        for (int i = 0; i < 8; i++) if (pass_rtv[i] && pass_rtv[i] != 0xFFFFFFFFu) { D11View *v = hview(pass_rtv[i]); if (v) cap_snap(v->tex, v->level, v->slice, v->plane, i); }
        if (pass_dsv) { D11View *v = hview(pass_dsv); if (v) cap_snap(v->tex, v->level, v->slice, 0, 8); }
    }
    cap_pass++; cap_pass_draws = 0;
}
static const char *pf_name(MTLPixelFormat p) {
    switch (p) {
    case MTLPixelFormatRGBA8Unorm: return "rgba8"; case MTLPixelFormatRGBA8Unorm_sRGB: return "rgba8srgb"; case MTLPixelFormatBGRA8Unorm: return "bgra8";
    case MTLPixelFormatBGRA8Unorm_sRGB: return "bgra8srgb"; case MTLPixelFormatRGB10A2Unorm: return "rgb10a2"; case MTLPixelFormatRG11B10Float: return "rg11b10f";
    case MTLPixelFormatR32Float: return "r32f"; case MTLPixelFormatRG16Float: return "rg16f"; case MTLPixelFormatRG16Unorm: return "rg16";
    case MTLPixelFormatDepth32Float: return "d32f"; case MTLPixelFormatDepth32Float_Stencil8: return "d32fs8"; case MTLPixelFormatRGBA16Float: return "rgba16f";
    case MTLPixelFormatRGBA16Unorm: return "rgba16"; case MTLPixelFormatRG32Float: return "rg32f"; case MTLPixelFormatRGBA32Float: return "rgba32f";
    case MTLPixelFormatR16Float: return "r16f"; case MTLPixelFormatR16Unorm: return "r16"; case MTLPixelFormatRG8Unorm: return "rg8";
    case MTLPixelFormatDepth16Unorm: return "d16"; case MTLPixelFormatR8Unorm: return "r8"; case MTLPixelFormatA8Unorm: return "a8";
    case MTLPixelFormatR32Uint: return "r32u"; default: return "?";
    }
}
static float f11(uint32_t v, int mb) {   // unsigned small float: 5-bit exponent, mb-bit mantissa
    uint32_t e = v >> mb, m = v & ((1u << mb) - 1);
    if (e == 31) return m ? NAN : INFINITY;
    if (!e) return ldexpf((float)m, -14 - mb);
    return ldexpf(1.0f + (float)m / (float)(1u << mb), (int)e - 15);
}
static void cap_px(const CapImg *ci, const uint8_t *p, float o[4]) {
    o[0] = o[1] = o[2] = 0; o[3] = 1;
    switch (ci->pf) {
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: for (int k = 0; k < 4; k++) o[k] = p[k] / 255.0f; break;
    case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: o[0] = p[2] / 255.0f; o[1] = p[1] / 255.0f; o[2] = p[0] / 255.0f; o[3] = p[3] / 255.0f; break;
    case MTLPixelFormatRGB10A2Unorm: { uint32_t v; memcpy(&v, p, 4); o[0] = (v & 1023) / 1023.0f; o[1] = (v >> 10 & 1023) / 1023.0f; o[2] = (v >> 20 & 1023) / 1023.0f; o[3] = (v >> 30) / 3.0f; break; }
    case MTLPixelFormatRG11B10Float: { uint32_t v; memcpy(&v, p, 4); o[0] = f11(v & 2047, 6); o[1] = f11(v >> 11 & 2047, 6); o[2] = f11(v >> 22, 5); break; }
    case MTLPixelFormatR32Float: case MTLPixelFormatDepth32Float: case MTLPixelFormatDepth32Float_Stencil8: memcpy(o, p, 4); o[1] = o[2] = o[0]; break;
    case MTLPixelFormatR32Uint: { uint32_t v; memcpy(&v, p, 4); o[0] = o[1] = o[2] = (float)v; break; }
    case MTLPixelFormatRG16Float: { __fp16 h[2]; memcpy(h, p, 4); o[0] = h[0]; o[1] = h[1]; break; }
    case MTLPixelFormatRG16Unorm: { uint16_t h[2]; memcpy(h, p, 4); o[0] = h[0] / 65535.0f; o[1] = h[1] / 65535.0f; break; }
    case MTLPixelFormatRGBA16Float: { __fp16 h[4]; memcpy(h, p, 8); for (int k = 0; k < 4; k++) o[k] = h[k]; break; }
    case MTLPixelFormatRGBA16Unorm: { uint16_t h[4]; memcpy(h, p, 8); for (int k = 0; k < 4; k++) o[k] = h[k] / 65535.0f; break; }
    case MTLPixelFormatRG32Float: memcpy(o, p, 8); break;
    case MTLPixelFormatRGBA32Float: memcpy(o, p, 16); break;
    case MTLPixelFormatR16Float: { __fp16 h; memcpy(&h, p, 2); o[0] = o[1] = o[2] = h; break; }
    case MTLPixelFormatR16Unorm: case MTLPixelFormatDepth16Unorm: { uint16_t h; memcpy(&h, p, 2); o[0] = o[1] = o[2] = h / 65535.0f; break; }
    case MTLPixelFormatRG8Unorm: o[0] = p[0] / 255.0f; o[1] = p[1] / 255.0f; break;
    case MTLPixelFormatR8Unorm: o[0] = o[1] = o[2] = p[0] / 255.0f; break;
    case MTLPixelFormatA8Unorm: o[3] = p[0] / 255.0f; o[0] = o[1] = o[2] = o[3]; break;
    default: break;
    }
}
static void cap_write(CapImg *ci) {
    const uint8_t *src = ci->buf.contents;
    float mn[4] = {INFINITY, INFINITY, INFINITY, INFINITY}, mx[4] = {-INFINITY, -INFINITY, -INFINITY, -INFINITY}; double sum[4] = {0};
    uint64_t nan = 0, inf = 0; int bpp = pf_bpp(ci->pf);
    for (uint32_t y = 0; y < ci->h; y++) for (uint32_t x = 0; x < ci->w; x++) {
        float o[4]; cap_px(ci, src + (size_t)y * ci->bpr + (size_t)x * bpp, o);
        for (int k = 0; k < 4; k++) {
            if (isnan(o[k])) { nan++; continue; }
            if (isinf(o[k])) { inf++; continue; }
            if (o[k] < mn[k]) mn[k] = o[k];
            if (o[k] > mx[k]) mx[k] = o[k];
            sum[k] += o[k];
        }
    }
    double np = (double)ci->w * ci->h;
    int depth = pf_is_depth(ci->pf);
    char name[1200]; snprintf(name, sizeof name, "%s/pass%03d_%s.png", cap_dir, ci->pass, ci->att == 8 ? "depth" : (char[]){'c', (char)('0' + ci->att), 0});
    fprintf(cap_txt, "pass %d %s %ux%u %s: min %g %g %g %g max %g %g %g %g mean %g %g %g %g nan %llu inf %llu\n", ci->pass,
            ci->att == 8 ? "depth" : "color", ci->w, ci->h, pf_name(ci->pf), mn[0], mn[1], mn[2], mn[3], mx[0], mx[1], mx[2], mx[3],
            sum[0] / np, sum[1] / np, sum[2] / np, sum[3] / np, (unsigned long long)nan, (unsigned long long)inf);
    // PNG: colour clamped to [0,1] (alpha forced opaque); depth normalised to its own range
    uint32_t W = ci->w, H = ci->h, step = 1;
    while (W / step > 1920 || H / step > 1920) step++;
    uint32_t ow = W / step, oh = H / step;
    uint8_t *px = malloc((size_t)ow * oh * 4);
    float lo = mn[0], range = mx[0] > mn[0] ? mx[0] - mn[0] : 1;
    if (depth) {   // raw depth at 1/4 resolution (little-endian float32, w/4 x h/4) for offline visibility checks
        char rn[1300]; snprintf(rn, sizeof rn, "%s/pass%03d_depth_%ux%u.f32", cap_dir, ci->pass, W / 4, H / 4);
        FILE *rf = fopen(rn, "wb");
        for (uint32_t y = 0; rf && y < H / 4; y++) for (uint32_t x = 0; x < W / 4; x++) {
            float o[4]; cap_px(ci, src + (size_t)(y * 4) * ci->bpr + (size_t)(x * 4) * bpp, o); fwrite(o, 4, 1, rf);
        }
        if (rf) fclose(rf);
    }
    for (uint32_t y = 0; y < oh; y++) for (uint32_t x = 0; x < ow; x++) {
        float o[4]; cap_px(ci, src + (size_t)(y * step) * ci->bpr + (size_t)(x * step) * bpp, o);
        uint8_t *d = px + ((size_t)y * ow + x) * 4;
        for (int k = 0; k < 3; k++) {
            float v = depth ? (o[0] - lo) / range : o[k];
            if (isnan(v)) { d[0] = 255; d[1] = 0; d[2] = 255; break; }   // NaN = magenta
            d[k] = (uint8_t)(fminf(fmaxf(v, 0), 1) * 255.0f + 0.5f);
        }
        d[3] = 255;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(px, ow, oh, 8, (size_t)ow * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = cg ? CGBitmapContextCreateImage(cg) : NULL;
    if (img) {
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)name, (CFIndex)strlen(name), false);
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
        if (dst) { CGImageDestinationAddImage(dst, img, NULL); CGImageDestinationFinalize(dst); CFRelease(dst); }
        CFRelease(url); CGImageRelease(img);
    }
    if (cg) CGContextRelease(cg);
    CGColorSpaceRelease(cs); free(px);
}
static void cap_begin(void) {
    const char *home = getenv("HOME");
    snprintf(cap_dir, sizeof cap_dir, "%s/Library/Logs/ArkhamOrigins/capture-%d", home ? home : "/tmp", cap_n++);
    mkdir(cap_dir, 0755);
    char p[1100]; snprintf(p, sizeof p, "%s/shaders", cap_dir); mkdir(p, 0755);
    snprintf(p, sizeof p, "%s/frame.txt", cap_dir);
    cap_txt = fopen(p, "w");
    if (!cap_txt) return;
    cap_imgs = [NSMutableArray array]; cap_shaders = [NSMutableSet set]; cap_tess = [NSMutableArray array];
    cap_pass = 0; cap_pass_draws = 0; cap_bytes = 0; cap_on = 1; cap_query_frame = mframe;
    fprintf(stderr, "[d3d11-metal] capturing frame %llu into %s\n", (unsigned long long)mframe, cap_dir);
}
static void cap_finish(void) {   // after the frame's command buffer completed
    cap_on = 0;
    for (CapImg *ci in cap_imgs) @autoreleasepool { cap_write(ci); }
    pthread_mutex_lock(&shader_lock);
    for (NSNumber *n in cap_shaders) {
        uint32_t s = n.unsignedIntValue; ShaderBlob *b = &shaders[FG(s, 0)];
        char p[1200]; snprintf(p, sizeof p, "%s/shaders/%08x_%s.dxbc", cap_dir, s, b->kind == K_VS ? "vs" : b->kind == K_PS ? "ps" : b->kind == K_HS ? "hs" :
                                                                                    b->kind == K_DS ? "ds" : b->kind == K_GS ? "gs" : "xx");
        FILE *f = fopen(p, "wb"); if (f) { fwrite(b->code, 1, b->size, f); fclose(f); }
    }
    pthread_mutex_unlock(&shader_lock);
    // tessellation factors / patch constants the hull shaders produced (shared copies made during the capture)
    char tp[1200]; snprintf(tp, sizeof tp, "%s/tess.txt", cap_dir);
    FILE *tf = cap_tess.count ? fopen(tp, "w") : NULL;
    int ti = 0;
    for (NSArray *e in cap_tess) {
        id<MTLBuffer> fb = e[0], pb = e[1]; uint32_t np = [e[2] unsignedIntValue], pcs = [e[3] unsignedIntValue];
        const __fp16 *f = (const __fp16 *)fb.contents;
        uint32_t zero = 0, nan = 0; float lo = 1e30f, hi = -1e30f, ilo = 1e30f, ihi = -1e30f;
        for (uint32_t k = 0; k < np; k++) {
            float a = f[4 * k], b = f[4 * k + 1], c = f[4 * k + 2], in = f[4 * k + 3];
            if (a != a || b != b || c != c || in != in) { nan++; continue; }
            if (a <= 0 || b <= 0 || c <= 0) zero++;
            lo = fminf(lo, fminf(a, fminf(b, c))); hi = fmaxf(hi, fmaxf(a, fmaxf(b, c))); ilo = fminf(ilo, in); ihi = fmaxf(ihi, in);
        }
        fprintf(tf, "#%d: %u patches, %u culled (factor <= 0), %u NaN; edge %.2f..%.2f inside %.2f..%.2f\n", ti++, np, zero, nan, lo, hi, ilo, ihi);
        const float *pc = (const float *)pb.contents;
        for (uint32_t k = 0; k < np && k < 3; k++) {
            fprintf(tf, "   patch %u:", k);
            for (uint32_t r = 0; r < pcs; r++) fprintf(tf, " pc%u=(%g %g %g %g)", r, pc[(k * pcs + r) * 4], pc[(k * pcs + r) * 4 + 1], pc[(k * pcs + r) * 4 + 2], pc[(k * pcs + r) * 4 + 3]);
            fprintf(tf, "\n");
        }
    }
    if (tf) fclose(tf);
    cap_tess = nil;
    fclose(cap_txt); cap_txt = NULL; cap_imgs = nil; cap_shaders = nil;
    fprintf(stderr, "[d3d11-metal] capture written to %s\n", cap_dir);
}
static void cap_draw(int indexed, uint32_t count, uint32_t inst, uint32_t start, int32_t basev, MTLViewport vp, uint32_t cull) {
    if (!cap_pass_draws) {
        fprintf(cap_txt, "pass %d: %ux%u samples %u", cap_pass, pass_w, pass_h, pass_samples);
        for (int i = 0; i < 8; i++) if (pass_cpf[i]) fprintf(cap_txt, " c%d=%s(rtv %#x)", i, pf_name(pass_cpf[i]), pass_rtv[i]);
        if (pass_dpf) fprintf(cap_txt, " depth=%s(dsv %#x)", pf_name(pass_dpf), pass_dsv);
        fprintf(cap_txt, "\n");
    }
    cap_pass_draws++;
    uint32_t vs = ctx.shader[ST_VS], ps = ctx.shader[ST_PS];
    if (vs) [cap_shaders addObject:@(vs)];
    if (ps) [cap_shaders addObject:@(ps)];
    if (ctx.shader[ST_HS]) [cap_shaders addObject:@(ctx.shader[ST_HS])];
    if (ctx.shader[ST_DS]) [cap_shaders addObject:@(ctx.shader[ST_DS])];
    if (ctx.shader[ST_HS] || ctx.shader[ST_DS]) {
        fprintf(cap_txt, "  [tessellated #%lu] hs %#x ds %#x", (unsigned long)cap_tess.count - 1, ctx.shader[ST_HS], ctx.shader[ST_DS]);
        for (int st = ST_HS; st <= ST_DS; st++) {
            fprintf(cap_txt, " %s-srv", st == ST_HS ? "hs" : "ds");
            for (int i = 0; i < 16; i++) if (ctx.srv[st][i]) {
                D11View *v = hview(ctx.srv[st][i]);
                fprintf(cap_txt, " %d:%s%ux%u%s", i, v && v->tex ? pf_name(v->tex.pixelFormat) : "-", v && v->tex ? (unsigned)v->tex.width : 0,
                        v && v->tex ? (unsigned)v->tex.height : 0, v && v->is_buffer ? "(buffer)" : "");
            }
            fprintf(cap_txt, " cb");
            for (int i = 0; i < 14; i++) if (ctx.cb[st][i]) fprintf(cap_txt, " %d", i);
        }
        fprintf(cap_txt, "\n");
    }
    const uint32_t *dw = ctx.dss ? (const uint32_t *)(void *)(MEM + F(ctx.dss, 0)) : NULL;
    fprintf(cap_txt, "  %s %u x%u start %u base %d vs %#x ps %#x topo %u vp %.0f,%.0f %.0fx%.0f z %.2f-%.2f cull %u depth %s",
            indexed ? "DrawIndexed" : "Draw", count, inst, start, basev, vs, ps, ctx.topology, vp.originX, vp.originY, vp.width, vp.height,
            vp.znear, vp.zfar, cull, dw ? (dw[0] ? (dw[1] ? "test+write" : "test") : "off") : "default");
    if (dw && dw[0]) fprintf(cap_txt, " func %u", dw[2]);
    fprintf(cap_txt, " blend %#x srv", ctx.blend);
    for (int i = 0; i < 16; i++) if (ctx.srv[ST_PS][i]) {
        D11View *v = hview(ctx.srv[ST_PS][i]);
        fprintf(cap_txt, " %d:%s%ux%u", i, v && v->tex ? pf_name(v->tex.pixelFormat) : "-", v && v->tex ? (unsigned)v->tex.width : 0, v && v->tex ? (unsigned)v->tex.height : 0);
    }
    fprintf(cap_txt, " cbvs");
    for (int i = 0; i < 14; i++) if (ctx.cb[ST_VS][i]) fprintf(cap_txt, " %d", i);
    fprintf(cap_txt, " cbps");
    for (int i = 0; i < 14; i++) if (ctx.cb[ST_PS][i]) fprintf(cap_txt, " %d", i);
    fprintf(cap_txt, "\n");
    if (!indexed && count <= 6) {   // fullscreen passes: constant buffer contents as the GPU will get them
        for (int st = ST_VS; st <= ST_PS; st += ST_PS - ST_VS) for (int i = 0; i < 14; i++) {
            uint32_t b = ctx.cb[st][i];
            if (!b) continue;
            D11Buf *h = hbuf(b);
            NSUInteger off; __unsafe_unretained id<MTLBuffer> mb = buf_gpu(b, &off);
            const float *g = (const float *)((const uint8_t *)mb.contents + off), *sh = (const float *)h->shadow;
            uint32_t n = h->size / 16; if (n > 16) n = 16;
            fprintf(cap_txt, "    %s cb%d %#x size %u storage %#x usage %u:", st == ST_PS ? "ps" : "vs", i, b, h->size, FG(b, 6), G32(F(b, 0) + 4));
            for (uint32_t r = 0; r < n; r++) fprintf(cap_txt, " [%u] %g %g %g %g%s", r, g[r * 4], g[r * 4 + 1], g[r * 4 + 2], g[r * 4 + 3],
                                                    memcmp(g + r * 4, sh + r * 4, 16) ? "(!=shadow)" : "");
            fprintf(cap_txt, "\n");
        }
        cap_dump_vb_impl(count, start, 0);
    }
    if (cur_query) fprintf(cap_txt, "    query %#x slot-pass %d\n", cur_query_handle, cur_query->nslots);
    if (indexed && count <= 36 && !ps) {   // occlusion-query boxes: their 8 corners and index list
        cap_dump_vb_impl(8, 0, basev);
        if (ctx.ib) {
            NSUInteger off; id<MTLBuffer> mb = buf_gpu(ctx.ib, &off);
            int is16 = ctx.ib_fmt == 57;
            fprintf(cap_txt, "    ib:");
            for (uint32_t k = 0; mb && k < count; k++) {
                NSUInteger at = off + ctx.ib_off + (NSUInteger)(start + k) * (is16 ? 2 : 4);
                if (at + 4 > mb.length) break;
                const uint8_t *q = (const uint8_t *)mb.contents + at;
                fprintf(cap_txt, " %u", is16 ? (unsigned)*(const uint16_t *)q : *(const uint32_t *)q);
            }
            fprintf(cap_txt, "\n");
        }
    }
}
static void cap_dump_vb_impl(uint32_t count, uint32_t start, int32_t basev) {
    {
        for (int s = 0; s < 4; s++) {   // vertex data of small draws (sprites): lets the GPU-side positions be recomputed offline
            uint32_t b = ctx.vb[s], stride = ctx.vb_stride[s];
            if (!b || !stride) continue;
            NSUInteger off; __unsafe_unretained id<MTLBuffer> mb = buf_gpu(b, &off);
            if (!mb) continue;
            fprintf(cap_txt, "    vb%d stride %u:", s, stride);
            for (uint32_t k = 0; k < count; k++) {
                NSUInteger at = off + ctx.vb_off[s] + (NSUInteger)((int64_t)start + basev + k) * stride;
                if (at + stride > mb.length) break;
                const float *f = (const float *)((const uint8_t *)mb.contents + at);
                fprintf(cap_txt, " {");
                for (uint32_t j = 0; j < stride / 4 && j < 24; j++) fprintf(cap_txt, "%s%g", j ? " " : "", f[j]);
                fprintf(cap_txt, "}");
            }
            fprintf(cap_txt, "\n");
        }
    }
}

// ---- pipelines ----------------------------------------------------------------------------------------------------------
// Asynchronous pipeline compilation: draws of scene geometry (indexed, depth buffer bound) whose pipeline is not
// compiled yet are skipped while it compiles on a background queue; everything else (full-screen passes, one-off
// renders such as LUTs) still compiles synchronously, since skipping those could leave a lasting artifact.
// File ~/Library/Logs/ArkhamOrigins/sync-shaders (read at start) turns this off.
static int pipe_async_ok, pipe_pending, async_off = -1;
static uint64_t m_async, m_pending_skips;
static NSMutableSet *pc_pending;
static dispatch_semaphore_t compile_lim;
static dispatch_queue_t compile_q(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("d3d11.compile", DISPATCH_QUEUE_CONCURRENT);
        compile_lim = dispatch_semaphore_create(4);
    });
    return q;
}
static id<MTLRenderPipelineState> pipeline(D11Shader *vs, D11Shader *ps, uint32_t *slots, int *ok) {
    *ok = 0; pipe_pending = 0;
    if (!pc_pending) pc_pending = [NSMutableSet set];
    uint32_t vso = ctx.shader[ST_VS], pso_ = ctx.shader[ST_PS];
    uint32_t extra = ps ? (ps->user_in & ~vs->info.out_regs) : 0;
    uint64_t key = 1469598103934665603ull;
    #define MIX(v) key = (key ^ (uint64_t)(v)) * 1099511628211ull
    MIX(vso); MIX(pso_); MIX(extra);
    vkey(ctx.layout, vs, slots, &key);
    for (int i = 0; i < 8; i++) MIX(pass_cpf[i]);
    MIX(pass_dpf); MIX(pass_spf); MIX(pass_samples);
    const uint32_t *bw = ctx.blend ? (const uint32_t *)(void *)(MEM + F(ctx.blend, 0)) : NULL;
    if (bw) for (int i = 0; i < 66; i++) MIX(bw[i]);
    #undef MIX
    uint64_t k = key;
    id p = (__bridge id)u64_get(&pso_cache, k);
    if (p) { *ok = p != (id)[NSNull null]; return *ok ? p : nil; }
    uint64_t dummy = 0;
    MTLVertexDescriptor *vd = vdesc(ctx.layout, vs, slots, &dummy, 1);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexDescriptor = vd;
    pd.rasterSampleCount = pass_samples;
    for (int i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *a = pd.colorAttachments[i];
        a.pixelFormat = pass_cpf[i];
        if (pass_cpf[i] == MTLPixelFormatInvalid) continue;
        const uint32_t *b = bw ? bw + 2 + 8 * (bw[1] ? i : 0) : NULL;
        if (b && b[0]) {
            a.blendingEnabled = YES;
            a.sourceRGBBlendFactor = bf11(b[1]); a.destinationRGBBlendFactor = bf11(b[2]); a.rgbBlendOperation = bop11(b[3]);
            a.sourceAlphaBlendFactor = bf11(b[4]); a.destinationAlphaBlendFactor = bf11(b[5]); a.alphaBlendOperation = bop11(b[6]);
        }
        uint32_t m = b ? b[7] & 15 : 15;
        a.writeMask = ((m & 1) ? MTLColorWriteMaskRed : 0) | ((m & 2) ? MTLColorWriteMaskGreen : 0) |
                      ((m & 4) ? MTLColorWriteMaskBlue : 0) | ((m & 8) ? MTLColorWriteMaskAlpha : 0);
    }
    pd.alphaToCoverageEnabled = bw && bw[0];
    pd.depthAttachmentPixelFormat = pass_dpf; pd.stencilAttachmentPixelFormat = pass_spf;
    // content key: identical across runs, so pipelines precompiled from the disk cache are found here
    Recipe r; recipe_of(pd, vs->hash, ps ? ps->hash : 0, extra, &r);
    uint64_t ck = recipe_hash(&r);
    pthread_mutex_lock(&pc_lock); p = pc_psos[@(ck)]; int pending = [pc_pending containsObject:@(ck)]; pthread_mutex_unlock(&pc_lock);
    if (p == (id)[NSNull null]) { u64_set(&pso_cache, k, p); return nil; }
    if (p) { pc_hits++; u64_set(&pso_cache, k, p); *ok = 1; return p; }
    if (pending) { pipe_pending = 1; return nil; }
    if (pipe_async_ok) {
        // compile in the background; the draw is skipped until the pipeline exists (no hitch on the game thread)
        pc_misses++; m_async++;
        NSData *vcode = fn_ready(vs, extra) ? nil : blob_copy(vso), *pcode = ps && !fn_ready(ps, 0) ? blob_copy(pso_) : nil;
        pthread_mutex_lock(&pc_lock); [pc_pending addObject:@(ck)]; pthread_mutex_unlock(&pc_lock);
        Recipe rc = r;
        dispatch_async(compile_q(), ^{
            dispatch_semaphore_wait(compile_lim, DISPATCH_TIME_FOREVER);
            @autoreleasepool {
                id<MTLFunction> vf = shader_fn_blob(vso, vs, extra, 0, vcode.bytes, (uint32_t)vcode.length);
                id<MTLFunction> ff = ps ? shader_fn_blob(pso_, ps, 0, 0, pcode.bytes, (uint32_t)pcode.length) : nil;
                id<MTLRenderPipelineState> np = nil;
                if (vf && (!ps || ff)) {
                    pd.vertexFunction = vf; pd.fragmentFunction = ff;
                    NSError *e = nil;
                    np = [mdev newRenderPipelineStateWithDescriptor:pd error:&e];
                    if (!np) { static int w; if (w++ < 32) fprintf(stderr, "[d3d11-metal] pipeline failed: %s\n", e.localizedDescription.UTF8String); }
                }
                pthread_mutex_lock(&pc_lock);
                pc_psos[@(ck)] = np ?: (id)[NSNull null];
                [pc_pending removeObject:@(ck)];
                if (np && pc_out && ![pc_recorded containsObject:@(ck)]) { [pc_recorded addObject:@(ck)]; fwrite(&rc, sizeof rc, 1, pc_out); fflush(pc_out); }
                pthread_mutex_unlock(&pc_lock);
            }
            dispatch_semaphore_signal(compile_lim);
        });
        pipe_pending = 1;
        return nil;
    }
    pc_misses++;
    id<MTLFunction> vf = shader_fn(vso, vs, extra);
    id<MTLFunction> ff = ps ? shader_fn(pso_, ps, 0) : nil;
    if (!vf || (ps && !ff)) { u64_set(&pso_cache, k, [NSNull null]); return nil; }
    pd.vertexFunction = vf; pd.fragmentFunction = ff;
    NSError *e = nil;
    p = [mdev newRenderPipelineStateWithDescriptor:pd error:&e];
    if (!p) {
        static int w; if (w++ < 32) fprintf(stderr, "[d3d11-metal] pipeline failed: %s\n", e.localizedDescription.UTF8String);
        u64_set(&pso_cache, k, [NSNull null]);
        return nil;
    }
    u64_set(&pso_cache, k, p);
    pthread_mutex_lock(&pc_lock);
    pc_psos[@(ck)] = p;
    if (pc_out && ![pc_recorded containsObject:@(ck)]) { [pc_recorded addObject:@(ck)]; fwrite(&r, sizeof r, 1, pc_out); fflush(pc_out); }
    pthread_mutex_unlock(&pc_lock);
    *ok = 1;
    return p;
}

// ---- draws --------------------------------------------------------------------------------------------------------------
static void bind_stage(int st, D11Shader *h, int frag) {
    for (int i = 0; i < 14; i++) if (h->info.cbs >> i & 1) {
        uint32_t b = ctx.cb[st][i];
        if (!b) continue;
        NSUInteger off; __unsafe_unretained id<MTLBuffer> mb = buf_gpu(b, &off);
        ec_buf(frag, mb, off, i);
    }
    if (h->ntex < 0) {      // slots the shader samples, listed once instead of scanning all DX_MAX_SRV per draw
        int n = 0;
        for (int t = 0; t < DX_MAX_SRV; t++) if (h->info.tex_dim[t]) h->texslot[n++] = (uint8_t)t;
        h->ntex = n;
    }
    for (int k = 0; k < h->ntex; k++) {
        int t = h->texslot[k], dim = h->info.tex_dim[t];
        __unsafe_unretained id<MTLTexture> tex = nil;
        uint32_t v = ctx.srv[st][t];
        if (v) { __unsafe_unretained D11View *hv = hview(v); tex = hv->is_buffer ? buffer_srv_tex(hv) : hv->tex; }
        if (!tex) tex = dim == DXR_TEXCUBE ? dummy_tex[2] : dim == DXR_TEX3D ? dummy_tex[3] : (dim == DXR_TEX2DARR || dim == DXR_TEX1DARR) ? dummy_tex[1] :
                        (dim == DXR_TEX2D || dim == DXR_TEX1D) ? dummy_tex[0] : nil;
        if (!tex) continue;
        ec_tex(frag, tex, t);
    }
    for (int s = 0; s < 16; s++) if (h->info.samplers >> s & 1) {
        __unsafe_unretained id<MTLSamplerState> ss = samp_state(ctx.samp[st][s]);
        ec_smp(frag, ss, s);
    }
}
static int prim11(uint32_t t, MTLPrimitiveType *pt) {
    switch (t) {
    case 1: *pt = MTLPrimitiveTypePoint; return 1;
    case 2: *pt = MTLPrimitiveTypeLine; return 1;
    case 3: *pt = MTLPrimitiveTypeLineStrip; return 1;
    case 4: *pt = MTLPrimitiveTypeTriangle; return 1;
    case 5: *pt = MTLPrimitiveTypeTriangleStrip; return 1;
    default: return 0;
    }
}

// ---- tessellation -------------------------------------------------------------------------------------------------------
// D3D11 VS -> HS -> tessellator -> DS -> PS on Metal: the VS (a compute kernel over the draw's vertex range) and the HS (a
// kernel, one thread per patch, writing control points, patch constants and MTLTriangleTessellationFactorsHalf) run in a
// compute encoder in the frame's command buffer (the render pass is closed and reopened with load around it, like a blit);
// the DS is the post-tessellation vertex function of a drawPatches call. Buffer layout: see dxbc2msl.c "tessellation".
static id<MTLBuffer> tring[3]; static uint32_t tring_off;
#define TRING_SIZE (32u << 20)
static uint64_t m_tess_draws, m_tess_patches;
static int tess_flip;   // diagnostic: file Logs/ArkhamOrigins/tess-flip present -> opposite output winding
static id<MTLBuffer> tess_alloc(NSUInteger n, NSUInteger *off) {
    n = (n + 255) & ~(NSUInteger)255;
    if (!n) n = 256;
    if (!tring[ring_i]) tring[ring_i] = [mdev newBufferWithLength:TRING_SIZE options:MTLResourceStorageModePrivate];
    if (tring_off + n <= TRING_SIZE) { *off = tring_off; tring_off += (uint32_t)n; return tring[ring_i]; }
    *off = 0;
    return [mdev newBufferWithLength:n options:MTLResourceStorageModePrivate];
}
static void bind_compute(id<MTLComputeCommandEncoder> e, int st, D11Shader *h) {
    for (int i = 0; i < 14; i++) if (h->info.cbs >> i & 1) {
        uint32_t b = ctx.cb[st][i];
        if (!b) continue;
        NSUInteger off; __unsafe_unretained id<MTLBuffer> mb = buf_gpu(b, &off);
        [e setBuffer:mb offset:off atIndex:i];
    }
    for (int t = 0; t < DX_MAX_SRV; t++) {
        int dim = h->info.tex_dim[t];
        if (!dim) continue;
        __unsafe_unretained id<MTLTexture> tex = nil;
        uint32_t v = ctx.srv[st][t];
        if (v) { __unsafe_unretained D11View *hv = hview(v); tex = hv->is_buffer ? buffer_srv_tex(hv) : hv->tex; }
        if (!tex) tex = dim == DXR_TEXCUBE ? dummy_tex[2] : dim == DXR_TEX3D ? dummy_tex[3] : (dim == DXR_TEX2DARR || dim == DXR_TEX1DARR) ? dummy_tex[1] :
                        (dim == DXR_TEX2D || dim == DXR_TEX1D) ? dummy_tex[0] : nil;
        if (tex) [e setTexture:tex atIndex:t];
    }
    for (int s = 0; s < 16; s++) if (h->info.samplers >> s & 1) [e setSamplerState:samp_state(ctx.samp[st][s]) atIndex:s];
}
static int msb1(uint32_t m) { int n = 0; while (m) { n++; m >>= 1; } return n; }   // highest set bit + 1
static NSMutableDictionary<NSNumber *, id> *tess_vs_cache, *tess_pso_cache;
// VS as a compute kernel: stage-in from the same vertex layout as the normal pipeline; per-vertex buffers are bound at an
// offset so thread 0 is the draw's first referenced vertex. Returns the pipeline and the mask of per-vertex slots.
static id<MTLComputePipelineState> tess_vs_pipeline(D11Shader *vs, uint32_t *slots, uint32_t *pervertex) {
    uint64_t key = 1469598103934665603ull;
    key = (key ^ ctx.shader[ST_VS]) * 1099511628211ull;
    vdesc(ctx.layout, vs, slots, &key, 0);
    if (!tess_vs_cache) tess_vs_cache = [NSMutableDictionary dictionary];
    uint64_t dummy = 0;
    MTLVertexDescriptor *vd = vdesc(ctx.layout, vs, slots, &dummy, 1);
    *pervertex = 0;
    for (int s = 0; s < VB_MAX; s++) if ((*slots >> s & 1) && vd.layouts[VB_BASE + s].stepFunction == MTLVertexStepFunctionPerVertex) *pervertex |= 1u << s;
    id p = tess_vs_cache[@(key)];
    if (p) return p == (id)[NSNull null] ? nil : p;
    for (int s = 0; s < VB_MAX; s++) if ((*slots >> s & 1) && vd.layouts[VB_BASE + s].stepFunction == MTLVertexStepFunctionPerInstance) {
        // instanced input: only instance 0 is used (instanced tessellated draws are rejected), so read it as constant
        vd.layouts[VB_BASE + s].stepFunction = MTLVertexStepFunctionConstant; vd.layouts[VB_BASE + s].stepRate = 0;
    }
    id<MTLFunction> fn = shader_fn_mode(ctx.shader[ST_VS], vs, 0, DX_MODE_VS_KERNEL);
    if (!fn) { tess_vs_cache[@(key)] = [NSNull null]; return nil; }
    MTLStageInputOutputDescriptor *sd = [MTLStageInputOutputDescriptor stageInputOutputDescriptor];
    for (int i = 0; i < 31; i++) {
        MTLVertexAttributeDescriptor *a = vd.attributes[i];
        if (a.format == MTLVertexFormatInvalid) continue;
        sd.attributes[i].format = (MTLAttributeFormat)a.format; sd.attributes[i].offset = a.offset; sd.attributes[i].bufferIndex = a.bufferIndex;
    }
    for (int b = 0; b < 31; b++) {
        MTLVertexBufferLayoutDescriptor *l = vd.layouts[b];
        if (!l.stride) continue;
        sd.layouts[b].stride = l.stride;
        if (l.stepFunction == MTLVertexStepFunctionPerVertex) sd.layouts[b].stepFunction = MTLStepFunctionThreadPositionInGridX;
        else { sd.layouts[b].stepFunction = MTLStepFunctionConstant; sd.layouts[b].stepRate = 0; }
    }
    MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new];
    cd.computeFunction = fn; cd.stageInputDescriptor = sd;
    NSError *e = nil;
    p = [mdev newComputePipelineStateWithDescriptor:cd options:0 reflection:nil error:&e];
    if (!p) fprintf(stderr, "[d3d11-metal] tessellation VS kernel failed: %s\n", e.localizedDescription.UTF8String);
    tess_vs_cache[@(key)] = p ?: [NSNull null];
    return p;
}
static id<MTLComputePipelineState> tess_hs_pipeline(D11Shader *hs) {
    if (hs->kpso) return hs->kpso == (id)[NSNull null] ? nil : hs->kpso;
    id<MTLFunction> fn = shader_fn(ctx.shader[ST_HS], hs, 0);
    NSError *e = nil;
    id p = fn ? [mdev newComputePipelineStateWithFunction:fn error:&e] : nil;
    if (fn && !p) fprintf(stderr, "[d3d11-metal] hull shader kernel failed: %s\n", e.localizedDescription.UTF8String);
    hs->kpso = p ?: [NSNull null];
    return p;
}
static id<MTLRenderPipelineState> tess_render_pipeline(D11Shader *hs, D11Shader *ds, D11Shader *ps) {
    uint32_t dso = ctx.shader[ST_DS], pso_ = ctx.shader[ST_PS];
    uint32_t extra = ps ? (ps->user_in & ~ds->info.out_regs) : 0;
    uint64_t key = 1469598103934665603ull;
    #define MIX(v) key = (key ^ (uint64_t)(v)) * 1099511628211ull
    MIX(dso); MIX(pso_); MIX(extra); MIX(hs->info.tess_partition); MIX(hs->info.tess_prim); MIX(tess_flip);
    for (int i = 0; i < 8; i++) MIX(pass_cpf[i]);
    MIX(pass_dpf); MIX(pass_spf); MIX(pass_samples);
    const uint32_t *bw = ctx.blend ? (const uint32_t *)(void *)(MEM + F(ctx.blend, 0)) : NULL;
    if (bw) for (int i = 0; i < 66; i++) MIX(bw[i]);
    #undef MIX
    if (!tess_pso_cache) tess_pso_cache = [NSMutableDictionary dictionary];
    id p = tess_pso_cache[@(key)];
    if (p) return p == (id)[NSNull null] ? nil : p;
    id<MTLFunction> vf = shader_fn(dso, ds, extra), ff = ps ? shader_fn(pso_, ps, 0) : nil;
    if (!vf || (ps && !ff)) { tess_pso_cache[@(key)] = [NSNull null]; return nil; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vf; pd.fragmentFunction = ff;
    pd.rasterSampleCount = pass_samples;
    for (int i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *a = pd.colorAttachments[i];
        a.pixelFormat = pass_cpf[i];
        if (pass_cpf[i] == MTLPixelFormatInvalid) continue;
        const uint32_t *b = bw ? bw + 2 + 8 * (bw[1] ? i : 0) : NULL;
        if (b && b[0]) {
            a.blendingEnabled = YES;
            a.sourceRGBBlendFactor = bf11(b[1]); a.destinationRGBBlendFactor = bf11(b[2]); a.rgbBlendOperation = bop11(b[3]);
            a.sourceAlphaBlendFactor = bf11(b[4]); a.destinationAlphaBlendFactor = bf11(b[5]); a.alphaBlendOperation = bop11(b[6]);
        }
        uint32_t m = b ? b[7] & 15 : 15;
        a.writeMask = ((m & 1) ? MTLColorWriteMaskRed : 0) | ((m & 2) ? MTLColorWriteMaskGreen : 0) |
                      ((m & 4) ? MTLColorWriteMaskBlue : 0) | ((m & 8) ? MTLColorWriteMaskAlpha : 0);
    }
    pd.alphaToCoverageEnabled = bw && bw[0];
    pd.depthAttachmentPixelFormat = pass_dpf; pd.stencilAttachmentPixelFormat = pass_spf;
    int part = hs->info.tess_partition;
    pd.tessellationPartitionMode = part == 1 ? MTLTessellationPartitionModeInteger : part == 2 ? MTLTessellationPartitionModePow2 :
                                   part == 4 ? MTLTessellationPartitionModeFractionalEven : MTLTessellationPartitionModeFractionalOdd;
    // D3D output primitive 3 = triangle_cw, 4 = triangle_ccw
    // Metal's tessellator, fed D3D's domain coordinates (bary.x weights control point 0), emits triangles of the opposite facing
    // to the declared order (verified offscreen: CW output of a CW patch comes out back-facing). So D3D triangle_cw -> Metal CCW.
    pd.tessellationOutputWindingOrder = (hs->info.tess_prim == 4) != tess_flip ? MTLWindingClockwise : MTLWindingCounterClockwise;
    pd.tessellationFactorFormat = MTLTessellationFactorFormatHalf;
    pd.tessellationFactorStepFunction = MTLTessellationFactorStepFunctionPerPatch;
    pd.tessellationControlPointIndexType = MTLTessellationControlPointIndexTypeNone;
    pd.tessellationFactorScaleEnabled = NO;
    pd.maxTessellationFactor = 64;
    NSError *e = nil;
    p = [mdev newRenderPipelineStateWithDescriptor:pd error:&e];
    if (!p) { pd.maxTessellationFactor = 63; p = [mdev newRenderPipelineStateWithDescriptor:pd error:&e]; }   // odd partitioning may need an odd max
    if (!p) { static int w; if (w++ < 16) fprintf(stderr, "[d3d11-metal] tessellation pipeline failed: %s\n", e.localizedDescription.UTF8String); }
    tess_pso_cache[@(key)] = p ?: [NSNull null];
    return p;
}
typedef struct { id<MTLBuffer> cp, pc, tf; NSUInteger cp_off, pc_off, tf_off; uint32_t npatch, ocs, pcs, ncp_out; } TessOut;
// encodes the VS and HS kernels for this draw (closing the render pass); returns 0 when the draw cannot be tessellated
static int tess_prepare(D11Shader *vs, D11Shader *hs, D11Shader *ds, int indexed, uint32_t count, uint32_t inst, uint32_t start, int32_t basev, TessOut *to) {
    static int warned;
    (void)ds;
    uint32_t ncp = ctx.topology - 32;
    if (inst != 1 || ncp != (uint32_t)(hs->info.in_cp ? hs->info.in_cp : 3) || hs->info.tess_domain != 2) {
        if (warned++ < 8) fprintf(stderr, "[d3d11-metal] tessellated draw not supported (instances %u, %u control points, HS expects %d, domain %d)\n",
                                  inst, ncp, hs->info.in_cp, hs->info.tess_domain);
        return 0;
    }
    uint32_t npatch = count / ncp;
    if (!npatch) return 0;
    // vertex range the patches reference
    uint32_t vmin = start, vcount = npatch * ncp, isz = ctx.ib_fmt == 42 ? 4 : 2;
    if (indexed) {
        D11Buf *ib = hbuf(ctx.ib);
        uint64_t first = (uint64_t)ctx.ib_off + (uint64_t)start * isz;
        if (!ib || !ib->shadow || first + (uint64_t)npatch * ncp * isz > ib->size) return 0;
        uint32_t lo = 0xFFFFFFFFu, hi = 0;
        const uint8_t *p = ib->shadow + first;
        for (uint32_t i = 0; i < npatch * ncp; i++) {
            uint32_t v = isz == 4 ? ((const uint32_t *)(const void *)p)[i] : ((const uint16_t *)(const void *)p)[i];
            if (v < lo) lo = v;
            if (v > hi) hi = v;
        }
        vmin = lo; vcount = hi - lo + 1;
    }
    if (vcount > (1u << 20)) return 0;
    int64_t vfirst = (int64_t)vmin + (indexed ? basev : 0);
    if (vfirst < 0) return 0;
    uint32_t slots = 0, pervertex = 0;
    id<MTLComputePipelineState> vk = tess_vs_pipeline(vs, &slots, &pervertex), hk = tess_hs_pipeline(hs);
    if (!vk || !hk) return 0;
    uint32_t ins = (uint32_t)msb1(vs->info.out_regs); if (!ins) ins = 1;
    uint32_t ncp_out = hs->info.out_cp ? (uint32_t)hs->info.out_cp : ncp;
    uint32_t ocs = (uint32_t)msb1(hs->info.cp_out_regs); if (!ocs) ocs = ins;
    uint32_t pcs = (uint32_t)msb1(hs->info.pc_out_regs); if (!pcs) pcs = 1;
    id<MTLBuffer> vbs[VB_MAX]; NSUInteger vboff[VB_MAX];
    for (int s = 0; s < VB_MAX; s++) if (slots >> s & 1) {
        if (!ctx.vb[s]) { vbs[s] = zero_vb; vboff[s] = 0; continue; }
        NSUInteger off; vbs[s] = buf_gpu(ctx.vb[s], &off);
        NSUInteger extra = (pervertex >> s & 1) ? (NSUInteger)vfirst * ctx.vb_stride[s] : 0;
        vboff[s] = off + ctx.vb_off[s] + extra;
        if (vboff[s] >= vbs[s].length) return 0;
    }
    id<MTLBuffer> ibuf = zero_vb; NSUInteger ib_al = 0;
    uint32_t hp[8] = {npatch, ins, ocs, pcs, indexed ? 0 : start, vmin, isz == 4, (uint32_t)indexed};
    if (indexed) {
        NSUInteger off; ibuf = buf_gpu(ctx.ib, &off);
        NSUInteger byte = off + ctx.ib_off + (NSUInteger)start * isz;
        ib_al = byte & ~(NSUInteger)3;
        hp[4] = (uint32_t)((byte - ib_al) / isz);
    }
    NSUInteger vo; id<MTLBuffer> vbuf = tess_alloc((NSUInteger)vcount * ins * 16, &vo);
    to->cp = tess_alloc((NSUInteger)npatch * ncp_out * ocs * 16, &to->cp_off);
    to->pc = tess_alloc((NSUInteger)npatch * pcs * 16, &to->pc_off);
    to->tf = tess_alloc((NSUInteger)npatch * 8, &to->tf_off);
    to->npatch = npatch; to->ocs = ocs; to->pcs = pcs; to->ncp_out = ncp_out;
    end_all(); ensure_cmd11();
    id<MTLComputeCommandEncoder> e;
    int tsi = ts_slot();
    if (tsi >= 0) {
        MTLComputePassDescriptor *cd = [MTLComputePassDescriptor computePassDescriptor];
        cd.sampleBufferAttachments[0].sampleBuffer = ts_sb;
        cd.sampleBufferAttachments[0].startOfEncoderSampleIndex = 2 * tsi; cd.sampleBufferAttachments[0].endOfEncoderSampleIndex = 2 * tsi + 1;
        snprintf(ts_info[tsi].desc, sizeof ts_info[tsi].desc, "tessellation compute (VS+HS), %u patches", npatch);
        ts_info[tsi].compute = 1;
        e = [mcmd computeCommandEncoderWithDescriptor:cd];
        ts_cur = -1;      // draws after this belong to the reopened render pass
    } else e = [mcmd computeCommandEncoder];
    if (cap_on) e.label = [NSString stringWithFormat:@"frame %llu tessellation %u patches", (unsigned long long)mframe, npatch];
    // VS kernel over [vfirst, vfirst + vcount)
    [e setComputePipelineState:vk];
    bind_compute(e, ST_VS, vs);
    for (int s = 0; s < VB_MAX; s++) if (slots >> s & 1) [e setBuffer:vbs[s] offset:vboff[s] atIndex:VB_BASE + s];
    [e setBuffer:zero_vb offset:0 atIndex:ZERO_VB];
    uint32_t vp[4] = {vcount, ins, (uint32_t)vfirst, 0};
    [e setBytes:vp length:16 atIndex:14];
    [e setBuffer:vbuf offset:vo atIndex:15];
    [e setStageInRegion:MTLRegionMake1D(0, vcount)];
    NSUInteger tw = MIN((NSUInteger)64, vk.maxTotalThreadsPerThreadgroup);
    [e dispatchThreads:MTLSizeMake(vcount, 1, 1) threadsPerThreadgroup:MTLSizeMake(tw, 1, 1)];
    [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
    // HS kernel, one thread per patch
    [e setComputePipelineState:hk];
    bind_compute(e, ST_HS, hs);
    [e setBuffer:ibuf offset:ib_al atIndex:19];
    [e setBytes:hp length:32 atIndex:14];
    [e setBuffer:vbuf offset:vo atIndex:15];
    [e setBuffer:to->cp offset:to->cp_off atIndex:16];
    [e setBuffer:to->pc offset:to->pc_off atIndex:17];
    [e setBuffer:to->tf offset:to->tf_off atIndex:18];
    tw = MIN((NSUInteger)64, hk.maxTotalThreadsPerThreadgroup);
    [e dispatchThreads:MTLSizeMake(npatch, 1, 1) threadsPerThreadgroup:MTLSizeMake(tw, 1, 1)];
    [e endEncoding];
    if (cap_on && cap_tess) {      // keep what the hull shader produced for tess.txt
        NSUInteger fl = (NSUInteger)npatch * 8, pl = (NSUInteger)npatch * pcs * 16;
        id<MTLBuffer> fcopy = [mdev newBufferWithLength:fl options:MTLResourceStorageModeShared];
        id<MTLBuffer> pcopy = [mdev newBufferWithLength:pl options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> b = blit_enc();
        [b copyFromBuffer:to->tf sourceOffset:to->tf_off toBuffer:fcopy destinationOffset:0 size:fl];
        [b copyFromBuffer:to->pc sourceOffset:to->pc_off toBuffer:pcopy destinationOffset:0 size:pl];
        end_blit();
        [cap_tess addObject:@[fcopy, pcopy, @(npatch), @(pcs)]];
    }
    m_tess_draws++; m_tess_patches += npatch;
    return 1;
}
static void mdraw_body(int indexed, uint32_t count, uint32_t inst, uint32_t start, int32_t basev, uint32_t start_inst) {
    MTLPrimitiveType pt = MTLPrimitiveTypeTriangle;
    __unsafe_unretained D11Shader *vs = hshader(ctx.shader[ST_VS]), *ps = hshader(ctx.shader[ST_PS]);
    int tess = ctx.shader[ST_HS] || ctx.shader[ST_DS];
    __unsafe_unretained D11Shader *hs = tess && ctx.shader[ST_HS] ? hshader(ctx.shader[ST_HS]) : nil, *ds = tess && ctx.shader[ST_DS] ? hshader(ctx.shader[ST_DS]) : nil;
    if (!mdev || !count || !inst || ctx.shader[ST_GS] ||
        (tess ? (!hs || !ds || !hs->ok || !ds->ok || ctx.topology < 33 || ctx.topology > 64) : !prim11(ctx.topology, &pt)) ||
        !vs || !vs->ok || (ps && !ps->ok) || (indexed && !ctx.ib)) { skip(SK_STATE); return; }
    flush_clears_for_srvs();
    if (!ensure_pass()) { skip(SK_PASS); return; }
    uint32_t slots = 0; int ok = 0;
    TessOut to;
    id<MTLRenderPipelineState> p;
    if (tess) {
        // the VS/HS kernels run in a compute encoder between two halves of the render pass (pass reopened with load)
        p = tess_render_pipeline(hs, ds, ps);
        ok = p && tess_prepare(vs, hs, ds, indexed, count, inst, start, basev, &to);
        if (ok && !ensure_pass()) { skip(SK_PASS); return; }
    } else {
        if (async_off < 0) {
            const char *home = getenv("HOME"); char fp[1024];
            snprintf(fp, sizeof fp, "%s/Library/Logs/ArkhamOrigins/sync-shaders", home ? home : "/tmp");
            async_off = !access(fp, F_OK);
            fprintf(stderr, "[d3d11-metal] background shader compilation %s\n", async_off ? "OFF (sync-shaders file)" : "on");
        }
        pipe_async_ok = !async_off && indexed && pass_dpf != MTLPixelFormatInvalid && !cap_on;
        p = pipeline(vs, ps, &slots, &ok);
    }
    if (!ok) { if (pipe_pending) { m_pending_skips++; m_draws_skipped++; } else skip(SK_PIPE); return; }
    EC_OBJ(pso, p, [menc setRenderPipelineState:p]);
    // rasterizer
    const uint32_t *rw = ctx.rast ? (const uint32_t *)(void *)(MEM + F(ctx.rast, 0)) : NULL;
    uint32_t cull = rw ? rw[1] : 3, ccw = rw ? rw[2] : 0, clip = rw ? rw[6] : 1, scis = rw ? rw[7] : 0;
    MTLCullMode cm = cull == 2 ? MTLCullModeFront : cull == 3 ? MTLCullModeBack : MTLCullModeNone;
    MTLWinding wm = ccw ? MTLWindingCounterClockwise : MTLWindingClockwise;
    MTLTriangleFillMode fm = rw && rw[0] == 2 ? MTLTriangleFillModeLines : MTLTriangleFillModeFill;
    MTLDepthClipMode dcm = clip ? MTLDepthClipModeClip : MTLDepthClipModeClamp;
    EC_INT(cull, cm, [menc setCullMode:cm]);
    EC_INT(wind, wm, [menc setFrontFacingWinding:wm]);
    EC_INT(fill, fm, [menc setTriangleFillMode:fm]);
    EC_INT(clip, dcm, [menc setDepthClipMode:dcm]);
    if (rw && (rw[3] || rw[5])) {
        float clampv, slope; memcpy(&clampv, rw + 4, 4); memcpy(&slope, rw + 5, 4);
        // D24 units are 2^-24; a float depth buffer's unit is 2^(exponent(z) - 23), which is the same 2^-24 for z in [0.5, 1)
        // where nearly all scene depth lies, so the value carries over unscaled
        float units = (float)(int32_t)rw[3];
        float bias[3] = {units, slope, clampv};
        EC_MEM(have_bias, bias, bias, [menc setDepthBias:units slopeScale:slope clamp:clampv]);
    } else { float bias[3] = {0, 0, 0}; EC_MEM(have_bias, bias, bias, [menc setDepthBias:0 slopeScale:0 clamp:0]); }
    // depth/stencil
    __unsafe_unretained id<MTLDepthStencilState> ds_ = pass_dpf != MTLPixelFormatInvalid ? dss_state(ctx.dss) : dss_off;
    EC_OBJ(dss, ds_, [menc setDepthStencilState:ds_]);
    EC_INT(sref, ctx.stencil_ref & 0xFF, [menc setStencilReferenceValue:ctx.stencil_ref & 0xFF]);
    float bc_[4] = {ctx.blend_factor[0], ctx.blend_factor[1], ctx.blend_factor[2], ctx.blend_factor[3]};
    EC_MEM(have_bc, bc, bc_, [menc setBlendColorRed:bc_[0] green:bc_[1] blue:bc_[2] alpha:bc_[3]]);
    // viewport / scissor
    MTLViewport vp = {0, 0, pass_w, pass_h, 0, 1};
    if (ctx.nviewports) { const float *v = ctx.viewport[0]; vp = (MTLViewport){v[0], v[1], v[2], v[3], v[4], v[5]}; }
    EC_MEM(have_vp, vp, vp, [menc setViewport:vp]);
    MTLScissorRect sr = {0, 0, pass_w, pass_h};
    if (scis && ctx.nscissors) {
        int32_t l = ctx.scissor[0][0], t = ctx.scissor[0][1], r = ctx.scissor[0][2], b = ctx.scissor[0][3];
        if (l < 0) l = 0;
        if (t < 0) t = 0;
        if (r > (int32_t)pass_w) r = (int32_t)pass_w;
        if (b > (int32_t)pass_h) b = (int32_t)pass_h;
        if (r <= l || b <= t) { skip(SK_SCISSOR); return; }
        sr = (MTLScissorRect){(NSUInteger)l, (NSUInteger)t, (NSUInteger)(r - l), (NSUInteger)(b - t)};
    }
    EC_MEM(have_sr, sr, sr, [menc setScissorRect:sr]);
    // vertex buffers
    for (int s = 0; s < VB_MAX; s++) if (slots >> s & 1) {
        if (!ctx.vb[s]) { ec_buf(0, zero_vb, 0, VB_BASE + s); continue; }
        NSUInteger off; __unsafe_unretained id<MTLBuffer> b = buf_gpu(ctx.vb[s], &off);
        ec_buf(0, b, off + ctx.vb_off[s], VB_BASE + s);
    }
    ec_buf(0, zero_vb, 0, ZERO_VB);
    if (tess) {
        bind_stage(ST_DS, ds, 0);
        uint32_t dp[4] = {0, 0, to.ocs, to.pcs};
        [menc setVertexBytes:dp length:16 atIndex:14]; ec_forget_vbuf(14);
        ec_buf(0, to.cp, to.cp_off, 16);
        ec_buf(0, to.pc, to.pc_off, 17);
        [menc setTessellationFactorBuffer:to.tf offset:to.tf_off instanceStride:0];
    } else bind_stage(ST_VS, vs, 0);
    if (ps) bind_stage(ST_PS, ps, 1);
    pthread_mutex_lock(&shader_lock);
    shaders[FG(ctx.shader[ST_VS], 0)].used_frame = mframe;
    if (ctx.shader[ST_PS]) shaders[FG(ctx.shader[ST_PS], 0)].used_frame = mframe;
    pthread_mutex_unlock(&shader_lock);
    if (tess) {
        [menc drawPatches:to.ncp_out patchStart:0 patchCount:to.npatch patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    } else if (indexed) {
        uint32_t isz = ctx.ib_fmt == 42 ? 4 : 2;
        NSUInteger off; __unsafe_unretained id<MTLBuffer> ib = buf_gpu(ctx.ib, &off);
        [menc drawIndexedPrimitives:pt indexCount:count indexType:isz == 4 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16 indexBuffer:ib
                  indexBufferOffset:off + ctx.ib_off + (NSUInteger)start * isz instanceCount:inst baseVertex:basev baseInstance:start_inst];
    } else {
        [menc drawPrimitives:pt vertexStart:start vertexCount:count instanceCount:inst baseInstance:start_inst];
    }
    m_draws_done++;
    if (cap_on) cap_draw(indexed, count, inst, start, basev, vp, cull);
    if (m_draws_done == 1) fprintf(stderr, "[d3d11-metal] first draw rendered (%ux%u target, %u samples)\n", pass_w, pass_h, pass_samples);
}
static uint64_t m_draw_ns, m_drawable_ns;
static void mdraw(int indexed, uint32_t count, uint32_t inst, uint32_t start, int32_t basev, uint32_t start_inst) {
    MLOCK
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    @autoreleasepool { mdraw_body(indexed, count, inst, start, basev, start_inst); }
    if (ts_state == 2 && ts_cur >= 0 && menc) { TsInfo *ti = &ts_info[ts_cur]; if (!ti->draws++) { ti->vs = ctx.shader[ST_VS]; ti->ps = ctx.shader[ST_PS]; } }
    m_draw_ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
    MUNLOCK
}

// ---- copies -------------------------------------------------------------------------------------------------------------
static int is_tex(uint32_t o) { uint32_t k = OBJ_KIND(o); return k == K_TEX1D || k == K_TEX2D || k == K_TEX3D; }
// GPU texture -> CPU storage of a staging texture (synchronous)
static void readback(D11Tex *src, uint32_t ssub, uint32_t dst, uint32_t dsub) {
    if (!src->tex || src->depth || src->d.samples > 1) return;
    TexDesc dd = tex_desc(dst);
    uint32_t lv = ssub % src->d.mips, slice = ssub / src->d.mips;
    uint32_t w = mip_dim(src->d.w, lv), h = mip_dim(src->d.h, lv), dep = mip_dim(src->d.d, lv);
    uint32_t row, rows; sub_layout(src->d.fmt, w, h, &row, &rows);
    id<MTLBuffer> tmp = [mdev newBufferWithLength:(NSUInteger)row * rows * dep options:MTLResourceStorageModeShared];
    [blit_enc() copyFromTexture:src->tex sourceSlice:slice sourceLevel:lv sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, dep)
                       toBuffer:tmp destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * rows];
    submit(1);
    uint32_t rp, dp, off = sub_offset(&dd, dsub, &rp, &dp);
    if (FG(dst, 12)) for (uint32_t z = 0; z < dep; z++) for (uint32_t r = 0; r < rows; r++)
        memcpy(MEM + FG(dst, 12) + off + z * dp + r * rp, (uint8_t *)tmp.contents + (z * rows + r) * row, row < rp ? row : rp);
}
// copy out of a STAGING texture: its data lives only in guest CPU storage (Map/Unmap never reach the GPU copy)
static void copy_from_staging(uint32_t dst, uint32_t dsub, uint32_t x, uint32_t y, uint32_t z, uint32_t src, uint32_t ssub, uint32_t box) {
    TexDesc sd = tex_desc(src), dd = tex_desc(dst);
    uint32_t slv = ssub % sd.mips;
    uint32_t l = box ? G32(box) : 0, t = box ? G32(box + 4) : 0, f = box ? G32(box + 8) : 0;
    uint32_t r = box ? G32(box + 12) : mip_dim(sd.w, slv), b = box ? G32(box + 16) : mip_dim(sd.h, slv), bk = box ? G32(box + 20) : mip_dim(sd.d, slv);
    if (r > mip_dim(sd.w, slv)) r = mip_dim(sd.w, slv);
    if (b > mip_dim(sd.h, slv)) b = mip_dim(sd.h, slv);
    if (r <= l || b <= t || bk <= f) return;
    uint32_t bpp; int blk; fmt_info(sd.fmt, &bpp, &blk);
    uint32_t rp, dp, off = sub_offset(&sd, ssub, &rp, &dp);
    off += f * dp + (blk ? (t / 4) * rp + (l / 4) * bpp : t * rp + l * bpp);
    const uint8_t *sp = MEM + FG(src, 12) + off;
    if (dd.usage == 3 && FG(dst, 12)) {          // staging -> staging: plain CPU copy
        uint32_t drp, ddp, doff = sub_offset(&dd, dsub, &drp, &ddp);
        doff += z * ddp + (blk ? (y / 4) * drp + (x / 4) * bpp : y * drp + x * bpp);
        uint32_t row = blk ? ((r - l + 3) / 4) * bpp : (r - l) * bpp, rows = blk ? (b - t + 3) / 4 : b - t;
        for (uint32_t k = 0; k < bk - f; k++) for (uint32_t i = 0; i < rows; i++)
            memcpy(MEM + FG(dst, 12) + doff + k * ddp + i * drp, sp + k * dp + i * rp, row);
        return;
    }
    D11Tex *d = htex(dst);
    tex_upload(d, dsub, x, y, z, r - l, b - t, bk - f, sp, rp, dp);
}
static void mcopy_resource(uint32_t dst, uint32_t src) {
    MLOCK
    if (!mdev) goto out;
    if (OBJ_KIND(dst) == K_BUFFER && OBJ_KIND(src) == K_BUFFER) {
        D11Buf *d = hbuf(dst), *s = hbuf(src);
        memcpy(d->shadow, s->shadow, d->size < s->size ? d->size : s->size); d->dirty = 1; d->version++;
    } else if (is_tex(dst) && is_tex(src)) {
        TexDesc sd0 = tex_desc(src);
        if (sd0.usage == 3 && FG(src, 12)) { for (uint32_t i = 0; i < sd0.mips * sd0.array; i++) copy_from_staging(dst, i, 0, 0, 0, src, i, 0); goto out; }
        D11Tex *s = htex(src);
        TexDesc dd = tex_desc(dst);
        if (dd.usage == 3) { for (uint32_t i = 0; i < s->d.mips * s->d.array; i++) readback(s, i, dst, i); goto out; }
        D11Tex *d = htex(dst);
        if (s->tex && d->tex && s->tex.pixelFormat == d->tex.pixelFormat && s->d.w == d->d.w && s->d.h == d->d.h && s->tex.sampleCount == d->tex.sampleCount)
            [blit_enc() copyFromTexture:s->tex toTexture:d->tex];
        else { static int w; if (w++ < 8) fprintf(stderr, "[d3d11-metal] CopyResource between incompatible textures (fmt %u->%u)\n", s->d.fmt, d->d.fmt); }
    }
out:
    MUNLOCK
}
static void mcopy_region(uint32_t dst, uint32_t dsub, uint32_t x, uint32_t y, uint32_t z, uint32_t src, uint32_t ssub, uint32_t box) {
    MLOCK
    if (!mdev) goto out;
    if (OBJ_KIND(dst) == K_BUFFER && OBJ_KIND(src) == K_BUFFER) {
        D11Buf *d = hbuf(dst), *s = hbuf(src);
        uint32_t lo = box ? G32(box) : 0, hi = box ? G32(box + 12) : s->size;
        if (hi > s->size) hi = s->size;
        if (hi > lo && x + (hi - lo) <= d->size) { memmove(d->shadow + x, s->shadow + lo, hi - lo); d->dirty = 1; d->version++; }
    } else if (is_tex(dst) && is_tex(src)) {
        if (tex_desc(src).usage == 3 && FG(src, 12)) { copy_from_staging(dst, dsub, x, y, z, src, ssub, box); goto out; }
        D11Tex *s = htex(src);
        TexDesc dd = tex_desc(dst);
        if (dd.usage == 3 && !box && !x && !y && !z) { readback(s, ssub, dst, dsub); goto out; }
        D11Tex *d = htex(dst);
        if (!s->tex || !d->tex || s->tex.sampleCount != d->tex.sampleCount) goto out;
        uint32_t slv = ssub % s->d.mips, dlv = dsub % d->d.mips;
        uint32_t l = box ? G32(box) : 0, t = box ? G32(box + 4) : 0, f = box ? G32(box + 8) : 0;
        uint32_t r = box ? G32(box + 12) : mip_dim(s->d.w, slv), b = box ? G32(box + 16) : mip_dim(s->d.h, slv), bk = box ? G32(box + 20) : mip_dim(s->d.d, slv);
        if (r > mip_dim(s->d.w, slv)) r = mip_dim(s->d.w, slv);
        if (b > mip_dim(s->d.h, slv)) b = mip_dim(s->d.h, slv);
        if (r <= l || b <= t || bk <= f) goto out;
        uint32_t w = r - l, h = b - t;
        if (x + w > mip_dim(d->d.w, dlv)) w = mip_dim(d->d.w, dlv) - x;
        if (y + h > mip_dim(d->d.h, dlv)) h = mip_dim(d->d.h, dlv) - y;
        if (!w || !h || s->tex.pixelFormat != d->tex.pixelFormat) {
            static int warned; if (warned++ < 8) fprintf(stderr, "[d3d11-metal] CopySubresourceRegion skipped (fmt %u->%u)\n", s->d.fmt, d->d.fmt);
            goto out;
        }
        [blit_enc() copyFromTexture:s->tex sourceSlice:ssub / s->d.mips sourceLevel:slv sourceOrigin:MTLOriginMake(l, t, f) sourceSize:MTLSizeMake(w, h, bk - f)
                          toTexture:d->tex destinationSlice:dsub / d->d.mips destinationLevel:dlv destinationOrigin:MTLOriginMake(x, y, z)];
    }
out:
    MUNLOCK
}
static void mupdate_tex(uint32_t t, uint32_t sub, uint32_t box, uint32_t src, uint32_t pitch, uint32_t dpitch) {
    MLOCK
    if (mdev) {
        D11Tex *h = htex(t);
        uint32_t lv = sub % h->d.mips;
        uint32_t l = box ? G32(box) : 0, tp = box ? G32(box + 4) : 0, f = box ? G32(box + 8) : 0;
        uint32_t r = box ? G32(box + 12) : mip_dim(h->d.w, lv), b = box ? G32(box + 16) : mip_dim(h->d.h, lv), bk = box ? G32(box + 20) : mip_dim(h->d.d, lv);
        if (r > l && b > tp && bk > f) tex_upload(h, sub, l, tp, f, r - l, b - tp, bk - f, MEM + src, pitch, dpitch);
    }
    MUNLOCK
}
static void mgenerate_mips(uint32_t srv) {
    MLOCK
    if (mdev && srv) { D11View *v = hview(srv); D11Tex *t = hget(v->res); if (t && t->tex && t->tex.mipmapLevelCount > 1) [blit_enc() generateMipmapsForTexture:t->tex]; }
    MUNLOCK
}
static void mrelease(uint32_t o) {
    MLOCK
    for (int i = npend - 1; i >= 0; i--) if (pend[i].res == o) pend_drop(i);   // handle may be reused by a new object
    htab_del(o);
    MUNLOCK
}

// ---- init / present -----------------------------------------------------------------------------------------------------
static id<MTLRenderPipelineState> present_pso;
static id<MTLSamplerState> present_samp;
static void minit(void) {
    MLOCK
    if (mdev) { MUNLOCK return; }
    mtrace = getenv("ORIGINS_D3D11_TRACE") != NULL;
    mdev = MTLCreateSystemDefaultDevice();
    mqueue = [mdev newCommandQueue];
    mcopts = [MTLCompileOptions new];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    mcopts.fastMathEnabled = NO;
#pragma clang diagnostic pop
    pc_init(); pc_precompile();
    for (int i = 0; i < 3; i++) mring[i] = [mdev newBufferWithLength:MRING_SIZE options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
    zero_vb = [mdev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    MTLTextureType tts[4] = {MTLTextureType2D, MTLTextureType2DArray, MTLTextureTypeCube, MTLTextureType3D};
    for (int i = 0; i < 4; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = tts[i]; td.pixelFormat = MTLPixelFormatRGBA8Unorm; td.width = td.height = 1; td.depth = 1;
        td.arrayLength = 1; td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
        dummy_tex[i] = [mdev newTextureWithDescriptor:td];
        uint32_t px = 0;
        for (int s = 0; s < (i == 2 ? 6 : 1); s++)
            [dummy_tex[i] replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:s withBytes:&px bytesPerRow:4 bytesPerImage:4];
    }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; sd.mipFilter = MTLSamplerMipFilterLinear;
    default_samp = [mdev newSamplerStateWithDescriptor:sd];
    present_samp = default_samp;
    dss_off = [mdev newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    minflight = dispatch_semaphore_create(3);
    fprintf(stderr, "[d3d11-metal] %s\n", mdev.name.UTF8String);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        static const char *const pn[] = {"idle", "ending encoders", "waiting for drawable", "drawable acquired", "submitting", "waiting for GPU (in-flight frames)"};
        uint64_t last_frame = 0, stuck_reported = 0;
        for (;;) {
            sleep(2);
            uint64_t f = mframe, now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (f != last_frame) { last_frame = f; stuck_reported = 0; continue; }
            if (f && !stuck_reported && now - m_phase_ns > 4000000000ull) {
                int p = m_phase;
                fprintf(stderr, "[d3d11-metal] WATCHDOG: no frame for 4+ s at frame %llu; present phase: %s; lock %s\n", (unsigned long long)f,
                        p >= 0 && p <= 5 ? pn[p] : "?", pthread_mutex_trylock(&m11lock) == 0 ? (pthread_mutex_unlock(&m11lock), "free") : "held");
                stuck_reported = 1;
                pthread_mutex_lock(&inflight_lock);
                NSUInteger nin = inflight.count; id<MTLCommandBuffer> oldest = nin ? inflight[0] : nil;
                pthread_mutex_unlock(&inflight_lock);
                fprintf(stderr, "[d3d11-metal]   %lu command buffers not completed; oldest status %ld (1 enqueued, 2 committed, 3 scheduled = executing)\n",
                        (unsigned long)nin, oldest ? (long)oldest.status : -1L);
                mem_report(); gheap_report();
                id<MTLCommandBuffer> lc = last_cmd;
                if (lc) {
                    cmd_report(lc, "last submitted buffer");
                    if (lc.status != MTLCommandBufferStatusCompleted && lc.status != MTLCommandBufferStatusError) {
                        // still running: dump the shaders of every draw in it so they can be examined offline
                        fprintf(stderr, "[d3d11-metal] frame still executing on the GPU (hung shader?); shaders dumped to Logs/ArkhamOrigins/hang\n");
                        const char *home = getenv("HOME"); char dir[1024], fp[1200];
                        snprintf(dir, sizeof dir, "%s/Library/Logs/ArkhamOrigins/hang", home ? home : "/tmp"); mkdir(dir, 0755);
                        pthread_mutex_lock(&shader_lock);
                        for (uint32_t i = 0; i < nshaders; i++) if (shaders[i].used_frame + 2 >= f) {
                            snprintf(fp, sizeof fp, "%s/%08x_%s.dxbc", dir, shaders[i].obj, shaders[i].kind == K_VS ? "vs" : shaders[i].kind == K_PS ? "ps" : "xx");
                            FILE *o = fopen(fp, "wb"); if (o) { fwrite(shaders[i].code, 1, shaders[i].size, o); fclose(o); }
                        }
                        pthread_mutex_unlock(&shader_lock);
                    }
                }
            }
        }
    });
    MUNLOCK
}
static void msurface(uint32_t w, uint32_t h) {
    minit();
    MLOCK
    if (mlayer || present_pso) { MUNLOCK return; }
    unsigned outW = ao_output_width() ? ao_output_width() : w, outH = ao_output_height() ? ao_output_height() : h;
    if (!getenv("AO_HEADLESS")) mlayer = ao_surface(mdev, CGSizeMake(outW, outH));
    static const char *src =
        "#include <metal_stdlib>\nusing namespace metal;\n"
        "struct VO { float4 p [[position]]; float2 uv; };\n"
        "vertex VO pv(uint i [[vertex_id]]) { VO o; float2 q = float2((i << 1) & 2, i & 2); o.p = float4(q * float2(2, -2) + float2(-1, 1), 0, 1); o.uv = q; return o; }\n"
        "fragment float4 pf(VO i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return float4(t.sample(s, i.uv).rgb, 1); }\n";
    NSError *e = nil;
    id<MTLLibrary> lib = [mdev newLibraryWithSource:@(src) options:nil error:&e];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"pv"]; pd.fragmentFunction = [lib newFunctionWithName:@"pf"];
    pd.colorAttachments[0].pixelFormat = mlayer ? mlayer.pixelFormat : MTLPixelFormatBGRA8Unorm;
    present_pso = [mdev newRenderPipelineStateWithDescriptor:pd error:&e];
    if (!present_pso) fprintf(stderr, "[d3d11-metal] present pipeline: %s\n", e.localizedDescription.UTF8String);
    dispatch_semaphore_wait(minflight, DISPATCH_TIME_FOREVER);
    fprintf(stderr, "[d3d11-metal] swap chain %ux%u, output %ux%u, layer %s\n", w, h, outW, outH, mlayer ? "ok" : "none");
    MUNLOCK
}
static void mresize(uint32_t w, uint32_t h) {
    @autoreleasepool {
    unsigned outW = ao_output_width() ? ao_output_width() : w, outH = ao_output_height() ? ao_output_height() : h;
    if (mlayer) ao_resize_surface(CGSizeMake(outW, outH));
    }
}
// MetalFX spatial upscaling of the back buffer to the drawable (launcher: lower game resolution + "Upscaling: MetalFX")
static id<MTLFXSpatialScaler> mfx; static id<MTLTexture> mfx_out;
static id<MTLTexture> metalfx_up(id<MTLTexture> src, NSUInteger ow, NSUInteger oh) {
    if (![MTLFXSpatialScalerDescriptor supportsDevice:mdev]) return nil;
    if (!mfx || mfx.inputWidth != src.width || mfx.inputHeight != src.height || mfx.outputWidth != ow || mfx.outputHeight != oh ||
        mfx.colorTextureFormat != src.pixelFormat) {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        d.colorTextureFormat = src.pixelFormat; d.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        d.inputWidth = src.width; d.inputHeight = src.height; d.outputWidth = ow; d.outputHeight = oh;
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;   // back buffer holds gamma-encoded colour
        mfx = [d newSpatialScalerWithDevice:mdev]; mfx_out = nil;
        if (!mfx) { fprintf(stderr, "[d3d11-metal] MetalFX: could not create a scaler %lux%lu -> %lux%lu\n", (unsigned long)src.width,
                            (unsigned long)src.height, (unsigned long)ow, (unsigned long)oh); return nil; }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:ow height:oh mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = mfx.outputTextureUsage | MTLTextureUsageShaderRead;
        mfx_out = [mdev newTextureWithDescriptor:td];
        fprintf(stderr, "[d3d11-metal] MetalFX spatial upscaling %lux%lu -> %lux%lu\n", (unsigned long)src.width, (unsigned long)src.height,
                (unsigned long)ow, (unsigned long)oh);
    }
    if (!mfx_out || (src.usage & mfx.colorTextureUsage) != mfx.colorTextureUsage) return nil;
    end_all(); ensure_cmd11();
    mfx.colorTexture = src; mfx.inputContentWidth = src.width; mfx.inputContentHeight = src.height; mfx.outputTexture = mfx_out;
    [mfx encodeToCommandBuffer:mcmd];
    return mfx_out;
}
// ---- frame pacing ---------------------------------------------------------------------------------------------------
// The launcher's frame limit. With VSync (limit <= display rate, as FNVApp configures the layer) each drawable is kept on
// screen for at least 1/limit s, so 60 on a 120 Hz display (or 30 on 60 Hz) gives evenly spaced frames instead of
// whatever the GPU manages. Without VSync (limit above the display rate, or VSync unticked) a CPU timer holds the limit.
// Off when ~/Library/Logs/ArkhamOrigins/no-frame-pacing exists at launch (then: present at once, as before).
static int pace_mode = -1;     // 0 none, 1 minimum duration on present, 2 CPU timer
static double pace_period;
static void pace_init(void) {
    if (pace_mode >= 0) return;
    int cap = ao_display_max_fps(), hz = ao_display_refresh(); if (hz <= 0) hz = 60;
    int vs = ao_display_vsync() && cap > 0 && cap <= hz;
    const char *home = getenv("HOME"); char fp[1024];
    snprintf(fp, sizeof fp, "%s/Library/Logs/ArkhamOrigins/no-frame-pacing", home ? home : "/tmp");
    int off = !access(fp, F_OK);
    pace_mode = off || cap <= 0 ? 0 : vs ? (cap < hz ? 1 : 0) : 2;
    pace_period = cap > 0 ? 1.0 / cap : 0;
    fprintf(stderr, "[d3d11-metal] frame pacing: %s (limit %d FPS, display %d Hz, VSync %s)\n",
            off ? "OFF (no-frame-pacing file)" : pace_mode == 1 ? "each frame shown for at least 1/limit s" :
            pace_mode == 2 ? "CPU timer" : vs ? "VSync only (limit = display rate)" : "none (unlocked)",
            cap, hz, vs ? "on" : "off");
}
// CPU timer (pace_mode 2): wait for the next frame slot; a late frame starts a new schedule instead of rushing to catch up
static void pace_wait(void) {
    static uint64_t next;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), period = (uint64_t)(pace_period * 1e9);
    if (next > now && next - now <= period) {
        uint64_t d = next - now; struct timespec ts = {(time_t)(d / 1000000000u), (long)(d % 1000000000u)};
        nanosleep(&ts, NULL);
        next += period;
    } else next = now + period;
}
static void mpresent(uint32_t backbuffer) {
    MLOCK
    if (!mdev) { MUNLOCK return; }
    @autoreleasepool {
        phase(1);
        flush_clears();
        end_all(); ensure_cmd11();
        phase(2);
        uint64_t td0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        id<CAMetalDrawable> dr = mlayer ? [mlayer nextDrawable] : nil;
        m_drawable_ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - td0;
        phase(3);
        D11Tex *bb = backbuffer ? htex(backbuffer) : nil;
        if (dr && bb && bb->tex && bb->tex.sampleCount == 1 && present_pso) {
            id<MTLTexture> src = bb->tex;
            if (ao_graphics_upscaler() == 1 && (src.width < dr.texture.width || src.height < dr.texture.height)) {
                id<MTLTexture> up = metalfx_up(src, dr.texture.width, dr.texture.height);
                if (up) src = up;
            }
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            int tsi = ts_slot();
            if (tsi >= 0) {
                rp.sampleBufferAttachments[0].sampleBuffer = ts_sb;
                rp.sampleBufferAttachments[0].startOfVertexSampleIndex = 2 * tsi; rp.sampleBufferAttachments[0].endOfVertexSampleIndex = MTLCounterDontSample;
                rp.sampleBufferAttachments[0].startOfFragmentSampleIndex = MTLCounterDontSample; rp.sampleBufferAttachments[0].endOfFragmentSampleIndex = 2 * tsi + 1;
                snprintf(ts_info[tsi].desc, sizeof ts_info[tsi].desc, "present %lux%lu -> %lux%lu%s", (unsigned long)bb->tex.width, (unsigned long)bb->tex.height,
                         (unsigned long)dr.texture.width, (unsigned long)dr.texture.height, src != bb->tex ? " (after MetalFX)" : "");
            }
            id<MTLRenderCommandEncoder> e = [mcmd renderCommandEncoderWithDescriptor:rp];
            [e setRenderPipelineState:present_pso]; [e setFragmentTexture:src atIndex:0]; [e setFragmentSamplerState:present_samp atIndex:0];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
        }
        pace_init();
        if (dr) { if (pace_mode == 1) [mcmd presentDrawable:dr afterMinimumDuration:pace_period]; else [mcmd presentDrawable:dr]; }
        dispatch_semaphore_t sem = minflight;
        [mcmd addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; dispatch_semaphore_signal(sem); }];
        m_cpu_ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - m_frame_start;
        phase(4);
        submit(0);
        phase(5);
        dispatch_semaphore_wait(minflight, DISPATCH_TIME_FOREVER);
        phase(0);
        if (ts_state == 2) {          // timed frame done: wait for it, write gpu-times.txt next to the capture
            [last_cmd waitUntilCompleted];
            ts_state = 0;
            NSData *r = ts_n ? [ts_sb resolveCounterRange:NSMakeRange(0, 2 * ts_n)] : nil;
            const MTLCounterResultTimestamp *v = r.bytes;
            char p[1200]; snprintf(p, sizeof p, "%s/gpu-times.txt", cap_dir);
            FILE *f = v ? fopen(p, "w") : NULL;
            if (f) {
                double tot = 0; int order[1024];
                for (int i = 0; i < ts_n; i++) { order[i] = i; uint64_t a = v[2 * i].timestamp, b = v[2 * i + 1].timestamp; if (b > a && a) tot += (b - a) / 1e6; }
                for (int i = 0; i < ts_n; i++) for (int j = i + 1; j < ts_n; j++) {
                    double di = v[2 * order[i] + 1].timestamp - (double)v[2 * order[i]].timestamp, dj = v[2 * order[j] + 1].timestamp - (double)v[2 * order[j]].timestamp;
                    if (dj > di) { int t = order[i]; order[i] = order[j]; order[j] = t; }
                }
                fprintf(f, "GPU time per encoder, frame after the capture (%d encoders, sum %.2f ms; overlapping encoders make the sum larger than the frame)\n", ts_n, tot);
                fprintf(f, "\nby cost:\n");
                for (int k = 0; k < ts_n; k++) { int i = order[k]; uint64_t a = v[2 * i].timestamp, b = v[2 * i + 1].timestamp;
                    fprintf(f, "  #%-4d %7.3f ms  %4d draws  %s  first vs %#x ps %#x\n", i, (b > a && a) ? (b - a) / 1e6 : -1.0, ts_info[i].draws, ts_info[i].desc, ts_info[i].vs, ts_info[i].ps); }
                fprintf(f, "\nin order:\n");
                for (int i = 0; i < ts_n; i++) { uint64_t a = v[2 * i].timestamp, b = v[2 * i + 1].timestamp;
                    fprintf(f, "  #%-4d start %+8.3f ms  %7.3f ms  %4d draws  %s\n", i, a && v[0].timestamp ? (double)(a - v[0].timestamp) / 1e6 : 0.0,
                            (b > a && a) ? (b - a) / 1e6 : -1.0, ts_info[i].draws, ts_info[i].desc); }
                fclose(f);
                fprintf(stderr, "[d3d11-metal] GPU pass timings written to %s\n", p);
            }
        }
        if (cap_on) {
            cap_finish();
            if (!ts_sb && [mdev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
                id<MTLCounterSet> cs = nil; for (id<MTLCounterSet> x in mdev.counterSets) if ([x.name isEqualToString:MTLCommonCounterSetTimestamp]) cs = x;
                MTLCounterSampleBufferDescriptor *sd = [MTLCounterSampleBufferDescriptor new];
                sd.counterSet = cs; sd.sampleCount = 2048; sd.storageMode = MTLStorageModeShared;
                NSError *err = nil; if (cs) ts_sb = [mdev newCounterSampleBufferWithDescriptor:sd error:&err];
                if (!ts_sb) fprintf(stderr, "[d3d11-metal] GPU timestamps unavailable: %s\n", err ? err.localizedDescription.UTF8String : "no counter set");
            }
            if (ts_sb) { ts_state = 2; ts_n = 0; ts_cur = -1; }   // the next frame (starting now) is timed
        }
        {   // capture triggers: first frame after load with >= 250 draws (menu), first with >= 600 (gameplay), or a request file
            static uint64_t prev_draws; static int done_menu, done_game, n_menu, n_game;
            uint64_t fd = m_draws_done - prev_draws; prev_draws = m_draws_done;
            int go = 0;
            if (fd >= 250) n_menu++;
            if (fd >= 600) n_game++;
            // automatic captures (menu / first gameplay frame) only with ORIGINS_AUTO_CAPTURE: writing ~70 PNGs stalls ~4 s
            static int autocap = -1; if (autocap < 0) autocap = getenv("ORIGINS_AUTO_CAPTURE") != NULL;
            if (autocap && !done_menu && n_menu == 120) { done_menu = 1; go = 1; }
            else if (autocap && !done_game && n_game == 90) { done_game = 1; go = 1; }
            if (mframe % 60 == 0) {
                const char *home = getenv("HOME"); char p[1024];
                snprintf(p, sizeof p, "%s/Library/Logs/ArkhamOrigins/capture-now", home ? home : "/tmp");
                if (!access(p, F_OK)) { unlink(p); go = 1; }
                snprintf(p, sizeof p, "%s/Library/Logs/ArkhamOrigins/tess-flip", home ? home : "/tmp");
                int fl = !access(p, F_OK);
                if (fl != tess_flip) { tess_flip = fl; fprintf(stderr, "[d3d11-metal] tessellation winding %s\n", fl ? "flipped (tess-flip file)" : "normal"); }
            }
            if (go) cap_begin();
        }
        ring_i = (ring_i + 1) % 3; ring_off = 0; tring_off = 0; mframe++;
        zc_collect();
        m_frame_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        memset(pass_rtv, 0xFF, sizeof pass_rtv);
        static uint64_t t0, f0, d0, s0;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (!t0) t0 = now;
        if (now - t0 >= 5000000000ull) {
            double sec = (double)(now - t0) / 1e9;
            fprintf(stderr, "[d3d11-metal] %.1f fps, %.0f draws/frame drawn, %.0f skipped (state %llu, no-target %llu, pipeline %llu, scissor %llu total), %lu pipelines, %lu host objects\n",
                    (double)(mframe - f0) / sec, (double)(m_draws_done - d0) / (double)(mframe - f0), (double)(m_draws_skipped - s0) / (double)(mframe - f0),
                    (unsigned long long)m_skip[0], (unsigned long long)m_skip[1], (unsigned long long)m_skip[2], (unsigned long long)m_skip[3],
                    (unsigned long)pso_cache.n, (unsigned long)hcount);
            fprintf(stderr, "[d3d11-metal]   shader cache: %llu pipelines from cache, %llu compiled during play (total, %llu in the background; %llu draws waited)\n",
                    (unsigned long long)pc_hits, (unsigned long long)pc_misses, (unsigned long long)m_async, (unsigned long long)m_pending_skips);
            double nf = (double)(mframe - f0);
            fprintf(stderr, "[d3d11-metal]   per frame: gpu %.1f ms, cpu (game+encode) %.1f ms; uploads ring %.0f dedicated %.0f, %.1f MB; discards %.0f\n",
                    (double)m_gpu_us / 1000.0 / nf, (double)m_cpu_ns / 1e6 / nf, (double)m_up_ring / nf, (double)m_up_dedicated / nf, (double)m_up_bytes / 1048576.0 / nf, (double)m_renames / nf);
            mem_report();
            if (m_tess_draws) fprintf(stderr, "[d3d11-metal]   tessellation: %.1f draws, %.0f patches per frame\n", (double)m_tess_draws / nf, (double)m_tess_patches / nf);
            m_tess_draws = m_tess_patches = 0;
            if (popt_on()) fprintf(stderr, "[d3d11-metal]   passes: clears folded %.1f, flushed %.1f, depth unattached %.1f, kept open %.1f per frame\n",
                                   (double)m_clears_folded / nf, (double)m_clears_flushed / nf, (double)m_depth_dropped / nf, (double)m_pass_kept / nf);
            fprintf(stderr, "[d3d11-metal]   state calls: %.0f sent, %.0f skipped as unchanged per frame\n", (double)m_ec_sent / nf, (double)m_ec_skipped / nf);
            m_ec_sent = m_ec_skipped = 0;
            fprintf(stderr, "[d3d11-metal]   cpu split: draw translation %.1f ms, waiting for a drawable %.1f ms, rest (game + other D3D calls) %.1f ms\n",
                    (double)m_draw_ns / 1e6 / nf, (double)m_drawable_ns / 1e6 / nf, ((double)m_cpu_ns - m_draw_ns - m_drawable_ns) / 1e6 / nf);
            m_draw_ns = m_drawable_ns = 0;
            if (m_q_issued) fprintf(stderr, "[d3d11-metal]   occlusion: %.0f queries issued, %.0f answered with GPU results (%.0f hidden), %.0f too new (visible), %.0f waits per frame\n",
                                    (double)m_q_issued / nf, (double)m_q_real / nf, (double)m_q_zero / nf, (double)m_q_young / nf, (double)m_q_waited / nf);
            m_q_issued = m_q_real = m_q_zero = m_q_young = m_q_waited = 0;
            m_clears_folded = m_clears_flushed = m_depth_dropped = m_pass_kept = 0;
            m_gpu_us = 0; m_cpu_ns = 0; m_up_ring = m_up_dedicated = m_up_bytes = m_renames = 0;
            t0 = now; f0 = mframe; d0 = m_draws_done; s0 = m_draws_skipped;
        }
    }
    MUNLOCK
}

// ---- vtables ---------------------------------------------------------------------------------------------------------
static const Ov factory_ov[] = {{"QueryInterface", Factory_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}, {"GetParent", Obj_GetParent},
    {"EnumAdapters", Factory_EnumAdapters}, {"EnumAdapters1", Factory_EnumAdapters}, {"MakeWindowAssociation", Factory_MakeWindowAssociation},
    {"GetWindowAssociation", Factory_GetWindowAssociation}, {"CreateSwapChain", Factory_CreateSwapChain},
    {"CreateSoftwareAdapter", Factory_CreateSoftwareAdapter}, {"IsCurrent", Factory_IsCurrent}};
static const Ov adapter_ov[] = {{"QueryInterface", Adapter_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}, {"GetParent", Obj_GetParent},
    {"EnumOutputs", Adapter_EnumOutputs}, {"GetDesc", Adapter_GetDesc}, {"GetDesc1", Adapter_GetDesc1},
    {"CheckInterfaceSupport", Adapter_CheckInterfaceSupport}};
static const Ov output_ov[] = {{"QueryInterface", Output_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}, {"GetParent", Obj_GetParent},
    {"GetDesc", Output_GetDesc}, {"GetDisplayModeList", Output_GetDisplayModeList},
    {"FindClosestMatchingMode", Output_FindClosestMatchingMode}, {"WaitForVBlank", Output_WaitForVBlank}};
static const Ov swap_ov[] = {{"QueryInterface", Swap_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}, {"GetParent", Obj_GetParent},
    {"GetDevice", Swap_GetDevice}, {"Present", Swap_Present}, {"GetBuffer", Swap_GetBuffer},
    {"SetFullscreenState", Swap_SetFullscreenState}, {"GetFullscreenState", Swap_GetFullscreenState}, {"GetDesc", Swap_GetDesc},
    {"ResizeBuffers", Swap_ResizeBuffers}, {"ResizeTarget", Swap_ResizeTarget}, {"GetContainingOutput", Swap_GetContainingOutput},
    {"GetFrameStatistics", Swap_GetFrameStatistics}, {"GetLastPresentCount", Swap_GetLastPresentCount}};
static const Ov dxgidev_ov[] = {{"QueryInterface", DxgiDev_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}, {"GetParent", Obj_GetParent},
    {"GetAdapter", DxgiDev_GetAdapter}, {"GetMaximumFrameLatency", DxgiDev_GetMaximumFrameLatency}};
static const Ov device_ov[] = {{"QueryInterface", Device_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"CreateBuffer", Device_CreateBuffer}, {"CreateTexture1D", Device_CreateTexture1D}, {"CreateTexture2D", Device_CreateTexture2D},
    {"CreateTexture3D", Device_CreateTexture3D}, {"CreateShaderResourceView", Device_CreateShaderResourceView},
    {"CreateUnorderedAccessView", Device_CreateUnorderedAccessView}, {"CreateRenderTargetView", Device_CreateRenderTargetView},
    {"CreateDepthStencilView", Device_CreateDepthStencilView}, {"CreateInputLayout", Device_CreateInputLayout},
    {"CreateVertexShader", Device_CreateVertexShader}, {"CreateGeometryShader", Device_CreateGeometryShader},
    {"CreateGeometryShaderWithStreamOutput", Device_CreateGeometryShaderWithStreamOutput}, {"CreatePixelShader", Device_CreatePixelShader},
    {"CreateHullShader", Device_CreateHullShader}, {"CreateDomainShader", Device_CreateDomainShader},
    {"CreateComputeShader", Device_CreateComputeShader}, {"CreateClassLinkage", Device_CreateClassLinkage},
    {"CreateBlendState", Device_CreateBlendState}, {"CreateDepthStencilState", Device_CreateDepthStencilState},
    {"CreateRasterizerState", Device_CreateRasterizerState}, {"CreateSamplerState", Device_CreateSamplerState},
    {"CreateQuery", Device_CreateQuery}, {"CreatePredicate", Device_CreatePredicate}, {"CreateDeferredContext", Device_CreateDeferredContext},
    {"CheckFormatSupport", Device_CheckFormatSupport}, {"CheckMultisampleQualityLevels", Device_CheckMultisampleQualityLevels},
    {"CheckFeatureSupport", Device_CheckFeatureSupport}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateData", Any_SetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface},
    {"GetFeatureLevel", Device_GetFeatureLevel}, {"GetCreationFlags", Device_GetCreationFlags},
    {"GetDeviceRemovedReason", Device_GetDeviceRemovedReason}, {"GetImmediateContext", Device_GetImmediateContext}};
#define STAGE_OV(P) {#P "SetShaderResources", Ctx_##P##SetShaderResources}, {#P "SetSamplers", Ctx_##P##SetSamplers}, \
    {#P "SetConstantBuffers", Ctx_##P##SetConstantBuffers}, {#P "SetShader", Ctx_##P##SetShader}, \
    {#P "GetShaderResources", Ctx_##P##GetShaderResources}, {#P "GetSamplers", Ctx_##P##GetSamplers}, \
    {#P "GetConstantBuffers", Ctx_##P##GetConstantBuffers}, {#P "GetShader", Ctx_##P##GetShader}
static const Ov ctx_ov[] = {{"QueryInterface", Child_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release}, {"GetDevice", Ctx_GetDevice},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface},
    STAGE_OV(VS), STAGE_OV(HS), STAGE_OV(DS), STAGE_OV(GS), STAGE_OV(PS), STAGE_OV(CS),
    {"IASetInputLayout", Ctx_IASetInputLayout}, {"IASetVertexBuffers", Ctx_IASetVertexBuffers}, {"IASetIndexBuffer", Ctx_IASetIndexBuffer},
    {"IASetPrimitiveTopology", Ctx_IASetPrimitiveTopology}, {"IAGetInputLayout", Ctx_IAGetInputLayout},
    {"IAGetPrimitiveTopology", Ctx_IAGetPrimitiveTopology},
    {"OMSetRenderTargets", Ctx_OMSetRenderTargets}, {"OMGetRenderTargets", Ctx_OMGetRenderTargets}, {"OMSetBlendState", Ctx_OMSetBlendState},
    {"OMSetDepthStencilState", Ctx_OMSetDepthStencilState}, {"RSSetState", Ctx_RSSetState}, {"RSSetViewports", Ctx_RSSetViewports},
    {"RSSetScissorRects", Ctx_RSSetScissorRects}, {"RSGetViewports", Ctx_RSGetViewports}, {"SetPredication", Ctx_SetPredication},
    {"Draw", Ctx_Draw}, {"DrawIndexed", Ctx_DrawIndexed}, {"DrawInstanced", Ctx_DrawInstanced},
    {"DrawIndexedInstanced", Ctx_DrawIndexedInstanced}, {"DrawAuto", Ctx_DrawAuto},
    {"Map", Ctx_Map}, {"Unmap", Ctx_Unmap}, {"UpdateSubresource", Ctx_UpdateSubresource},
    {"Begin", Ctx_Begin}, {"End", Ctx_End}, {"GetData", Ctx_GetData}, {"GetType", Ctx_GetType}, {"GetContextFlags", Ctx_GetContextFlags},
    {"Flush", Ctx_Flush}, {"ClearState", Ctx_ClearState}, {"ClearRenderTargetView", Ctx_ClearRenderTargetView},
    {"ClearDepthStencilView", Ctx_ClearDepthStencilView}, {"CopyResource", Ctx_CopyResource},
    {"CopySubresourceRegion", Ctx_CopySubresourceRegion}, {"GenerateMips", Ctx_GenerateMips},
    {"OMGetBlendState", Ctx_OMGetBlendState}, {"OMGetDepthStencilState", Ctx_OMGetDepthStencilState}, {"RSGetState", Ctx_RSGetState},
    {"RSGetScissorRects", Ctx_RSGetScissorRects}, {"IAGetVertexBuffers", Ctx_IAGetVertexBuffers}, {"IAGetIndexBuffer", Ctx_IAGetIndexBuffer},
    {"GetPredication", Ctx_GetPredication}, {"OMSetRenderTargetsAndUnorderedAccessViews", Ctx_OMSetRenderTargetsAndUnorderedAccessViews},
    {"OMGetRenderTargetsAndUnorderedAccessViews", Ctx_OMGetRenderTargetsAndUnorderedAccessViews}, {"SOGetTargets", Ctx_SOGetTargets},
    {"CSGetUnorderedAccessViews", Ctx_CSGetUnorderedAccessViews}};
#define CHILD_OV {"QueryInterface", Child_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release}, {"GetDevice", Child_GetDevice}, \
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}
#define RES_OV CHILD_OV, {"GetType", Res_GetType}, {"SetEvictionPriority", Res_SetEvictionPriority}, {"GetEvictionPriority", Res_GetEvictionPriority}
static const Ov buffer_ov[] = {RES_OV, {"GetDesc", Buffer_GetDesc}};
static const Ov tex1d_ov[] = {RES_OV, {"GetDesc", Tex1D_GetDesc}};
static const Ov tex2d_ov[] = {RES_OV, {"GetDesc", Tex2D_GetDesc}};
static const Ov tex3d_ov[] = {RES_OV, {"GetDesc", Tex3D_GetDesc}};
static const Ov view_ov[] = {CHILD_OV, {"GetResource", View_GetResource}, {"GetDesc", View_GetDesc}};
static const Ov child_ov[] = {CHILD_OV};
static const Ov state_ov[] = {CHILD_OV, {"GetDesc", State_GetDesc}};
static const Ov query_ov[] = {CHILD_OV, {"GetDesc", Query_GetDesc}, {"GetDataSize", Query_GetDataSize}};
static const Ov surface_ov[] = {{"QueryInterface", Surface_QI}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"SetPrivateData", Any_SetPrivateData}, {"GetPrivateData", Any_GetPrivateData}, {"SetPrivateDataInterface", Any_SetPrivateDataInterface}, {"GetDesc", Surface_GetDesc}};

static void d3d11_init(void);
static void ensure_vtables(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, d3d11_init);
}
static void d3d11_init(void) {
    vt[K_FACTORY] = VT(IDXGIFactory1, factory_ov);
    vt[K_ADAPTER] = VT(IDXGIAdapter1, adapter_ov);
    vt[K_OUTPUT] = VT(IDXGIOutput, output_ov);
    vt[K_SWAP] = VT(IDXGISwapChain, swap_ov);
    vt[K_DXGIDEVICE] = VT(IDXGIDevice1, dxgidev_ov);
    vt[K_DEVICE] = VT(ID3D11Device, device_ov);
    vt[K_CONTEXT] = VT(ID3D11DeviceContext, ctx_ov);
    vt[K_BUFFER] = VT(ID3D11Buffer, buffer_ov);
    vt[K_TEX1D] = VT(ID3D11Texture1D, tex1d_ov);
    vt[K_TEX2D] = VT(ID3D11Texture2D, tex2d_ov);
    vt[K_TEX3D] = VT(ID3D11Texture3D, tex3d_ov);
    vt[K_SRV] = VT(ID3D11ShaderResourceView, view_ov);
    vt[K_RTV] = VT(ID3D11RenderTargetView, view_ov);
    vt[K_DSV] = VT(ID3D11DepthStencilView, view_ov);
    vt[K_UAV] = VT(ID3D11UnorderedAccessView, view_ov);
    vt[K_VS] = VT(ID3D11VertexShader, child_ov);
    vt[K_HS] = VT(ID3D11HullShader, child_ov);
    vt[K_DS] = VT(ID3D11DomainShader, child_ov);
    vt[K_GS] = VT(ID3D11GeometryShader, child_ov);
    vt[K_PS] = VT(ID3D11PixelShader, child_ov);
    vt[K_CS] = VT(ID3D11ComputeShader, child_ov);
    vt[K_LAYOUT] = VT(ID3D11InputLayout, child_ov);
    vt[K_SAMPLER] = VT(ID3D11SamplerState, state_ov);
    vt[K_BLEND] = VT(ID3D11BlendState, state_ov);
    vt[K_DSS] = VT(ID3D11DepthStencilState, state_ov);
    vt[K_RAST] = VT(ID3D11RasterizerState, state_ov);
    vt[K_QUERY] = VT(ID3D11Query, query_ov);
    vt[K_PREDICATE] = VT(ID3D11Predicate, query_ov);
    vt[K_COUNTER] = VT(ID3D11Counter, child_ov);
    vt[K_LINKAGE] = VT(ID3D11ClassLinkage, child_ov);
    vt[K_SURFACE] = VT(IDXGISurface1, surface_ov);
}

// ---- entry points ---------------------------------------------------------------------------------------------------
#define E_FAIL_ 0x80004005u
SHIM(D3D11CreateDevice) {     // (pAdapter, DriverType, Software, Flags, pFeatureLevels, FeatureLevels, SDKVersion, ppDevice, pFeatureLevel, ppImmediateContext)
    if (!d3d11_enabled()) {
        for (int i = 7; i <= 9; i++) if (ARG(c, i)) P32(ARG(c, i), 0);
        fprintf(stderr, "[origins] D3D11CreateDevice -> E_FAIL (D3D9 renderer)\n");
        RET(c, E_FAIL_, 10); return;
    }
    ensure_vtables();
    uint32_t levels = ARG(c, 4), nlev = ARG(c, 5), chosen = 0;
    if (!levels || !nlev) chosen = 0xb000;
    for (uint32_t i = 0; i < nlev && levels; i++) { uint32_t l = G32(levels + 4 * i); if (l <= 0xb000 && l > chosen) chosen = l; }
    if (!chosen) { fprintf(stderr, "[d3d11] D3D11CreateDevice: no supported feature level requested\n"); RET(c, E_FAIL_, 10); return; }
    fprintf(stderr, "[d3d11] D3D11CreateDevice(adapter %#x, driver %u, flags %#x, %u levels) -> level %#x%s\n", ARG(c, 0), ARG(c, 1), ARG(c, 3),
            nlev, chosen, ARG(c, 7) ? "" : " (probe)");
    if (ARG(c, 8)) P32(ARG(c, 8), chosen);
    if (ARG(c, 7) || ARG(c, 9)) {
        g_feature_level = chosen; g_create_flags = ARG(c, 3);
        if (!g_device) { @autoreleasepool { minit(); } g_device = newobj(K_DEVICE, 0, 0); g_context = newobj(K_CONTEXT, g_device, 0); }
        else { addref(g_device); addref(g_context); }
        if (ARG(c, 7)) P32(ARG(c, 7), g_device); else release(g_device);
        if (ARG(c, 9)) P32(ARG(c, 9), g_context); else release(g_context);
    }
    RET(c, S_OK, 10);
}
SHIM(CreateDXGIFactory1) {    // (riid, ppFactory)
    if (!d3d11_enabled()) { if (ARG(c, 1)) P32(ARG(c, 1), 0); RET(c, DXGI_ERROR_UNSUPPORTED, 2); return; }
    uint32_t f = factory_get(); addref(f);
    fprintf(stderr, "[d3d11] CreateDXGIFactory1 -> %#x\n", f);
    P32(ARG(c, 1), f); RET(c, S_OK, 2);
}

// NVIDIA Particle Shadow Maps: with the effect enabled, UE3 creates EVERY vertex shader through
// NV_PSM_CreateVertexShader(psm_ctx, bytecode, size, linkage, ID3D11VertexShader **) (cdecl) instead of
// ID3D11Device::CreateVertexShader (BatmanOrigins.exe 0xc29f39). Create a plain vertex shader; the particle shadow
// map itself stays unsupported (the other NV_PSM_* calls keep failing).
SHIM(NV_PSM_CreateVertexShader) {
    uint32_t code = ARG(c, 1), size = ARG(c, 2), pp = ARG(c, 4);
    if (!g_device || !code || !pp) { if (pp) P32(pp, 0); RET(c, 1, 0); return; }
    uint32_t sh = new_shader(c, K_VS, code, size);
    P32(sh + 12, g_device);
    P32(pp, sh);
    RET(c, 0, 0);
}
SHIM_TABLE(d3d11_shims, E(D3D11CreateDevice) E(CreateDXGIFactory1) E(NV_PSM_CreateVertexShader))
