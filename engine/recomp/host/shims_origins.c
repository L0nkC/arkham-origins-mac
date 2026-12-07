// Batman: Arkham Origins (UE3, GOG build) host shims.
//
// UE3 is a Unicode build, so this file adds the wide (W) Win32 surface next to the reference's ANSI
// shims, plus the game's middleware:
//   - fail-stubs for D3D10/11, DXGI, D3DCompiler, D3DX11 and NVIDIA GameWorks (all D3D11-only),
//   - a CUDA runtime that reports no device (PhysX then runs its CPU solver),
//   - an IMMDeviceEnumerator that only accepts device-change listeners (Wwise renders via DirectSound),
//   - small kernel32/user32/gdi32/advapi32/shell32/ole32/oleaut32/dbghelp/imm32 pieces.
// Calling conventions were checked against the shipped binaries: Win32, CUDA runtime, D3D and DXGI
// exports are stdcall; Steam API, GameWorks (mangled "YA" and plain C) and the C++ runtime
// helpers are cdecl. Every shim pops exactly what the original export pops.
#include <errno.h>
#include <setjmp.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include "com.h"
#include "shims.h"
#include "AODisplay.h"

#define FAKE_HWND 0x00010010u
extern uint32_t host_image_base;

// ---- helpers ------------------------------------------------------------------------------------
static void put_w(uint32_t dst, const char *s, uint32_t cap) {   // ASCII -> UTF-16, NUL-terminated
    if (!dst || !cap) return;
    uint32_t i = 0;
    for (; s[i] && i + 1 < cap; i++) { uint16_t ch = (uint8_t)s[i]; memcpy(MEM + dst + 2 * i, &ch, 2); }
    uint16_t z = 0; memcpy(MEM + dst + 2 * i, &z, 2);
}
static uint16_t gw(uint32_t a) { uint16_t v; memcpy(&v, MEM + a, 2); return v; }

// Call another (stdcall) shim that reads the same leading arguments, then pop `nargs` in total.
static void forward(CPU *c, const char *name, int nargs) {
    ShimFn fn = host_find_shim("kernel32", name);
    if (!fn) { fprintf(stderr, "[origins] forward target %s missing\n", name); rt_trap(c, TRAP_IMPORT, 0); }
    uint32_t esp = REG(c, R_ESP);
    fn(c);
    SETREG(c, R_ESP, esp + 4 + 4u * (uint32_t)nargs);
}
// Same, with argument `idx` (a UTF-16 string) replaced by an ASCII copy for an ANSI shim.
static void forward_w2a(CPU *c, const char *name, int nargs, int idx) {
    uint32_t slot = REG(c, R_ESP) + 4 + 4u * (uint32_t)idx, w = G32(slot), tmp = 0;
    if (w) { char a[512]; w2a(w, a, sizeof a); tmp = gmalloc((uint32_t)strlen(a) + 1); strcpy((char *)MEM + tmp, a); P32(slot, tmp); }
    forward(c, name, nargs);
    if (tmp) gfree(tmp);
}

// ---- D3D10/11, DXGI, compilers (stdcall): fail so UE3 keeps its D3D9 renderer ---------------------
#define E_FAIL_ 0x80004005u
// D3D11CreateDevice / CreateDXGIFactory1: d3d11.c
SHIM(D3D10PreprocessShader) { if (ARG(c, 5)) P32(ARG(c, 5), 0); if (ARG(c, 6)) P32(ARG(c, 6), 0); RET(c, E_FAIL_, 7); }
SHIM(DwmSetWindowAttribute) { RET(c, 0, 4); }
static void log_compile(const char *fn, uint32_t name, uint32_t entry, uint32_t target) {
    static int n; if (n++ >= 20) return;
    fprintf(stderr, "[d3d11] %s(%s, entry %s, target %s) -> E_FAIL (no HLSL compiler)\n", fn, name ? GSTR(name) : "-",
            entry ? GSTR(entry) : "-", target ? GSTR(target) : "-");
}
SHIM(D3DCompile) { log_compile("D3DCompile", ARG(c, 2), ARG(c, 5), ARG(c, 6)); if (ARG(c, 9)) P32(ARG(c, 9), 0); if (ARG(c, 10)) P32(ARG(c, 10), 0); RET(c, E_FAIL_, 11); }
SHIM(D3DReflect) { static int n; if (n++ < 5) fprintf(stderr, "[d3d11] D3DReflect -> E_FAIL\n"); if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, E_FAIL_, 4); }
SHIM(D3DStripShader) { if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, E_FAIL_, 4); }
SHIM(D3DPreprocess) { if (ARG(c, 5)) P32(ARG(c, 5), 0); if (ARG(c, 6)) P32(ARG(c, 6), 0); RET(c, E_FAIL_, 7); }
SHIM(D3DX11CompileFromMemory) { log_compile("D3DX11CompileFromMemory", ARG(c, 2), ARG(c, 5), ARG(c, 6)); for (int i = 10; i <= 12; i++) if (ARG(c, i)) P32(ARG(c, i), 0); RET(c, E_FAIL_, 13); }
SHIM(D3DX11CheckVersion) { RET(c, 1, 2); }
SHIM(D3DPERF_BeginEvent) { RET(c, 0, 2); }
SHIM(D3DPERF_EndEvent) { RET(c, 0, 0); }
SHIM(D3DXDebugMute) { RET(c, 0, 1); }
SHIM(D3DXCheckVersion) { RET(c, 1, 2); }
SHIM(D3DXGetShaderConstantTableEx) { if (ARG(c, 2)) P32(ARG(c, 2), 0); RET(c, E_FAIL_, 3); }   // (func, flags, ppTable); same result as the reference non-Ex stub
SHIM(D3DXPreprocessShader) { if (ARG(c, 4)) P32(ARG(c, 4), 0); if (ARG(c, 5)) P32(ARG(c, 5), 0); RET(c, 0x8876086Cu, 6); }
SHIM(D3DXDisassembleShader) { if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, 0x80004001u, 4); }

// ---- NVIDIA GameWorks (cdecl, D3D11-only): report failure; status 0 is success in every SDK --------
SHIM(GFSDKFail) { RET(c, 1, 0); }
SHIM(GFSDKVoid) { RET(c, 0, 0); }
#define GF(n) { n, GFSDKFail_ },

// ---- GFSDK_GSA (GeForce Experience settings API, cdecl). UE3's SystemSettings registers every display
// option here and later reads them back with GetOptionValue to build the settings it applies. A failing stub
// left those reads uninitialized (stale stack -> 640x480 fullscreen), so keep a real in-memory option store.
// Descriptor: {const wchar_t *name; uint32 value; uint32 type (0 int, 1 float, 2 enum string, 3 bool); ...}.
#define GSA_MAX 64
static struct { char name[48]; uint32_t value, type; } gsa_opt[GSA_MAX];
static int gsa_n;
static unsigned origins_w = 1920, origins_h = 1080, origins_fs;   // set by origins_apply_settings
static void gsa_name(uint32_t w, char *out, size_t n) {
    size_t i = 0; if (w) for (; i + 1 < n; i++) { uint16_t ch; memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) break; out[i] = ch < 128 ? (char)ch : '?'; }
    out[i] = 0;
}
static int gsa_find(uint32_t wname) {
    char n[48]; gsa_name(wname, n, sizeof n);
    for (int i = 0; i < gsa_n; i++) if (!strcmp(gsa_opt[i].name, n)) return i;
    return -1;
}
// Persistence, as GeForce Experience does it (LoadConfigFile/SaveConfigFile): the in-game menu's options live
// in this store, and UE3 overwrites its [SystemSettings] from it at start-up. Without persistence every start
// fell back to the game's defaults (in-game changes didn't stick, launcher presets were undone).
// Enum options (type 2) hold a pointer to their label in the EXE's read-only data, which is the same every
// run, so those persist too as long as the pointer stays inside the EXE image.
static const char *gsa_preset_value(const char *name, uint32_t type, uint32_t *out);   // launcher preset (below)
static void gsa_file(char *out, size_t n) { void host_path(const char *, char *, size_t); host_path("C:\\Games\\ArkhamOrigins\\BMGame\\Config\\GSAOptions.ini", out, n); }
static int gsa_saved(const char *name, uint32_t type, uint32_t *out) {
    char path[1024]; gsa_file(path, sizeof path);
    FILE *f = fopen(path, "r"); if (!f) return 0;
    char line[160]; int found = 0;
    while (fgets(line, sizeof line, f)) {
        char n[48]; unsigned t, v;
        if (sscanf(line, "%47[^=]=%u:%x", n, &t, &v) == 3 && !strcmp(n, name) && t == type) { *out = v; found = 1; }
    }
    fclose(f); return found;
}
static void gsa_save(void) {
    char path[1024]; gsa_file(path, sizeof path);
    FILE *f = fopen(path, "w"); if (!f) return;
    for (int i = 0; i < gsa_n; i++)
        if (gsa_opt[i].type != 2 || (gsa_opt[i].value >= 0x400000u && gsa_opt[i].value < 0x2000000u)) fprintf(f, "%s=%u:%x\n", gsa_opt[i].name, gsa_opt[i].type, gsa_opt[i].value);
    fclose(f);
}
// "DX11 Enhanced" Shadows / Depth of Field / Ambient Occlusion run NVIDIA's ShadowLib, NVDOF and HBAO+ libraries.
// ShadowLib and HBAO+ are recompiled guest modules (guest_modules.c); NVDOF needs compute and geometry shaders the
// Metal backend lacks, so it stays stubbed and Depth of Field is held at "Normal" (labels OFF / Normal /
// DX11 Enhanced are 16 bytes apart in the EXE). ORIGINS_NV_ENHANCED=1 lets it through.
static int gsa_label_is(uint32_t w, const char *want) { char n[48]; gsa_name(w, n, sizeof n); return !strcmp(n, want); }
static uint32_t gsa_limit(const char *name, uint32_t type, uint32_t v) {
    if (type != 2 || getenv("ORIGINS_NV_ENHANCED")) return v;
    int origins_nv_disabled(void);
    if (strcmp(name, "DepthOfField") && !(origins_nv_disabled() && (!strcmp(name, "DynamicShadows") || !strcmp(name, "AmbientOcclusion")))) return v;
    if (v < 0x400000u || v >= 0x2000000u || !gsa_label_is(v, "DX11 Enhanced") || !gsa_label_is(v - 0x10, "Normal")) return v;
    fprintf(stderr, "[gsa] %s: DX11 Enhanced needs NVIDIA's library (not supported yet), using Normal\n", name);
    return v - 0x10;
}
SHIM(GSA_Initialize) { RET(c, 0, 0); }
SHIM(GSA_RegisterOption) {
    uint32_t d = ARG(c, 0); int i = gsa_find(G32(d));
    if (i < 0) { if (gsa_n == GSA_MAX) { RET(c, 1, 0); return; } i = gsa_n++; gsa_name(G32(d), gsa_opt[i].name, sizeof gsa_opt[i].name); }
    gsa_opt[i].value = G32(d + 4); gsa_opt[i].type = G32(d + 8);
    if (gsa_opt[i].type == 3) gsa_opt[i].value &= 0xff;   // bool lives in the low byte; the rest is stack garbage
    // The port owns the display mode (window size / ORIGINS_RES), the way GeForce Experience would on Windows.
    if (!strcmp(gsa_opt[i].name, "ResolutionX")) gsa_opt[i].value = origins_w;
    else if (!strcmp(gsa_opt[i].name, "ResolutionY")) gsa_opt[i].value = origins_h;
    else if (!strcmp(gsa_opt[i].name, "Fullscreen")) gsa_opt[i].value = origins_fs;
    else {
        uint32_t v; const char *from = "game";
        if (gsa_preset_value(gsa_opt[i].name, gsa_opt[i].type, &v)) { gsa_opt[i].value = v; from = "launcher preset"; }
        else if (gsa_saved(gsa_opt[i].name, gsa_opt[i].type, &v)) { gsa_opt[i].value = v; from = "saved"; }
        gsa_opt[i].value = gsa_limit(gsa_opt[i].name, gsa_opt[i].type, gsa_opt[i].value);
        fprintf(stderr, "[gsa] %s type=%u value=%#x (%s)\n", gsa_opt[i].name, gsa_opt[i].type, gsa_opt[i].value, from);
    }
    RET(c, 0, 0);
}
SHIM(GSA_GetOptionValue) {
    int i = gsa_find(ARG(c, 1));
    if (i < 0) { char n[48]; gsa_name(ARG(c, 1), n, sizeof n); fprintf(stderr, "[gsa] get unknown option %s\n", n); RET(c, 1, 0); return; }
    P32(ARG(c, 0), gsa_opt[i].value); RET(c, 0, 0);
}
SHIM(GSA_SetOptionValue) {
    int i = gsa_find(ARG(c, 1)); if (i < 0) { RET(c, 1, 0); return; }
    // Display mode stays pinned to the port's window settings (first-run defaults would force 1280x720 fullscreen).
    if (!getenv("ORIGINS_GSA_ALLOW_SET") && (!strcmp(gsa_opt[i].name, "ResolutionX") || !strcmp(gsa_opt[i].name, "ResolutionY") || !strcmp(gsa_opt[i].name, "Fullscreen"))) {
        if (getenv("AO_TRACE_GSA")) fprintf(stderr, "[gsa] set %s = %#x ignored (port-owned)\n", gsa_opt[i].name, ARG(c, 0));
        RET(c, 0, 0); return;
    }
    uint32_t pv;
    if (gsa_preset_value(gsa_opt[i].name, gsa_opt[i].type, &pv)) {      // the launcher's preset owns this option
        if (getenv("AO_TRACE_GSA")) fprintf(stderr, "[gsa] set %s = %#x ignored (launcher preset)\n", gsa_opt[i].name, ARG(c, 0));
        RET(c, 0, 0); return;
    }
    uint32_t nv = gsa_opt[i].type == 3 ? (ARG(c, 0) & 0xff) : gsa_limit(gsa_opt[i].name, gsa_opt[i].type, ARG(c, 0));
    if (nv != gsa_opt[i].value) { gsa_opt[i].value = nv; gsa_save(); fprintf(stderr, "[gsa] set %s = %#x\n", gsa_opt[i].name, nv); }
    RET(c, 0, 0);
}
SHIM(GSA_Ok) { RET(c, 0, 0); }   // Load/SaveConfigFile (settings persist through the UE3 inis), CheckForDirtyOptions

// ---- nvtt (thiscall C++ API; runtime texture compression, not expected in a cooked game) ----------
static void nvtt_this(CPU *c, int nargs) { RET(c, REG(c, R_ECX), nargs); }
SHIM(nvtt0) { nvtt_this(c, 0); }
SHIM(nvtt1) { nvtt_this(c, 1); }
SHIM(nvtt2) { nvtt_this(c, 2); }
SHIM(nvtt4) { nvtt_this(c, 4); }
SHIM(nvttFalse3) { fprintf(stderr, "[origins] nvtt::Compressor::process -> false\n"); RET(c, 0, 3); }
SHIM(nvttZero2) { RET(c, 0, 2); }
SHIM(nvttFalse6) { RET(c, 0, 6); }

// ---- CUDA runtime 4.1 (stdcall): no device. Registration calls run from PhysXCore's static init. --
#define CUDA_NO_DEVICE 38u
static uint32_t cuda_err_str;
SHIM(cudaNoDevice0) { RET(c, CUDA_NO_DEVICE, 0); }
SHIM(cudaNoDevice1) { RET(c, CUDA_NO_DEVICE, 1); }
SHIM(cudaNoDevice2) { RET(c, CUDA_NO_DEVICE, 2); }
SHIM(cudaNoDevice3) { RET(c, CUDA_NO_DEVICE, 3); }
SHIM(cudaNoDevice4) { RET(c, CUDA_NO_DEVICE, 4); }
SHIM(cudaNoDevice5) { RET(c, CUDA_NO_DEVICE, 5); }
SHIM(cudaNoDevice6) { RET(c, CUDA_NO_DEVICE, 6); }
SHIM(cudaNoDevice8) { RET(c, CUDA_NO_DEVICE, 8); }      // cudaConfigureCall(dim3, dim3, size_t, stream)
SHIM(cudaGetLastError) { RET(c, CUDA_NO_DEVICE, 0); }
SHIM(cudaGetErrorString) {
    if (!cuda_err_str) { cuda_err_str = gmalloc(32); strcpy((char *)MEM + cuda_err_str, "no CUDA-capable device"); }
    RET(c, cuda_err_str, 1);
}
SHIM(cudaMalloc) { if (ARG(c, 0)) P32(ARG(c, 0), 0); RET(c, CUDA_NO_DEVICE, 2); }
SHIM(cudaMallocHost) { if (ARG(c, 0)) P32(ARG(c, 0), 0); RET(c, CUDA_NO_DEVICE, 2); }
SHIM(cudaEventCreate) { if (ARG(c, 0)) P32(ARG(c, 0), 0); RET(c, CUDA_NO_DEVICE, 1); }
SHIM(cudaCreateChannelDesc) {   // struct return: hidden out pointer first, then x, y, z, w, kind
    uint32_t out = ARG(c, 0);
    if (out) for (int i = 0; i < 5; i++) P32(out + 4u * (uint32_t)i, ARG(c, 1 + i));
    RET(c, out, 6);
}
SHIM(__cudaRegisterFatBinary) { RET(c, gmalloc(16), 1); }  // handle must be non-null
SHIM(__cudaUnregisterFatBinary) { RET(c, 0, 1); }
SHIM(__cudaRegisterFunction) { RET(c, 0, 10); }
SHIM(__cudaRegisterVar) { RET(c, 0, 8); }
SHIM(__cudaRegisterTexture) { RET(c, 0, 7); }

// ---- CUDA driver API (nvcuda.dll, delay-loaded by APEX; stdcall): initialisation fails, no devices.
// Only the probing entry points are reachable; a missing export would raise from the delay-load helper.
#define CUDA_ERROR_NO_DEVICE 100u
SHIM(cuInit) { RET(c, CUDA_ERROR_NO_DEVICE, 1); }
SHIM(cuDeviceGetCount) { if (ARG(c, 0)) P32(ARG(c, 0), 0); RET(c, CUDA_ERROR_NO_DEVICE, 1); }
SHIM(cuDeviceGet) { RET(c, CUDA_ERROR_NO_DEVICE, 2); }
SHIM(cuDeviceComputeCapability) { RET(c, CUDA_ERROR_NO_DEVICE, 3); }

// ---- MMDevice: only endpoint-change notifications are requested ---------------------------------
static const uint8_t IID_IUnknown_[16] = {0,0,0,0,0,0,0,0,0xc0,0,0,0,0,0,0,0x46};
static const uint8_t IID_IMMDeviceEnumerator_[16] = {0xd2,0x64,0x56,0xa9,0x14,0x96,0x35,0x4f,0xa7,0x46,0xde,0x8d,0xb6,0x36,0x17,0xe6};
static void MMDE_QI(CPU *c) {
    uint32_t iid = ARG(c, 1), out = ARG(c, 2), o = COM_THIS(c);
    if (!memcmp(MEM + iid, IID_IUnknown_, 16) || !memcmp(MEM + iid, IID_IMMDeviceEnumerator_, 16)) {
        P32(o + 4, G32(o + 4) + 1); P32(out, o); RET(c, 0, 3); return;
    }
    P32(out, 0); RET(c, 0x80004002u, 3);
}
static void MMDE_NotFound3(CPU *c) { if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, 0x80070490u /* E_NOTFOUND */, 4); }
static void MMDE_NotFound2(CPU *c) { if (ARG(c, 2)) P32(ARG(c, 2), 0); RET(c, 0x80070490u, 3); }
COM_STUB_OK(MMDE_Ok1, 1)
static const ComMethod mmde_methods[] = {
    {"QueryInterface", MMDE_QI, 2}, {"AddRef", com_AddRef, 0}, {"Release", com_Release, 0},
    {"EnumAudioEndpoints", MMDE_NotFound3, 3}, {"GetDefaultAudioEndpoint", MMDE_NotFound3, 3},
    {"GetDevice", MMDE_NotFound2, 2}, {"RegisterEndpointNotificationCallback", MMDE_Ok1, 1},
    {"UnregisterEndpointNotificationCallback", MMDE_Ok1, 1},
};
uint32_t mmdevice_enumerator_create(uint32_t iid) {
    if (memcmp(MEM + iid, IID_IUnknown_, 16) && memcmp(MEM + iid, IID_IMMDeviceEnumerator_, 16)) return 0;
    static uint32_t vt;
    if (!vt) vt = com_vtable("IMMDeviceEnumerator", mmde_methods, (int)(sizeof mmde_methods / sizeof *mmde_methods));
    return com_new(vt, 0);
}

// ---- user32 (wide): windows and message queues are in windows.c --------------------------------
SHIM(SetWindowTextW) { RET(c, 1, 2); }
SHIM(SetDlgItemTextW) { RET(c, 1, 3); }
SHIM(IsIconic) { RET(c, 0, 1); }
SHIM(GetTopWindow) { RET(c, 0, 1); }
static int curtrace(const char *n){static int on=-1;static char seen[16][24];static int cnt[16];if(on<0)on=getenv("AO_TRACE_CURSOR")!=NULL;if(!on)return 0;for(int i=0;i<16;i++){if(!seen[i][0])snprintf(seen[i],24,"%s",n);if(!strcmp(seen[i],n))return ++cnt[i]<=40;}return 0;}
SHIM(GetCapture) { RET(c, 0, 0); }
SHIM(SetCapture) { if(curtrace("SetCapture"))fprintf(stderr,"[cursor] SetCapture\n"); RET(c, 0, 1); }
SHIM(ReleaseCapture) { RET(c, 1, 0); }
SHIM(SetFocus) { RET(c, FAKE_HWND, 1); }
SHIM(SetActiveWindow) { RET(c, FAKE_HWND, 1); }
int curtrace_w(void){static int on=-1;if(on<0)on=getenv("AO_TRACE_CURSOR")!=NULL;return on;}
SHIM(SetCursor) { if(curtrace("SetCursor"))fprintf(stderr,"[cursor] SetCursor(%#x) from %#x\n",ARG(c,0),G32(REG(c,R_ESP))); RET(c, 0, 1); }
SHIM(SetCursorPos) { if(curtrace("SetCursorPos"))fprintf(stderr,"[cursor] SetCursorPos(%d,%d)\n",ARG(c,0),ARG(c,1)); RET(c, 1, 2); }
SHIM(ClipCursor) { if(curtrace("ClipCursor"))fprintf(stderr,"[cursor] ClipCursor(%#x)\n",ARG(c,0)); RET(c, 1, 1); }
SHIM(ClientToScreen) { RET(c, 1, 2); }
SHIM(ScreenToClient) { if(curtrace("ScreenToClient"))fprintf(stderr,"[cursor] ScreenToClient from %#x\n",G32(REG(c,R_ESP))); RET(c, 1, 2); }
SHIM(MapWindowPoints) { RET(c, 0, 4); }
SHIM(InvalidateRect) { RET(c, 1, 3); }
SHIM(RegisterHotKey) { RET(c, 1, 4); }
SHIM(UnregisterHotKey) { RET(c, 1, 2); }
SHIM(EndDialog) { RET(c, 1, 2); }
SHIM(DrawStateW) { RET(c, 1, 10); }
SHIM(LoadCursorW) { RET(c, 0x00020002, 2); }
SHIM(LoadIconW) { RET(c, 0x00020001, 2); }
SHIM(LoadImageW) { RET(c, 0x00020003, 6); }
SHIM(SetWindowsHookExW) { RET(c, 0x00030001, 4); }
SHIM(RegisterDeviceNotificationW) { RET(c, 0x00080001, 3); }
SHIM(UnregisterDeviceNotification) { RET(c, 1, 1); }
SHIM(GetWindowThreadProcessId) { if (ARG(c, 1)) P32(ARG(c, 1), (uint32_t)getpid()); RET(c, 1, 2); }
static void put_rect(uint32_t r, uint32_t l, uint32_t t, uint32_t rr, uint32_t b) { P32(r, l); P32(r + 4, t); P32(r + 8, rr); P32(r + 12, b); }
SHIM(GetWindowRect) { put_rect(ARG(c, 1), 0, 0, ao_client_width(), ao_client_height()); RET(c, 1, 2); }
SHIM(GetClipCursor) { put_rect(ARG(c, 0), 0, 0, ao_display_width(), ao_display_height()); RET(c, 1, 1); }
SHIM(GetCursorInfo) {
    uint32_t p = ARG(c, 0);
    P32(p + 4, 1 /* CURSOR_SHOWING */); P32(p + 8, 0x00020002); P32(p + 12, ao_client_width() / 2); P32(p + 16, ao_client_height() / 2);
    RET(c, 1, 1);
}
SHIM(GetWindowPlacement) {
    uint32_t p = ARG(c, 1);
    memset(MEM + p + 4, 0, 40); P32(p + 8, 1 /* SW_SHOWNORMAL */);
    put_rect(p + 28, 0, 0, ao_client_width(), ao_client_height());
    RET(c, 1, 2);
}
SHIM(SetWindowPlacement) { RET(c, 1, 2); }
SHIM(MonitorFromWindow) { RET(c, 0x00070001, 2); }
SHIM(GetMonitorInfoW) {
    uint32_t p = ARG(c, 1), sz = G32(p);
    put_rect(p + 4, 0, 0, ao_display_width(), ao_display_height());
    put_rect(p + 20, 0, 0, ao_display_width(), ao_display_height());
    P32(p + 36, 1 /* MONITORINFOF_PRIMARY */);
    if (sz >= 104) put_w(p + 40, "\\\\.\\DISPLAY1", 32);
    RET(c, 1, 2);
}
// Display modes: the current desktop mode plus common 16:9 / 16:10 modes up to it (60 Hz, 32 bpp).
static int display_mode(int i, uint32_t *w, uint32_t *h) {
    static const uint32_t m[][2] = {{1280, 720}, {1280, 800}, {1440, 900}, {1600, 900}, {1680, 1050},
                                    {1920, 1080}, {1920, 1200}, {2560, 1440}, {2560, 1600}, {3840, 2160}};
    uint32_t dw = ao_display_width(), dh = ao_display_height();
    int n = 0;
    for (size_t k = 0; k < sizeof m / sizeof *m; k++) {
        if (m[k][0] > dw || m[k][1] > dh || (m[k][0] == dw && m[k][1] == dh)) continue;
        if (n++ == i) { *w = m[k][0]; *h = m[k][1]; return 1; }
    }
    if (n == i) { *w = dw; *h = dh; return 1; }
    return 0;
}
SHIM(EnumDisplaySettingsW) {
    int32_t i = (int32_t)ARG(c, 1); uint32_t dm = ARG(c, 2), w, h;
    if (i == -1 || i == -2) { w = ao_display_width(); h = ao_display_height(); }
    else if (!display_mode(i, &w, &h)) { RET(c, 0, 3); return; }
    memset(MEM + dm + 72, 0, 220 - 72);          // keep dmDeviceName..dmDriverExtra (caller sets dmSize)
    P32(dm + 72, 0x5C0000u);                      // DM_BITSPERPEL | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY
    P32(dm + 168, 32); P32(dm + 172, w); P32(dm + 176, h); P32(dm + 184, 60);
    RET(c, 1, 3);
}
SHIM(EnumDisplayDevicesW) { RET(c, 0, 4); }
SHIM(SystemParametersInfoW) {
    if (ARG(c, 0) == 0x30 /* SPI_GETWORKAREA */ && ARG(c, 2)) put_rect(ARG(c, 2), 0, 0, ao_display_width(), ao_display_height());
    RET(c, 1, 4);
}
SHIM(OpenClipboard) { RET(c, 0, 1); }
SHIM(EmptyClipboard) { RET(c, 1, 0); }
SHIM(CloseClipboard) { RET(c, 1, 0); }
SHIM(GetClipboardData) { RET(c, 0, 1); }
SHIM(SetClipboardData) { RET(c, 0, 2); }
SHIM(BeginPaint) { memset(MEM + ARG(c, 1), 0, 64); P32(ARG(c, 1), 0x00090001); RET(c, 0x00090001, 2); }
SHIM(EndPaint) { RET(c, 1, 2); }
SHIM(MessageBoxW) {
    char text[512] = "", cap[128] = "";
    if (ARG(c, 1)) w2a(ARG(c, 1), text, sizeof text);
    if (ARG(c, 2)) w2a(ARG(c, 2), cap, sizeof cap);
    uint32_t type = ARG(c, 3) & 0xF;
    // Yes/No prompts (e.g. "start in safe mode?") take the conservative answer: No.
    uint32_t r = (type == 3 || type == 4) ? 7 /* IDNO */ : 1 /* IDOK */;
    fprintf(stderr, "[origins] MessageBoxW \"%s\": %s -> %u\n", cap, text, r);
    RET(c, r, 4);
}
SHIM(DialogBoxParamW) { fprintf(stderr, "[origins] DialogBoxParamW(template %#x) -> IDOK\n", ARG(c, 1)); RET(c, 1, 5); }
// wsprintfW (cdecl, varargs): %[-][0][width](d|i|u|x|X|c|s|S|%) as UE3 uses it for small labels.
SHIM(wsprintfW) {
    uint32_t out = ARG(c, 0), f = ARG(c, 1);
    int ai = 2; uint32_t n = 0; char tmp[64];
    for (;; f += 2) {
        uint16_t ch = gw(f);
        if (!ch) break;
        if (ch != '%') { memcpy(MEM + out + 2 * n++, &ch, 2); continue; }
        f += 2; ch = gw(f);
        int left = 0, zero = 0, width = 0;
        if (ch == '-') { left = 1; f += 2; ch = gw(f); }
        if (ch == '0') { zero = 1; f += 2; ch = gw(f); }
        while (ch >= '0' && ch <= '9') { width = width * 10 + (ch - '0'); f += 2; ch = gw(f); }
        if (ch == 'l' || ch == 'h') { f += 2; ch = gw(f); }
        tmp[0] = 0;
        uint32_t v = ch == '%' ? 0 : ARG(c, ai++);
        switch (ch) {
        case 'd': case 'i': snprintf(tmp, sizeof tmp, "%d", (int32_t)v); break;
        case 'u': snprintf(tmp, sizeof tmp, "%u", v); break;
        case 'x': snprintf(tmp, sizeof tmp, "%x", v); break;
        case 'X': snprintf(tmp, sizeof tmp, "%X", v); break;
        case 'c': tmp[0] = (char)v; tmp[1] = 0; break;
        case '%': tmp[0] = '%'; tmp[1] = 0; break;
        case 's': if (v) w2a(v, tmp, sizeof tmp); break;
        case 'S': if (v) snprintf(tmp, sizeof tmp, "%s", GSTR(v)); break;
        default: break;
        }
        int len = (int)strlen(tmp), pad = width > len ? width - len : 0;
        if (!left) while (pad-- > 0) { uint16_t p = zero ? '0' : ' '; memcpy(MEM + out + 2 * n++, &p, 2); }
        for (int k = 0; k < len; k++) { uint16_t p = (uint8_t)tmp[k]; memcpy(MEM + out + 2 * n++, &p, 2); }
        if (left) while (pad-- > 0) { uint16_t p = ' '; memcpy(MEM + out + 2 * n++, &p, 2); }
    }
    uint16_t z = 0; memcpy(MEM + out + 2 * n, &z, 2);
    RET(c, n, 0);
}

// ---- gdi32 (splash screen / dialogs only) -------------------------------------------------------
SHIM(CreateBitmap) { RET(c, 0x00040010, 5); }
SHIM(CreateSolidBrush) { RET(c, 0x00040011, 1); }
SHIM(CreateFontIndirectW) { RET(c, 0x00040012, 1); }
SHIM(CreateCompatibleDC) { RET(c, 0x00040013, 1); }
SHIM(SelectObject) { RET(c, 0x00040001, 2); }
SHIM(DeleteObject) { RET(c, 1, 1); }
SHIM(TextOutW) { RET(c, 1, 5); }
SHIM(SetTextColor) { RET(c, 0, 2); }
SHIM(SetBkColor) { RET(c, 0, 2); }
SHIM(SetBkMode) { RET(c, 1, 2); }
SHIM(GetObjectW) { RET(c, 0, 3); }
SHIM(GetTextExtentPoint32W) { P32(ARG(c, 3), 8 * ARG(c, 2)); P32(ARG(c, 3) + 4, 16); RET(c, 1, 4); }

// ---- kernel32 -----------------------------------------------------------------------------------
static int ncpu(void) { int n = 0; size_t sz = sizeof n; sysctlbyname("hw.perflevel0.logicalcpu", &n, &sz, NULL, 0); return n > 0 ? n : 4; }
SHIM(GetProcessAffinityMask) {
    int n = ncpu(); if (n > 31) n = 31;
    uint32_t m = (1u << n) - 1;
    if (ARG(c, 1)) P32(ARG(c, 1), m);
    if (ARG(c, 2)) P32(ARG(c, 2), m);
    RET(c, 1, 3);
}
SHIM(SetProcessAffinityMask) { RET(c, 1, 2); }
SHIM(GetThreadPriority) { RET(c, 0, 1); }
SHIM(GetPriorityClass) { RET(c, 0x20 /* NORMAL_PRIORITY_CLASS */, 1); }
SHIM(SetErrorMode) { RET(c, 0, 1); }
SHIM(HeapSetInformation) { RET(c, 1, 4); }
SHIM(HeapQueryInformation) { RET(c, 0, 5); }
SHIM(HeapValidate) { RET(c, 1, 3); }
SHIM(HeapCompact) { RET(c, 0, 2); }
SHIM(HeapWalk) { SETERR(259 /* ERROR_NO_MORE_ITEMS */); RET(c, 0, 2); }
SHIM(SetCriticalSectionSpinCount) { RET(c, 0, 2); }
SHIM(SetDllDirectoryW) { RET(c, 1, 1); }
SHIM(GetProcessId) { RET(c, (uint32_t)getpid(), 1); }
SHIM(OpenProcess) { SETERR(5); RET(c, 0, 3); }
SHIM(GetExitCodeProcess) { RET(c, 0, 2); }
SHIM(TerminateThread) { fprintf(stderr, "[origins] TerminateThread(%#x) ignored\n", ARG(c, 0)); RET(c, 1, 2); }
SHIM(SwitchToThread) { sched_yield(); RET(c, 1, 0); }
SHIM(GetThreadTimes) { for (int i = 1; i <= 4; i++) if (ARG(c, i)) { P32(ARG(c, i), 0); P32(ARG(c, i) + 4, 0); } RET(c, 1, 5); }
SHIM(VirtualProtect) { if (ARG(c, 3)) P32(ARG(c, 3), 4 /* PAGE_READWRITE */); RET(c, 1, 4); }
SHIM(CancelIo) { RET(c, 1, 1); }
SHIM(CreateNamedPipeA) { SETERR(50); RET(c, 0xFFFFFFFFu, 8); }
SHIM(ConnectNamedPipe) { RET(c, 0, 2); }
SHIM(DisconnectNamedPipe) { RET(c, 0, 1); }
SHIM(CreateFileMappingA) { SETERR(5); RET(c, 0, 6); }
SHIM(OpenFileMappingA) { SETERR(2); RET(c, 0, 3); }
SHIM(MapViewOfFile) { RET(c, 0, 5); }
SHIM(UnmapViewOfFile) { RET(c, 1, 1); }
SHIM(GetEnvironmentVariableA) { SETERR(203 /* ERROR_ENVVAR_NOT_FOUND */); RET(c, 0, 3); }
SHIM(ExpandEnvironmentStringsA) {
    const char *s = GSTR(ARG(c, 0)); uint32_t dst = ARG(c, 1), cap = ARG(c, 2), n = (uint32_t)strlen(s) + 1;
    if (dst && cap >= n) memcpy(MEM + dst, s, n);
    RET(c, n, 3);
}
SHIM(GetComputerNameW) { put_w(ARG(c, 0), "ORIGINS-MAC", G32(ARG(c, 1))); P32(ARG(c, 1), 11); RET(c, 1, 2); }
SHIM(GetVersionExW) {       // Windows 7 SP1, the newest OS the 2013 build targets
    uint32_t v = ARG(c, 0), sz = G32(v);
    P32(v + 4, 6); P32(v + 8, 1); P32(v + 12, 7601); P32(v + 16, 2);
    put_w(v + 20, "Service Pack 1", 128);
    if (sz >= 284) { memcpy(MEM + v + 276, "\x01\x00\x00\x00", 4); MEM[v + 280] = 0; MEM[v + 281] = 0; MEM[v + 282] = 1; MEM[v + 283] = 0; }
    RET(c, 1, 1);
}
SHIM(FormatMessageW) {
    uint32_t buf = ARG(c, 4);
    if (!(ARG(c, 0) & 0x100) && buf) put_w(buf, "error", ARG(c, 5));
    RET(c, 5, 7);
}
SHIM(lstrlenA) { RET(c, ARG(c, 0) ? (uint32_t)strlen(GSTR(ARG(c, 0))) : 0, 1); }
SHIM(lstrlenW) { RET(c, ARG(c, 0) ? wlen(ARG(c, 0)) : 0, 1); }
SHIM(SetCurrentDirectoryA) { RET(c, 1, 1); }
SHIM(SetCurrentDirectoryW) { RET(c, 1, 1); }
SHIM(GetLogicalDrives) { RET(c, 4 /* C: */, 0); }
SHIM(GetDiskFreeSpaceA) {
    uint32_t v[4] = {8, 512, 0x00FFFFFF, 0x00FFFFFF};   // sectors/cluster, bytes/sector, free, total
    for (int i = 0; i < 4; i++) if (ARG(c, 1 + i)) P32(ARG(c, 1 + i), v[i]);
    RET(c, 1, 5);
}
SHIM(GetTempPathW) {
    const char *p = "C:\\Games\\ArkhamOrigins\\UserDocuments\\Temp\\";
    char host[1024]; host_path("C:\\Games\\ArkhamOrigins\\UserDocuments\\Temp", host, sizeof host); mkdir(host, 0755);
    uint32_t n = (uint32_t)strlen(p);
    if (ARG(c, 0) > n) put_w(ARG(c, 1), p, ARG(c, 0));
    RET(c, ARG(c, 0) > n ? n : n + 1, 2);
}
SHIM(Beep) { RET(c, 1, 2); }
SHIM(SetLocalTime) { SETERR(5); RET(c, 0, 1); }
SHIM(LockFile) { RET(c, 1, 5); }
SHIM(UnlockFile) { RET(c, 1, 5); }
SHIM(FatalAppExitA) { fprintf(stderr, "[origins] FatalAppExit: %s\n", GSTR(ARG(c, 1)) ? GSTR(ARG(c, 1)) : ""); exit(3); }
SHIM(RtlCaptureStackBackTrace) { RET(c, 0, 4); }
SHIM(RtlCaptureContext) { memset(MEM + ARG(c, 0) + 4, 0, 712); RET(c, 0, 1); }
SHIM(GlobalAlloc) { uint32_t p = gmalloc(ARG(c, 1) ? ARG(c, 1) : 1); if (p && (ARG(c, 0) & 0x40)) memset(MEM + p, 0, ARG(c, 1)); RET(c, p, 2); }
SHIM(GlobalLock) { RET(c, ARG(c, 0), 1); }
SHIM(GlobalUnlock) { RET(c, 1, 1); }
SHIM(CreateTimerQueue) { RET(c, 0x000A0001, 0); }
SHIM(CreateTimerQueueTimer) { fprintf(stderr, "[origins] CreateTimerQueueTimer -> unsupported\n"); SETERR(50); RET(c, 0, 7); }
SHIM(DeleteTimerQueueTimer) { RET(c, 1, 3); }
SHIM(AllocConsole) { RET(c, 0, 0); }
SHIM(FreeConsole) { RET(c, 1, 0); }
SHIM(GetConsoleWindow) { RET(c, 0, 0); }
SHIM(SetConsoleScreenBufferSize) { RET(c, 1, 2); }
SHIM(SetConsoleTextAttribute) { RET(c, 1, 2); }
SHIM(SetConsoleTitleW) { RET(c, 1, 1); }
// W -> A forwards to the reference sync shims (names are used for single-instance checks).
SHIM(CreateMutexW) { forward_w2a(c, "CreateMutexA", 3, 2); }
SHIM(CreateSemaphoreW) { forward(c, "CreateSemaphoreA", 4); }
SHIM(OpenEventW) { forward_w2a(c, "OpenEventA", 3, 2); }
SHIM(WaitForMultipleObjectsEx) { forward(c, "WaitForMultipleObjects", 5); }

// Interlocked singly-linked lists (PhysX/APEX, ConcRT). SLIST_HEADER = {Next, Depth:16, Sequence:16};
// every access goes through these calls, so one host lock makes them atomic.
static pthread_mutex_t slist_lock = PTHREAD_MUTEX_INITIALIZER;
SHIM(InterlockedPushEntrySList) {
    uint32_t h = ARG(c, 0), e = ARG(c, 1);
    pthread_mutex_lock(&slist_lock);
    uint32_t old = G32(h); P32(e, old); P32(h, e);
    uint32_t ds = G32(h + 4); P32(h + 4, ((ds & 0xFFFF) + 1) | (((ds >> 16) + 1) << 16));
    pthread_mutex_unlock(&slist_lock);
    RET(c, old, 2);
}
SHIM(InterlockedPopEntrySList) {
    uint32_t h = ARG(c, 0);
    pthread_mutex_lock(&slist_lock);
    uint32_t e = G32(h);
    if (e) { P32(h, G32(e)); uint32_t ds = G32(h + 4); P32(h + 4, ((ds & 0xFFFF) - 1) | (((ds >> 16) + 1) << 16)); }
    pthread_mutex_unlock(&slist_lock);
    RET(c, e, 1);
}
SHIM(InterlockedFlushSList) {
    uint32_t h = ARG(c, 0);
    pthread_mutex_lock(&slist_lock);
    uint32_t e = G32(h); P32(h, 0); P32(h + 4, G32(h + 4) & 0xFFFF0000u);
    pthread_mutex_unlock(&slist_lock);
    RET(c, e, 1);
}
SHIM(QueryDepthSList) { pthread_mutex_lock(&slist_lock); uint32_t d = G32(ARG(c, 0) + 4) & 0xFFFF; pthread_mutex_unlock(&slist_lock); RET(c, d, 1); }

// Slim reader/writer locks (common.dll's std::mutex / shared_mutex). An SRWLOCK is one zero-initialised
// pointer in guest memory with no init call, so each guest address maps to a host rwlock on first use.
typedef struct SrwEntry { uint32_t addr; pthread_rwlock_t lk; struct SrwEntry *next; } SrwEntry;
static SrwEntry *srw_tab[1024];
static pthread_mutex_t srw_tab_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_rwlock_t *srw_get(uint32_t a) {
    unsigned h = (a >> 2) & 1023;
    pthread_mutex_lock(&srw_tab_lock);
    SrwEntry *e = srw_tab[h];
    while (e && e->addr != a) e = e->next;
    if (!e) { e = calloc(1, sizeof *e); e->addr = a; pthread_rwlock_init(&e->lk, NULL); e->next = srw_tab[h]; srw_tab[h] = e; }
    pthread_mutex_unlock(&srw_tab_lock);
    return &e->lk;
}
SHIM(InitializeSRWLock) { P32(ARG(c, 0), 0); srw_get(ARG(c, 0)); RET(c, 0, 1); }
SHIM(AcquireSRWLockExclusive) { pthread_rwlock_wrlock(srw_get(ARG(c, 0))); RET(c, 0, 1); }
SHIM(AcquireSRWLockShared) { pthread_rwlock_rdlock(srw_get(ARG(c, 0))); RET(c, 0, 1); }
SHIM(ReleaseSRWLockExclusive) { pthread_rwlock_unlock(srw_get(ARG(c, 0))); RET(c, 0, 1); }
SHIM(ReleaseSRWLockShared) { pthread_rwlock_unlock(srw_get(ARG(c, 0))); RET(c, 0, 1); }
SHIM(TryAcquireSRWLockExclusive) { RET(c, pthread_rwlock_trywrlock(srw_get(ARG(c, 0))) == 0, 1); }
SHIM(TryAcquireSRWLockShared) { RET(c, pthread_rwlock_tryrdlock(srw_get(ARG(c, 0))) == 0, 1); }
SHIM(AreFileApisANSI) { RET(c, 1, 0); }
SHIM(GetNumaHighestNodeNumber) { if (ARG(c, 0)) P32(ARG(c, 0), 0); RET(c, 1, 1); }
// One SYSTEM_LOGICAL_PROCESSOR_INFORMATION (24 bytes) per performance core: RelationProcessorCore.
SHIM(GetLogicalProcessorInformation) {
    int n = ncpu(); if (n > 32) n = 32;
    uint32_t buf = ARG(c, 0), lenp = ARG(c, 1), need = 24u * (uint32_t)n;
    if (!lenp) { SETERR(87); RET(c, 0, 2); return; }
    if (G32(lenp) < need || !buf) { P32(lenp, need); SETERR(122 /* ERROR_INSUFFICIENT_BUFFER */); RET(c, 0, 2); return; }
    memset(MEM + buf, 0, need);
    for (int i = 0; i < n; i++) P32(buf + 24u * (uint32_t)i, 1u << i);   // ProcessorMask; Relationship 0 = core
    P32(lenp, need);
    RET(c, 1, 2);
}

// Resources: walk the module's .rsrc directory in guest memory. Names/types are integer IDs or UTF-16.
static uint32_t rsrc_find(uint32_t base, uint32_t dir, uint32_t root, uint32_t key) {
    uint16_t named = gw(dir + 12), ids = gw(dir + 14);
    for (uint32_t i = 0; i < (uint32_t)named + ids; i++) {
        uint32_t e = dir + 16 + 8 * i, name = G32(e), off = G32(e + 4);
        int match;
        if (key < 0x10000) match = !(name & 0x80000000u) && name == key;
        else {
            if (!(name & 0x80000000u)) continue;
            uint32_t s = root + (name & 0x7FFFFFFFu); uint16_t len = gw(s);
            match = wlen(key) == len;
            for (uint32_t k = 0; match && k < len; k++) {
                uint16_t a = gw(s + 2 + 2 * k), b = gw(key + 2 * k);
                if (a >= 'a' && a <= 'z') a -= 32;
                if (b >= 'a' && b <= 'z') b -= 32;
                match = a == b;
            }
        }
        if (match) return off;
    }
    (void)base;
    return 0xFFFFFFFFu;
}
SHIM(FindResourceW) {
    uint32_t base = ARG(c, 0) ? ARG(c, 0) : host_image_base;
    uint32_t pe = base + G32(base + 0x3C), rva = G32(pe + 24 + 96 + 2 * 8);
    if (!rva) { SETERR(1812); RET(c, 0, 3); return; }
    uint32_t root = base + rva, d = root;
    uint32_t keys[3] = {ARG(c, 2), ARG(c, 1), 0xFFFFFFFFu};    // type, name, first language
    for (int lvl = 0; lvl < 3; lvl++) {
        uint32_t off;
        if (lvl == 2) { if (gw(d + 12) + gw(d + 14) == 0) break; off = G32(d + 16 + 4); }
        else off = rsrc_find(base, d, root, keys[lvl]);
        if (off == 0xFFFFFFFFu) { SETERR(1813); RET(c, 0, 3); return; }
        if (off & 0x80000000u) d = root + (off & 0x7FFFFFFFu);
        else { RET(c, root + off, 3); return; }   // IMAGE_RESOURCE_DATA_ENTRY
    }
    SETERR(1813); RET(c, 0, 3);
}
SHIM(LoadResource) {
    uint32_t base = ARG(c, 0) ? ARG(c, 0) : host_image_base, e = ARG(c, 1);
    RET(c, e ? base + G32(e) : 0, 2);
}
SHIM(SizeofResource) { RET(c, ARG(c, 1) ? G32(ARG(c, 1) + 4) : 0, 2); }
SHIM(LockResource) { RET(c, ARG(c, 0), 1); }

static void fmt_now(uint32_t out, uint32_t cap, const char *fmt) {
    time_t t = time(NULL); struct tm tm; localtime_r(&t, &tm);
    char s[64]; strftime(s, sizeof s, fmt, &tm); put_w(out, s, cap);
}
SHIM(GetTimeFormatW) { uint32_t cap = ARG(c, 5); if (cap) fmt_now(ARG(c, 4), cap, "%H:%M:%S"); RET(c, 9, 6); }
SHIM(GetDateFormatW) { uint32_t cap = ARG(c, 5); if (cap) fmt_now(ARG(c, 4), cap, "%m/%d/%Y"); RET(c, 11, 6); }

// ---- advapi32 / shell32 / ole32 / oleaut32 / version / winmm ----------------------------------------
SHIM(CryptAcquireContextA) { if (ARG(c, 0)) P32(ARG(c, 0), 0x000B0001); RET(c, 1, 5); }
SHIM(CryptGenRandom) { arc4random_buf(MEM + ARG(c, 2), ARG(c, 1)); RET(c, 1, 3); }
SHIM(CryptReleaseContext) { RET(c, 1, 2); }
SHIM(GetUserNameW) { put_w(ARG(c, 0), "Player", G32(ARG(c, 1))); P32(ARG(c, 1), 7); RET(c, 1, 2); }
SHIM(SHGetFolderPathW) {
    uint32_t csidl = ARG(c, 1) & 0xFFu;
    const char *ud = "C:\\Games\\ArkhamOrigins\\UserDocuments";
    char win[256], host[1024];
    if (csidl == 0x1c || csidl == 0x1a || csidl == 0x23) snprintf(win, sizeof win, "%s\\LocalAppData", ud);
    else snprintf(win, sizeof win, "%s", ud);
    host_path(ud, host, sizeof host); mkdir(host, 0755);
    host_path(win, host, sizeof host); mkdir(host, 0755);
    put_w(ARG(c, 4), win, 260);
    RET(c, 0, 5);
}
SHIM(ShellExecuteW) { fprintf(stderr, "[origins] ShellExecuteW -> not launched\n"); RET(c, 0, 6); }
SHIM(CoCreateGuid) { arc4random_buf(MEM + ARG(c, 0), 16); RET(c, 0, 1); }
SHIM(StringFromGUID2) {
    uint32_t g = ARG(c, 0), out = ARG(c, 1), cap = ARG(c, 2);
    if (cap < 39) { RET(c, 0, 3); return; }
    uint8_t *b = MEM + g; char s[40];
    snprintf(s, sizeof s, "{%08X-%04X-%04X-%02X%02X-%02X%02X%02X%02X%02X%02X}", G32(g), gw(g + 4), gw(g + 6),
             b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
    put_w(out, s, cap);
    RET(c, 39, 3);
}
SHIM(CoSetProxyBlanket) { RET(c, 0, 8); }
SHIM(SysAllocString) {
    uint32_t s = ARG(c, 0); if (!s) { RET(c, 0, 1); return; }
    uint32_t n = wlen(s), p = gmalloc(4 + 2 * n + 2);
    P32(p, 2 * n); memcpy(MEM + p + 4, MEM + s, 2 * n + 2);
    RET(c, p + 4, 1);
}
SHIM(SysFreeString) { if (ARG(c, 0)) gfree(ARG(c, 0) - 4); RET(c, 0, 1); }
SHIM(GetFileVersionInfoSizeW) { if (ARG(c, 1)) P32(ARG(c, 1), 0); SETERR(1813); RET(c, 0, 2); }
SHIM(GetFileVersionInfoW) { SETERR(1813); RET(c, 0, 4); }
SHIM(VerQueryValueW) { if (ARG(c, 2)) P32(ARG(c, 2), 0); if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, 0, 4); }
SHIM(timeBeginPeriod) { RET(c, 0, 1); }

// ---- small system DLLs --------------------------------------------------------------------------
SHIM(GetAdaptersInfo) { if (ARG(c, 1)) P32(ARG(c, 1), 0); RET(c, 232 /* ERROR_NO_DATA */, 2); }
SHIM(CallNtPowerInformation) { RET(c, 0xC0000022u /* STATUS_ACCESS_DENIED */, 5); }
SHIM(WTSRegisterSessionNotification) { RET(c, 1, 2); }
SHIM(WTSUnRegisterSessionNotification) { RET(c, 1, 1); }
SHIM(ImmGetContext) { RET(c, 0, 1); }
SHIM(ImmReleaseContext) { RET(c, 1, 2); }
SHIM(ImmCreateContext) { RET(c, 0x000C0001, 0); }
SHIM(ImmDestroyContext) { RET(c, 1, 1); }
SHIM(ImmAssociateContext) { RET(c, 0, 2); }
SHIM(ImmGetCompositionStringW) { RET(c, 0, 4); }
SHIM(ReportFault) { RET(c, 0, 2); }
// dbghelp: symbol lookup is unavailable; UE3 then logs raw addresses in its crash handler.
SHIM(SymSetOptions) { RET(c, ARG(c, 0), 1); }
SHIM(SymGetOptions) { RET(c, 0, 0); }
SHIM(SymInitialize) { RET(c, 0, 3); }
SHIM(SymSetSearchPath) { RET(c, 0, 2); }
SHIM(SymLoadModule64) { SETREG(c, R_EDX, 0); RET(c, 0, 7); }
SHIM(SymGetModuleInfo64) { RET(c, 0, 4); }
SHIM(SymGetLineFromAddr64) { RET(c, 0, 5); }
SHIM(SymGetSymFromAddr64) { RET(c, 0, 5); }
SHIM(SymGetModuleBase64) { SETREG(c, R_EDX, 0); RET(c, 0, 3); }
SHIM(SymFunctionTableAccess64) { RET(c, 0, 3); }
SHIM(StackWalk64) { RET(c, 0, 9); }
SHIM(MiniDumpWriteDump) { RET(c, 0, 7); }

// ---- msvcp100: three helpers the EXE imports (the rest of the C++ runtime is inlined) --------------
SHIM(msvcp_Orphan_all) { RET(c, 0, 0); }                                     // thiscall, no args
SHIM(msvcp_Xlength_error) { fprintf(stderr, "[origins] std::length_error: %s\n", GSTR(ARG(c, 0)) ? GSTR(ARG(c, 0)) : ""); rt_trap(c, TRAP_UNSUPPORTED, G32(REG(c, R_ESP))); }
SHIM(msvcp_Xout_of_range) { fprintf(stderr, "[origins] std::out_of_range: %s\n", GSTR(ARG(c, 0)) ? GSTR(ARG(c, 0)) : ""); rt_trap(c, TRAP_UNSUPPORTED, G32(REG(c, R_ESP))); }

#define N(name, fn) { name, fn##_ },
SHIM_TABLE(origins_shims,
    // D3D10/11, DXGI, compilers, D3DX, D3DPERF
    E(D3D10PreprocessShader) E(DwmSetWindowAttribute)
    E(D3DCompile) E(D3DReflect) E(D3DStripShader) E(D3DPreprocess) E(D3DX11CompileFromMemory) E(D3DX11CheckVersion)
    E(D3DPERF_BeginEvent) E(D3DPERF_EndEvent) E(D3DXDebugMute) E(D3DXCheckVersion) E(D3DXGetShaderConstantTableEx)
    E(D3DXPreprocessShader) E(D3DXDisassembleShader)
    // NVIDIA GameWorks
    GF("?GFSDK_SSAO_CreateContext@@YA?AW4GFSDK_SSAO_Status@@PAUID3D11Device@@PAPAVGFSDK_SSAO_Context@@I@Z")
    GF("?NVSDK_DOF_D3D11_Initialize@@YA?AW4NVSDK_DOF_Status@@PAUID3D11Device@@_N1@Z")
    GF("?NVSDK_DOF_D3D11_SetBokehParameters@@YA?AW4NVSDK_DOF_Status@@MMMMMMMMMMM@Z")
    GF("?NVSDK_DOF_D3D11_SetParameters@@YA?AW4NVSDK_DOF_Status@@MMMMMMMM@Z")
    GF("?NVSDK_DOF_D3D11_ReleaseSwapChain@@YA?AW4NVSDK_DOF_Status@@XZ")
    GF("?NVSDK_DOF_D3D11_SetBokehShape@@YA?AW4NVSDK_DOF_Status@@W4NVSDK_DOF_BokehShape@@@Z")
    GF("?NVSDK_DOF_D3D11_RenderDOF@@YA?AW4NVSDK_DOF_Status@@PAUID3D11DeviceContext@@PAUID3D11ShaderResourceView@@1PAUID3D11RenderTargetView@@HH@Z")
    GF("?NV_ShadowLib_GetVersion@@YA?AW4NV_ShadowLib_Status@@PAM@Z")
    GF("?NV_ShadowLib_AddBuffer@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAUNV_ShadowLib_BufferDesc@@PAPAI@Z")
    GF("?NV_ShadowLib_RemoveBuffer@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAPAI@Z")
    GF("?NV_ShadowLib_ClearBuffer@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAI@Z")
    GF("?NV_ShadowLib_FinalizeBuffer@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAIPAPAUID3D11ShaderResourceView@@@Z")
    GF("?NV_ShadowLib_DevModeClearMapRegion@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAUID3D11RenderTargetView@@Ugfsdk_float2@@2@Z")
    GF("?NV_ShadowLib_RenderBufferUsingExternalMap@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAUNV_ShadowLib_ExternalMapDesc@@PAUID3D11ShaderResourceView@@PAIPAUNV_ShadowLib_BufferRenderParams@@@Z")
    GF("?NV_ShadowLib_OpenDX@@YA?AW4NV_ShadowLib_Status@@MQIAUNV_ShadowLib_Ctx@@QIAUID3D11Device@@QIAUID3D11DeviceContext@@PAUgfsdk_new_delete_t@@@Z")
    GF("?NV_ShadowLib_CloseDX@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@@Z")
    GF("?NV_ShadowLib_DevModeDisplayExternalMapFrustum@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAIPAUID3D11RenderTargetView@@PAUNV_ShadowLib_ExternalMapDesc@@I@Z")
    GF("?NV_ShadowLib_DevModeDisplayExternalMap@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAIPAUID3D11RenderTargetView@@PAUNV_ShadowLib_ExternalMapDesc@@PAUID3D11ShaderResourceView@@IIIM@Z")
    GF("?NV_ShadowLib_DevModeDisplayBuffer@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAIPAUID3D11RenderTargetView@@Ugfsdk_float2@@@Z")
    GF("?NV_ShadowLib_ModulateBuffer@@YA?AW4NV_ShadowLib_Status@@QIAUNV_ShadowLib_Ctx@@PAIPAUID3D11RenderTargetView@@Ugfsdk_float3@@@Z")
    GF("NV_PSM_Init") GF("NV_PSM_GetParticleShadowMapDesc")
    GF("NV_PSM_CreateParticleShadowMap") GF("NV_PSM_ClearParticleShadowMap") GF("NV_PSM_PSSetPSMShaderResource")
    GF("NV_PSM_OMSetPSMRenderTarget") GF("NV_PSM_DrawIndexed") GF("NV_PSM_ReleaseParticleShadowMap")
    N("NV_PSM_Uninit", GFSDKVoid)
    N("GFSDK_GSA_InitializeSDK", GSA_Initialize) N("GFSDK_GSA_RegisterOption", GSA_RegisterOption)
    N("GFSDK_GSA_GetOptionValue", GSA_GetOptionValue) N("GFSDK_GSA_SetOptionValue", GSA_SetOptionValue)
    N("GFSDK_GSA_LoadConfigFile", GSA_Ok) N("GFSDK_GSA_SaveConfigFile", GSA_Ok)
    N("GFSDK_GSA_CheckForDirtyOptions", GSA_Ok) N("GFSDK_GSA_ReleaseSDK", GFSDKVoid)
    // nvtt (thiscall)
    N("??0InputOptions@nvtt@@QAE@XZ", nvtt0) N("??1InputOptions@nvtt@@QAE@XZ", nvtt0)
    N("??0OutputOptions@nvtt@@QAE@XZ", nvtt0) N("??1OutputOptions@nvtt@@QAE@XZ", nvtt0)
    N("??0CompressionOptions@nvtt@@QAE@XZ", nvtt0) N("??1CompressionOptions@nvtt@@QAE@XZ", nvtt0)
    N("??0Compressor@nvtt@@QAE@XZ", nvtt0) N("??1Compressor@nvtt@@QAE@XZ", nvtt0)
    N("?setFormat@InputOptions@nvtt@@QAEXW4InputFormat@2@@Z", nvtt1)
    N("?setWrapMode@InputOptions@nvtt@@QAEXW4WrapMode@2@@Z", nvtt1)
    N("?setGamma@InputOptions@nvtt@@QAEXMM@Z", nvtt2)
    N("?setMipmapGeneration@InputOptions@nvtt@@QAEX_NH@Z", nvtt2)
    N("?setTextureLayout@InputOptions@nvtt@@QAEXW4TextureType@2@HHH@Z", nvtt4)
    N("?setNormalMap@InputOptions@nvtt@@QAEX_N@Z", nvtt1)
    N("?setMipmapData@InputOptions@nvtt@@QAE_NPBXHHHHH@Z", nvttFalse6)
    N("?setErrorHandler@OutputOptions@nvtt@@QAEXPAUErrorHandler@2@@Z", nvtt1)
    N("?setOutputHandler@OutputOptions@nvtt@@QAEXPAUOutputHandler@2@@Z", nvtt1)
    N("?setOutputHeader@OutputOptions@nvtt@@QAEX_N@Z", nvtt1)
    N("?setColorWeights@CompressionOptions@nvtt@@QAEXMMMM@Z", nvtt4)
    N("?setQuality@CompressionOptions@nvtt@@QAEXW4Quality@2@@Z", nvtt1)
    N("?setFormat@CompressionOptions@nvtt@@QAEXW4Format@2@@Z", nvtt1)
    N("?enableCudaAcceleration@Compressor@nvtt@@QAEX_N@Z", nvtt1)
    N("?estimateSize@Compressor@nvtt@@QBEHABUInputOptions@2@ABUCompressionOptions@2@@Z", nvttZero2)
    N("?process@Compressor@nvtt@@QBE_NABUInputOptions@2@ABUCompressionOptions@2@ABUOutputOptions@2@@Z", nvttFalse3)
    // CUDA runtime 4.1
    N("cudaGetDeviceProperties", cudaNoDevice2) N("cudaThreadSynchronize", cudaNoDevice0) E(cudaGetLastError)
    E(cudaGetErrorString) E(cudaMalloc) E(cudaMallocHost) N("cudaFree", cudaNoDevice1) N("cudaFreeHost", cudaNoDevice1)
    N("cudaMemcpy", cudaNoDevice4) N("cudaMemcpyAsync", cudaNoDevice5) N("cudaMemset", cudaNoDevice3)
    N("cudaMemcpyToSymbolAsync", cudaNoDevice6) E(cudaCreateChannelDesc) N("cudaBindTexture", cudaNoDevice5)
    N("cudaUnbindTexture", cudaNoDevice1) N("cudaConfigureCall", cudaNoDevice8) N("cudaSetupArgument", cudaNoDevice3)
    N("cudaLaunch", cudaNoDevice1) E(cudaEventCreate) N("cudaEventRecord", cudaNoDevice2) N("cudaEventQuery", cudaNoDevice1)
    N("cudaEventSynchronize", cudaNoDevice1) N("cudaEventElapsedTime", cudaNoDevice3)
    E(cuInit) E(cuDeviceGetCount) E(cuDeviceGet) E(cuDeviceComputeCapability)
    E(__cudaRegisterFatBinary) E(__cudaUnregisterFatBinary) E(__cudaRegisterFunction) E(__cudaRegisterVar) E(__cudaRegisterTexture)
    // user32
    E(SetWindowTextW) E(SetDlgItemTextW) E(IsIconic) E(GetTopWindow)
    E(GetCapture) E(SetCapture) E(ReleaseCapture) E(SetFocus) E(SetActiveWindow) E(SetCursor) E(SetCursorPos)
    E(ClipCursor) E(ClientToScreen) E(ScreenToClient) E(MapWindowPoints) E(InvalidateRect) E(RegisterHotKey)
    E(UnregisterHotKey) E(EndDialog) E(DrawStateW) E(LoadCursorW) E(LoadIconW) E(LoadImageW) E(SetWindowsHookExW)
    E(RegisterDeviceNotificationW) E(UnregisterDeviceNotification) E(GetWindowThreadProcessId) E(GetWindowRect)
    E(GetClipCursor) E(GetCursorInfo) E(GetWindowPlacement) E(SetWindowPlacement) E(MonitorFromWindow)
    E(GetMonitorInfoW) E(EnumDisplaySettingsW) E(EnumDisplayDevicesW) E(SystemParametersInfoW) E(OpenClipboard)
    E(EmptyClipboard) E(CloseClipboard) E(GetClipboardData) E(SetClipboardData) E(BeginPaint) E(EndPaint)
    E(MessageBoxW) E(DialogBoxParamW) E(wsprintfW)
    // gdi32
    E(CreateBitmap) E(CreateSolidBrush) E(CreateFontIndirectW) E(CreateCompatibleDC) E(SelectObject) E(DeleteObject)
    E(TextOutW) E(SetTextColor) E(SetBkColor) E(SetBkMode) E(GetObjectW) E(GetTextExtentPoint32W)
    // kernel32
    E(GetProcessAffinityMask) E(SetProcessAffinityMask) E(GetThreadPriority) E(GetPriorityClass) E(SetErrorMode)
    E(HeapSetInformation) E(HeapQueryInformation) E(HeapValidate) E(HeapCompact) E(HeapWalk)
    E(SetCriticalSectionSpinCount) E(SetDllDirectoryW) E(GetProcessId) E(OpenProcess) E(GetExitCodeProcess)
    E(TerminateThread) E(SwitchToThread) E(GetThreadTimes) E(VirtualProtect) E(CancelIo) E(CreateNamedPipeA)
    E(ConnectNamedPipe) E(DisconnectNamedPipe) E(CreateFileMappingA) E(OpenFileMappingA) E(MapViewOfFile)
    E(UnmapViewOfFile) E(GetEnvironmentVariableA) E(ExpandEnvironmentStringsA) E(GetComputerNameW) E(GetVersionExW)
    E(FormatMessageW) E(lstrlenA) E(lstrlenW) E(SetCurrentDirectoryA) E(SetCurrentDirectoryW) E(GetLogicalDrives)
    E(GetDiskFreeSpaceA) E(GetTempPathW) E(Beep) E(SetLocalTime) E(LockFile) E(UnlockFile) E(FatalAppExitA)
    E(RtlCaptureStackBackTrace) E(RtlCaptureContext) E(GlobalAlloc) E(GlobalLock) E(GlobalUnlock)
    E(CreateTimerQueue) E(CreateTimerQueueTimer) E(DeleteTimerQueueTimer) E(AllocConsole) E(FreeConsole)
    E(GetConsoleWindow) E(SetConsoleScreenBufferSize) E(SetConsoleTextAttribute) E(SetConsoleTitleW)
    E(CreateMutexW) E(CreateSemaphoreW) E(OpenEventW) E(WaitForMultipleObjectsEx)
    E(InitializeSRWLock) E(AcquireSRWLockExclusive) E(AcquireSRWLockShared) E(ReleaseSRWLockExclusive)
    E(ReleaseSRWLockShared) E(TryAcquireSRWLockExclusive) E(TryAcquireSRWLockShared) E(AreFileApisANSI)
    E(GetNumaHighestNodeNumber) E(GetLogicalProcessorInformation)
    E(InterlockedPushEntrySList) E(InterlockedPopEntrySList) E(InterlockedFlushSList) E(QueryDepthSList)
    E(FindResourceW) E(LoadResource) E(SizeofResource) E(LockResource) E(GetTimeFormatW) E(GetDateFormatW)
    // advapi32 / shell32 / ole32 / oleaut32 / version / winmm
    E(CryptAcquireContextA) E(CryptGenRandom) E(CryptReleaseContext) E(GetUserNameW) E(SHGetFolderPathW)
    E(ShellExecuteW) E(CoCreateGuid) E(StringFromGUID2) E(CoSetProxyBlanket)
    N("oleaut32#2", SysAllocString) N("oleaut32#6", SysFreeString)
    E(GetFileVersionInfoSizeW) E(GetFileVersionInfoW) E(VerQueryValueW) E(timeBeginPeriod)
    // iphlpapi / powrprof / wtsapi32 / imm32 / faultrep / dbghelp
    E(GetAdaptersInfo) E(CallNtPowerInformation) E(WTSRegisterSessionNotification) E(WTSUnRegisterSessionNotification)
    E(ImmGetContext) E(ImmReleaseContext) E(ImmCreateContext) E(ImmDestroyContext) E(ImmAssociateContext)
    E(ImmGetCompositionStringW) E(ReportFault)
    E(SymSetOptions) E(SymGetOptions) E(SymInitialize) E(SymSetSearchPath) E(SymLoadModule64) E(SymGetModuleInfo64)
    E(SymGetLineFromAddr64) E(SymGetSymFromAddr64) E(SymGetModuleBase64) E(SymFunctionTableAccess64)
    E(StackWalk64) E(MiniDumpWriteDump)
    // msvcp100
    N("?_Orphan_all@_Container_base0@std@@QAEXXZ", msvcp_Orphan_all)
    N("?_Xlength_error@std@@YAXPBD@Z", msvcp_Xlength_error)
    N("?_Xout_of_range@std@@YAXPBD@Z", msvcp_Xout_of_range)
)

// ---- launcher settings ----------------------------------------------------------------------------
// The GOG launcher (BmLauncher.exe) writes the chosen resolution into BmGame\Config\BmEngine.ini
// [SystemSettings] before the first start; untouched, that section says 640x480 fullscreen, and
// UE3 then draws a 640x480 viewport into a desktop-sized backbuffer. Do the launcher's job:
// ResX/ResY = ORIGINS_RES (default 1920x1080), windowed — the Mac window scales the backbuffer.
void host_path(const char *win, char *out, size_t n);
// Sets the given keys in the [SystemSettings] section of a UE3 ini; adds the section (or a missing key)
// when `add` is set. Returns 1 if the file changed.
typedef struct { const char *key; char val[32]; } IniKV;
static int ini_section_set(const char *win, const char *sec, const IniKV *kv, int nk, int add) {
    char path[1024]; host_path(win, path, sizeof path);
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    char *in = malloc((size_t)n + 1), *out = malloc((size_t)n + 64 * (size_t)nk + 64);
    if (fread(in, 1, (size_t)n, f) != (size_t)n) { fclose(f); free(in); free(out); return 0; }
    fclose(f); in[n] = 0;
    const char *eol = strstr(in, "\r\n") ? "\r\n" : "\n";
    size_t o = 0; int in_sec = 0, seen_sec = 0, have[64] = {0}, changed = 0;
    for (char *l = in;;) {
        size_t len = *l ? (strchr(l, '\n') ? (size_t)(strchr(l, '\n') - l + 1) : strlen(l)) : 0;
        int header = len && l[0] == '[';
        if ((header || !len) && in_sec && add)                 // leaving the section: add missing keys
            for (int k = 0; k < nk; k++) if (!have[k]) { o += (size_t)sprintf(out + o, "%s=%s%s", kv[k].key, kv[k].val, eol); have[k] = 1; changed = 1; }
        if (!len) break;
        if (header) { in_sec = !strncmp(l, sec, strlen(sec)); seen_sec |= in_sec; }
        int done = 0;
        if (in_sec)
            for (int k = 0; k < nk; k++) {
                size_t kl = strlen(kv[k].key), vl = strlen(kv[k].val);
                if (!strncasecmp(l, kv[k].key, kl) && l[kl] == '=') {
                    have[k] = 1; done = 1;
                    if (strncasecmp(l + kl + 1, kv[k].val, vl) || (l[kl + 1 + vl] != '\r' && l[kl + 1 + vl] != '\n')) changed = 1;
                    o += (size_t)sprintf(out + o, "%s=%s%s", kv[k].key, kv[k].val, eol);
                    break;
                }
            }
        if (!done) { memcpy(out + o, l, len); o += len; }
        l += len;
    }
    if (!seen_sec && add) {
        o += (size_t)sprintf(out + o, "%s%s%s", eol, sec, eol);
        for (int k = 0; k < nk; k++) o += (size_t)sprintf(out + o, "%s=%s%s", kv[k].key, kv[k].val, eol);
        changed = 1;
    }
    if (changed && (f = fopen(path, "wb"))) { fwrite(out, 1, o, f); fclose(f); }
    free(in); free(out);
    return changed;
}
static int ini_system_settings(const char *win, const IniKV *kv, int nk, int add) { return ini_section_set(win, "[SystemSettings]", kv, nk, add); }

// ---- game language ------------------------------------------------------------------------------------------
// UE3 takes the menu text language from [Engine.Engine] Language= (int, deu, fra, ...), but the game asks the store
// layer (Steam API -> GOG Galaxy) for subtitles and speech, and Windows for the user language. Both used to say
// English, so a translated ini gave translated menus with English subtitles. All three now follow one setting:
// ORIGINS_LANGUAGE (launcher option; also written to the ini) or else the Language= line in UserEngine.ini.
typedef struct { const char *code, *steam; uint32_t langid; } GameLang;
static const GameLang game_langs[] = {
    {"int", "english", 0x409}, {"deu", "german", 0x407}, {"fra", "french", 0x40c}, {"ita", "italian", 0x410},
    {"esn", "spanish", 0xc0a}, {"esm", "spanish", 0x80a}, {"pol", "polish", 0x415}, {"por", "brazilian", 0x416},
    {"rus", "russian", 0x419}, {"kor", "koreana", 0x412}, {"jpn", "japanese", 0x411}};
static const GameLang *game_lang(void) {
    static const GameLang *g;
    if (g) return g;
    char code[16] = "", path[1024], line[512];
    const char *e = getenv("ORIGINS_LANGUAGE");
    if (e && *e) snprintf(code, sizeof code, "%s", e);
    else {
        host_path("C:\\Games\\ArkhamOrigins\\BMGame\\Config\\UserEngine.ini", path, sizeof path);
        FILE *f = fopen(path, "rb"); int in_engine = 0;
        while (f && fgets(line, sizeof line, f)) {
            if (line[0] == '[') in_engine = !strncasecmp(line, "[Engine.Engine]", 15);
            else if (in_engine && !strncasecmp(line, "Language=", 9)) { sscanf(line + 9, "%15[A-Za-z]", code); break; }
        }
        if (f) fclose(f);
    }
    const GameLang *r = &game_langs[0];
    for (size_t i = 0; i < sizeof game_langs / sizeof *game_langs; i++) if (!strcasecmp(code, game_langs[i].code)) r = &game_langs[i];
    // Languages with their own speech need CookedPCConsole/<dub>. GOG ships every dub; Steam downloads only the one
    // chosen in Steam, and a missing dub would leave the game without its speech packages: fall back to English.
    static const char *const dubs[][2] = {{"deu", "German"}, {"fra", "French(France)"}, {"ita", "Italian"}, {"esn", "Spanish(Spain)"},
                                          {"esm", "Spanish(Mexico)"}, {"por", "Portuguese(Brazil)"}};
    for (size_t i = 0; i < sizeof dubs / sizeof *dubs; i++) {
        if (strcmp(r->code, dubs[i][0])) continue;
        char w[160], dir[1024]; struct stat st;
        snprintf(w, sizeof w, "C:\\Games\\ArkhamOrigins\\BMGame\\CookedPCConsole\\%s", dubs[i][1]); host_path(w, dir, sizeof dir);
        if (stat(dir, &st) || !S_ISDIR(st.st_mode)) {
            fprintf(stderr, "[origins] language %s: voices (%s) not installed, using English\n", r->code, dubs[i][1]);
            r = &game_langs[0];
        }
    }
    fprintf(stderr, "[origins] language %s (%s, LANGID %#x) from %s\n", r->code, r->steam, r->langid,
            e && *e ? "the launcher" : code[0] ? "UserEngine.ini" : "default");
    g = r;
    return g;
}
const char *origins_language_steam(void) { return game_lang()->steam; }
uint32_t origins_language_id(void) { return game_lang()->langid; }
// Diagnostics: the language the engine settled on (GOG build 37592: global FString at 0x18b28e0, set from
// SteamApps()->GetCurrentGameLanguage() with [Engine.Engine] Language / GetUserDefaultLangID as fallbacks).
// ---- C++ exceptions thrown through UObject::StaticLoadObject ---------------------------------------
// The port has no SEH/C++ exception dispatch. StaticLoadObject (0x491a90) wraps its work in
// try { ... } catch (const TCHAR* Error) { report per LoadFlags; return NULL; }, and appThrowf (0x469fb0)
// throws such strings, e.g. "Failed to find object" for an optional asset (Cold Cold Heart's
// ModuleTargetsBW HUD movie). The build renames the translated function to g_491a90_body and this
// wrapper stands in: a wchar_t* throw while its try block is active (EH state 1..15, at [ebp-4]) longjmps
// back here; we then do what MSVC's __CxxFrameHandler3 would: point fs:0 at the frame's registration,
// store the caught pointer in the catch variable ([ebp-0x2c]), run the game's own catch block (funclet
// 0x49208f, which logs or rethrows according to LoadFlags) on the try's saved ESP ([ebp-0x10]), and resume
// at the continuation it returns (0x49205b: frees the name copy, returns Result, restores registers).
// Destructors of the frames between the throw and here are skipped (a few leaked temporaries).
// ---- native memcmp ---------------------------------------------------------------------------------
// 0x41ee90 is the CRT memcmp (cdecl: buf1, buf2, count; returns -1/0/+1, keeps ESI/EDI). The translated
// version compares a dword per step through emulated flags and is ~2.5% of the render thread; the build
// renames it to g_41ee90_body (unused) and this native one stands in.
void g_41ee90(CPU *c) {
    uint32_t esp = REG(c, R_ESP);
    uint32_t a = G32(esp + 4), b = G32(esp + 8), n = G32(esp + 12);
    int r = n ? memcmp(MEM + a, MEM + b, n) : 0;
    ST(c->r + 644, G32(esp), 4);          // as the translated RET does
    RET(c, r < 0 ? 0xffffffffu : r > 0 ? 1u : 0u, 0);
}
void g_491a90_body(CPU *c);
void g_49208f(CPU *c);
void g_49205b(CPU *c);
typedef struct { jmp_buf jb; uint32_t esp0, seh, thrown; uint8_t top; } SloFrame;
static _Thread_local SloFrame *slo_frames[64];
static _Thread_local int slo_depth;
#define R_FSBASE 272
void g_491a90(CPU *c) {
    SloFrame f;
    f.esp0 = REG(c, R_ESP);
    f.seh = G32(REG(c, R_FSBASE));
    f.top = c->r[REG_TOP];
    if (slo_depth >= 64) { g_491a90_body(c); return; }
    int depth = slo_depth;
    slo_frames[slo_depth++] = &f;
    if (!_setjmp(f.jb)) { g_491a90_body(c); slo_depth = depth; return; }
    slo_depth = depth;                       // this frame caught; outer frames stay active
    static unsigned shown;
    if (shown++ < 32) {
        char m[300]; size_t k = 0;
        for (uint32_t i = 0; f.thrown && i < 299; i++) { uint16_t ch; memcpy(&ch, MEM + f.thrown + 2 * i, 2); if (!ch) break; m[k++] = ch < 128 ? (char)ch : '?'; }
        m[k] = 0;
        fprintf(stderr, "[origins] StaticLoadObject caught: %s (returns None, as on Windows)\n", m);
    }
    uint32_t ebp = f.esp0 - 4;
    c->r[REG_TOP] = f.top;
    P32(REG(c, R_FSBASE), ebp - 0xc);       // the frame's own EH registration is innermost again
    P32(ebp - 0x2c, f.thrown);               // catch (const TCHAR* Error)
    SETREG(c, 20 /* EBP */, ebp);
    uint32_t sp = G32(ebp - 0x10);           // ESP saved when the try was entered
    SETREG(c, R_ESP, sp - 4); P32(sp - 4, HOST_EXIT_THUNK);
    g_49208f(c);                             // the game's catch block; returns the continuation in EAX
    if (REG(c, R_EAX) != 0x49205bu) fprintf(stderr, "[origins] StaticLoadObject: unexpected continuation %#x\n", REG(c, R_EAX));
    SETREG(c, 20 /* EBP */, ebp);
    SETREG(c, R_ESP, sp);
    g_49205b(c);                             // epilogue: returns Result to our caller (pops the return address)
}
// Called by RaiseException for an MSVC C++ throw. Returns only if no active StaticLoadObject try block
// should catch it.
void origins_cxx_throw(CPU *c, uint32_t obj, const char *type) {
    if (strcmp(type, ".PA_W") || !obj) return;
    while (slo_depth > 0) {
        SloFrame *f = slo_frames[slo_depth - 1];
        uint32_t state = G32(f->esp0 - 4 - 4);
        if (state >= 1 && state <= 15) { f->thrown = G32(obj); _longjmp(f->jb, 1); }
        slo_depth--;                         // thrown outside that frame's try (e.g. from its catch block): look further out
    }
    (void)c;
}

// appErrorf (0x469fb0) formats the fatal message into the wide buffer at 0x182f920, then throws.
void origins_report_fatal(void) {
    char m[1024]; size_t k = 0;
    for (uint32_t i = 0; i < 0x1000 && k < sizeof m - 1; i++) {
        uint16_t ch; memcpy(&ch, MEM + 0x182f920 + 2 * i, 2);
        if (!ch) break;
        m[k++] = ch < 128 ? (char)ch : '?';
    }
    m[k] = 0;
    if (k) fprintf(stderr, "[origins] engine fatal error: %s\n", m);
}
void origins_report_language(void) {
    uint32_t p = G32(0x18b28e0), n = G32(0x18b28e4); char a[16] = "";
    for (uint32_t i = 0; p && i < n && i < sizeof a - 1; i++) { uint16_t ch; memcpy(&ch, MEM + p + 2 * i, 2); a[i] = ch && ch < 128 ? (char)ch : 0; if (!ch) break; }
    fprintf(stderr, "[origins] engine language: '%s' (wanted %s)\n", a, game_lang()->code);
}

// Graphics presets (ORIGINS_QUALITY = low | medium | high | ultra, set by the launcher; unset = keep the
// in-game settings). The game's own menu caps D3D9 renderers at Medium, but its High preset only adds
// ordinary D3D9 effects. Its Very High needs D3D11/NVIDIA paths (HBAO+, PCSS, Bokeh DOF, TXAA,
// tessellation) this renderer lacks, so "ultra" is High with more detail and sharper shadows instead.
// GPU PhysX stays off: there is no CUDA here.
static const char *const q_keys[] = {
    "DynamicShadows", "LightEnvironmentShadows", "MotionBlur", "Distortion", "FilteredDistortion", "Reflections",
    "AmbientOcclusion", "bAllowLightShafts", "LensFlares", "DepthOfField", "DisableHighQualityDOF", "DetailMode",
    "MaxShadowResolution", "MaxWholeSceneDominantShadowResolution", "ShadowFilterQualityBias", "MaxAnisotropy",
    "SkeletalMeshLODBias", "ParticleLODBias", "Bloom", "DynamicLights",
    "AllowD3D11", "HBAO", "PCSS", "NVDOF", "bAllowTXAA", "TessellationAdaptivePixelsPerTriangle", "HardwarePhysX"};
//                                      shadows LE  blur dist fdis refl AO  shafts flare DOF noHQ det shadow  whole shqb aniso skel part bloom dyn  d3d11 hbao pcss nvdof txaa tess hwpx
static const char *const q_low[]    = {"False","True","False","False","False","False","False","False","False","True","True","0","256","1024","0","4","1","1","True","True","False","False","False","False","False","0","0"};
static const char *const q_medium[] = {"True","True","False","False","True","False","False","False","False","True","True","1","512","1344","0","4","0","0","True","True","False","False","False","False","False","0","0"};
static const char *const q_high[]   = {"True","True","True","True","True","True","True","True","True","True","False","2","512","1344","0","8","0","0","True","True","False","False","False","False","False","0","0"};
static const char *const q_ultra[]  = {"True","True","True","True","True","True","True","True","True","True","False","2","1024","2048","1","16","0","0","True","True","False","False","False","False","False","0","0"};
#define NQ (int)(sizeof q_keys / sizeof *q_keys)
_Static_assert(sizeof q_low / sizeof *q_low == sizeof q_keys / sizeof *q_keys, "preset table");
_Static_assert(sizeof q_ultra / sizeof *q_ultra == sizeof q_keys / sizeof *q_keys, "preset table");

// The in-game menu's GSA options under a launcher preset (bool options; others keep the game's value).
static const char *origins_quality;    // ORIGINS_QUALITY, set by origins_apply_settings
static const char *gsa_preset_value(const char *name, uint32_t type, uint32_t *out) {
    static const struct { const char *gsa, *key; } map[] = {
        {"DynamicShadows", "DynamicShadows"}, {"MotionBlur", "MotionBlur"}, {"Distortion", "Distortion"},
        {"LensFlares", "LensFlares"}, {"LightShafts", "bAllowLightShafts"}, {"Reflections", "Reflections"}};
    const char *const *qv = !origins_quality ? NULL : !strcmp(origins_quality, "low") ? q_low :
        !strcmp(origins_quality, "medium") ? q_medium : !strcmp(origins_quality, "high") ? q_high :
        !strcmp(origins_quality, "ultra") ? q_ultra : NULL;
    if (!qv) return NULL;
    if (type == 2) {
        // Enum labels in BatmanOrigins.exe (GOG): Dynamic shadows / Depth of field / Ambient occlusion share
        // OFF 0x16ccdd0, Normal 0x16ccdd8, DX11 Enhanced 0x16ccde8. DX11 Enhanced (PCSS, Bokeh, HBAO+) needs
        // D3D11, so presets stop at Normal; Geometry detail (Normal / DX11 tessellation) and AA stay as they are.
        int tier = qv == q_low ? 0 : qv == q_medium ? 1 : 2;
        static char lbl[16];
        int on = !strcmp(name, "DynamicShadows") ? tier >= 1 : !strcmp(name, "DepthOfField") ? tier >= 1 :
                 !strcmp(name, "AmbientOcclusion") ? tier >= 2 : -1;
        if (on < 0) return NULL;
        // only when the game's labels are where this EXE keeps them (another build: leave the option alone)
        if (memcmp(MEM + 0x16ccdd0u, "O\0F\0F\0\0\0", 8) || memcmp(MEM + 0x16ccdd8u, "N\0o\0r\0m\0a\0l\0\0\0", 14)) return NULL;
        *out = on ? 0x16ccdd8u : 0x16ccdd0u;
        snprintf(lbl, sizeof lbl, "%s", on ? "Normal" : "OFF");
        return lbl;
    }
    for (size_t m = 0; m < sizeof map / sizeof *map; m++) {
        if (strcmp(name, map[m].gsa)) continue;
        for (int k = 0; k < NQ; k++) if (!strcmp(q_keys[k], map[m].key)) {
            *out = !strcmp(qv[k], "True") ? 1u : !strcmp(qv[k], "False") ? 0u : (uint32_t)atoi(qv[k]);
            return qv[k];
        }
    }
    return NULL;
}

void origins_apply_settings(void) {
    unsigned w = 1920, h = 1080;
    const char *e = getenv("ORIGINS_RES");
    if (e && sscanf(e, "%ux%u", &w, &h) != 2) { w = 1920; h = 1080; }
    origins_w = w; origins_h = h; origins_fs = getenv("ORIGINS_FULLSCREEN") != NULL;
    IniKV kv[3 + NQ]; int nk = 0;
    kv[nk].key = "ResX"; snprintf(kv[nk++].val, 32, "%u", w);
    kv[nk].key = "ResY"; snprintf(kv[nk++].val, 32, "%u", h);
    kv[nk].key = "Fullscreen"; snprintf(kv[nk++].val, 32, "False");
    const char *q = getenv("ORIGINS_QUALITY"), *const *qv = NULL;
    if (q && !strcmp(q, "low")) qv = q_low;
    else if (q && !strcmp(q, "medium")) qv = q_medium;
    else if (q && !strcmp(q, "high")) qv = q_high;
    else if (q && !strcmp(q, "ultra")) qv = q_ultra;
    if (qv) origins_quality = q;
    if (qv) for (int i = 0; i < NQ; i++) { kv[nk].key = q_keys[i]; snprintf(kv[nk++].val, 32, "%s", qv[i]); }
    // DX11 renderer (d3d11.c): the engine only creates a D3D11 device when its settings allow it
    int d3d11_enabled(void);
    if (d3d11_enabled()) {
        int k = 0; while (k < nk && strcmp(kv[k].key, "AllowD3D11")) k++;
        if (k == nk) { kv[nk].key = "AllowD3D11"; nk++; }
        snprintf(kv[k].val, 32, "True");
    }
    // The launcher's job: UserEngine.ini [SystemSettings] overrides BmEngine.ini, which UE3 regenerates.
    int u = ini_system_settings("C:\\Games\\ArkhamOrigins\\BMGame\\Config\\UserEngine.ini", kv, nk, 1);
    { const char *lang = getenv("ORIGINS_LANGUAGE");     // launcher's Language option: menus read it from the ini
      if (lang && *lang) { IniKV lk = {"Language", ""}; snprintf(lk.val, sizeof lk.val, "%s", game_lang()->code);
          ini_section_set("C:\\Games\\ArkhamOrigins\\BMGame\\Config\\UserEngine.ini", "[Engine.Engine]", &lk, 1, 1);
          ini_section_set("C:\\Games\\ArkhamOrigins\\BMGame\\Config\\BmEngine.ini", "[Engine.Engine]", &lk, 1, 0); } }
    int b = ini_system_settings("C:\\Games\\ArkhamOrigins\\BMGame\\Config\\BmEngine.ini", kv, nk, 0);
    fprintf(stderr, "[origins] SystemSettings: %ux%u windowed, quality %s, renderer %s%s%s\n", w, h, qv ? q : "from game menu",
            d3d11_enabled() ? "D3D11" : "D3D9",
            u ? " (UserEngine.ini written)" : "", b ? " (BmEngine.ini written)" : "");
    { void host_append_args(const char *); char a[96];
      snprintf(a, sizeof a, "%s ResX=%u ResY=%u%s", getenv("ORIGINS_FULLSCREEN") ? "-fullscreen" : "-windowed", w, h,
               d3d11_enabled() ? " -d3d11" : "");
      host_append_args(a); fprintf(stderr, "[origins] command line += %s\n", a); }
}
