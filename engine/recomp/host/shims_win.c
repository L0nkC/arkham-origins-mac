// Headless (M2) user32 / gdi32 / advapi32 / shell32 / ole32 / winmm / steam_api shims.
// The window exists only as a handle and an empty message queue until the Metal layer (M3).
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include "shims.h"
#include "AODisplay.h"
#include "input.h"

#define FAKE_HWND 0x00010010u
static uint32_t wndproc;

// ---- a small Win32 message queue; DispatchMessage / SendMessage run the game's own WndProc ----------
#include <pthread.h>
typedef struct { uint32_t msg, wp, lp; } QMsg;
static QMsg mq[512]; static int mq_h, mq_t;
static pthread_mutex_t mq_lk = PTHREAD_MUTEX_INITIALIZER;
void windows_post_input(uint32_t msg, uint32_t wp, uint32_t lp);
void host_post_message(uint32_t msg, uint32_t wp, uint32_t lp) {
    windows_post_input(msg, wp, lp);          // Origins: per-window queues (windows.c)
    return;
    pthread_mutex_lock(&mq_lk);
    int n = (mq_t + 1) % 512;
    if (n != mq_h) { mq[mq_t] = (QMsg){msg, wp, lp}; mq_t = n; }
    pthread_mutex_unlock(&mq_lk);
}
void host_set_wndproc(uint32_t proc) { wndproc = proc; }
uint32_t host_get_wndproc(void) { return wndproc; }
static uint32_t call_wndproc(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp);
uint32_t host_call_wndproc(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) { return call_wndproc(c, hwnd, msg, wp, lp); }
// Pops one queued message into a guest MSG (PeekMessage semantics); 0 when the queue is empty.
int host_peek_message(uint32_t m, int remove);
static uint32_t call_wndproc(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!wndproc) return 0;
    uint32_t esp = REG(c, R_ESP), saved_eax = REG(c, R_EAX);
    uint32_t sp = esp - 64;                       // below the shim's own frame
    P32(sp, HOST_EXIT_THUNK); P32(sp + 4, hwnd); P32(sp + 8, msg); P32(sp + 12, wp); P32(sp + 16, lp);
    SETREG(c, R_ESP, sp);
    rt_call(c, wndproc);                          // stdcall: callee pops the 4 args + return address
    uint32_t r = REG(c, R_EAX);
    SETREG(c, R_ESP, esp); (void)saved_eax;
    return r;
}

// ---- user32 ------------------------------------------------------------------------------------
SHIM(RegisterClassA) { wndproc = G32(ARG(c, 0) + 4); fprintf(stderr, "[host] RegisterClassA wndproc %#x\n", wndproc); RET(c, 0xC001, 1); }
SHIM(CreateWindowExA) {
    // the window starts active: tell the game the way Windows would
    host_post_message(0x001C /* WM_ACTIVATEAPP */, 1, 0);
    host_post_message(0x0006 /* WM_ACTIVATE */, 1 /* WA_ACTIVE */, 0);
    host_post_message(0x0007 /* WM_SETFOCUS */, 0, 0);
    fprintf(stderr, "[host] CreateWindowExA(\"%s\", %ux%u) -> headless window\n", GSTR(ARG(c, 2)) ? GSTR(ARG(c, 2)) : "", ARG(c, 6), ARG(c, 7));
    RET(c, FAKE_HWND, 12);
}
SHIM(DestroyWindow) { RET(c, 1, 1); }
SHIM(ShowWindow) { RET(c, 1, 2); }
SHIM(UpdateWindow) { RET(c, 1, 1); }
SHIM(SetWindowPos) { RET(c, 1, 7); }
SHIM(SetWindowTextA) { RET(c, 1, 2); }
SHIM(GetWindowTextA) { if (ARG(c, 2)) MEM[ARG(c, 1)] = 0; RET(c, 0, 3); }
SHIM(GetClassNameA) { if (ARG(c, 2)) MEM[ARG(c, 1)] = 0; RET(c, 0, 3); }
SHIM(GetWindow) { RET(c, 0, 2); }
SHIM(GetWindowLongA) { RET(c, 0, 2); }
SHIM(GetClassLongA) { RET(c, 0, 2); }
SHIM(EnumChildWindows) { RET(c, 1, 3); }
SHIM(FindWindowA) { RET(c, 0, 2); }
SHIM(GetActiveWindow) { RET(c, FAKE_HWND, 0); }
SHIM(GetForegroundWindow) { RET(c, FAKE_HWND, 0); }
SHIM(GetFocus) { RET(c, FAKE_HWND, 0); }
SHIM(SetForegroundWindow) { RET(c, 1, 1); }
SHIM(GetClientRect) { uint32_t r = ARG(c, 1); P32(r, 0); P32(r + 4, 0); P32(r + 8, ao_client_width()); P32(r + 12, ao_client_height()); RET(c, 1, 2); }
SHIM(AdjustWindowRect) { RET(c, 1, 3); }
SHIM(AdjustWindowRectEx) { RET(c, 1, 4); }
SHIM(GetSystemMetrics) { uint32_t i = ARG(c, 0); RET(c, i == 0 ? ao_display_width() : i == 1 ? ao_display_height() : 0, 1); }
SHIM(EnumDisplayDevicesA) { RET(c, 0, 4); }
SHIM(LoadIconA) { RET(c, 0x00020001, 2); }
SHIM(LoadCursorA) { RET(c, 0x00020002, 2); }
static int32_t display_count = 0;               // Win32 starts at 0 (shown) when a mouse is installed
int host_cursor_shown(void) { return __atomic_load_n(&display_count, __ATOMIC_RELAXED) >= 0; }
SHIM(ShowCursor) {
    int32_t v = ARG(c, 0) ? __atomic_add_fetch(&display_count, 1, __ATOMIC_RELAXED)
                          : __atomic_sub_fetch(&display_count, 1, __ATOMIC_RELAXED);
    { extern int curtrace_w(void); if (curtrace_w()) fprintf(stderr, "[cursor] ShowCursor(%u) -> %d from %#x\n", ARG(c, 0), v, G32(REG(c, R_ESP))); }
    RET(c, (uint32_t)v, 1);
}
SHIM(GetDoubleClickTime) { RET(c, 500, 0); }
SHIM(SwapMouseButton) { RET(c, 0, 1); }
SHIM(GetAsyncKeyState) { RET(c, input_vk_down((int)ARG(c, 0)) ? 0x8000u : 0u, 1); }
SHIM(GetKeyState) { RET(c, input_vk_down((int)ARG(c, 0)) ? 0xFF80u : 0u, 1); }
SHIM(GetKeyboardLayout) { RET(c, 0x04090409u, 1); }
SHIM(MapVirtualKeyA) { RET(c, input_map_vk(ARG(c, 0), ARG(c, 1)), 2); }
SHIM(ToUnicode) {
    uint32_t vk = ARG(c, 0), ks = ARG(c, 2), out = ARG(c, 3); int cap = (int)ARG(c, 4);
    int shift = ks ? (MEM[ks + 0x10] & 0x80) != 0 : input_vk_down(0x10);
    int ch = input_vk_to_char((int)vk, shift);
    if (!ch || cap <= 0) { RET(c, 0, 6); return; }
    uint16_t w = (uint16_t)ch; memcpy(MEM + out, &w, 2);
    RET(c, 1, 6);
}
SHIM(GetCursorPos) { { extern int curtrace_w(void); static int n; if (curtrace_w() && n++ < 20) fprintf(stderr, "[cursor] GetCursorPos from %#x\n", G32(REG(c, R_ESP))); } uint32_t p = ARG(c, 0);
    int x, y; input_cursor_get(&x, &y);
    if (p) { P32(p, (uint32_t)x); P32(p + 4, (uint32_t)y); } RET(c, p != 0, 1); }
SHIM(GetDlgItem) { RET(c, 0, 2); }
SHIM(GetWindowInfo) {
    uint32_t p = ARG(c, 1);
    if (!p) { RET(c, 0, 2); return; }
    memset(MEM + p, 0, 60); P32(p, 60);
    P32(p + 12, ao_client_width()); P32(p + 16, ao_client_height());
    P32(p + 28, ao_client_width()); P32(p + 32, ao_client_height());
    P32(p + 36, 0x10000000u /* WS_VISIBLE */); P32(p + 44, 1 /* WS_ACTIVECAPTION */);
    RET(c, 1, 2);
}
SHIM(SendInput) { RET(c, ARG(c, 0), 3); }
SHIM(SetWindowsHookExA) { RET(c, 0x00030001, 4); }
SHIM(UnhookWindowsHookEx) { RET(c, 1, 1); }
SHIM(CallNextHookEx) { RET(c, 0, 4); }
void host_pump_events(void);
int host_peek_message(uint32_t m, int remove) {
    host_pump_events();
    pthread_mutex_lock(&mq_lk);
    if (mq_h == mq_t) { pthread_mutex_unlock(&mq_lk); return 0; }
    QMsg q = mq[mq_h];
    if (remove) mq_h = (mq_h + 1) % 512;
    pthread_mutex_unlock(&mq_lk);
    P32(m, FAKE_HWND); P32(m + 4, q.msg); P32(m + 8, q.wp); P32(m + 12, q.lp);
    P32(m + 16, (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000)); P32(m + 20, 0); P32(m + 24, 0);
    return 1;
}
SHIM(PeekMessageA) { RET(c, (uint32_t)host_peek_message(ARG(c, 0), (int)(ARG(c, 4) & 1)), 5); }
SHIM(TranslateMessage) { RET(c, 0, 1); }
SHIM(DispatchMessageA) {
    uint32_t m = ARG(c, 0);
    uint32_t r = call_wndproc(c, G32(m), G32(m + 4), G32(m + 8), G32(m + 12));
    RET(c, r, 1);
}
SHIM(SendMessageA) { uint32_t r = call_wndproc(c, ARG(c, 0), ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, r, 4); }
SHIM(DefWindowProcA) { RET(c, 0, 4); }
SHIM(MessageBoxA) {
    fprintf(stderr, "[host] MessageBoxA: \"%s\" — %s\n", GSTR(ARG(c, 2)) ? GSTR(ARG(c, 2)) : "", GSTR(ARG(c, 1)) ? GSTR(ARG(c, 1)) : "");
    RET(c, 1, 4);    // IDOK
}
// ---- gdi32 / comctl32 ----------------------------------------------------------------------------
SHIM(GetStockObject) { RET(c, 0x00040001, 1); }
SHIM(CreateDCA) { RET(c, 0, 4); }
SHIM(ExtEscape) { RET(c, 0, 6); }
SHIM(DeleteDC) { RET(c, 1, 1); }
SHIM(InitCommonControlsEx) { RET(c, 1, 1); }
SHIM(ImageList_LoadImageA) { RET(c, 0x00050001, 7); }
SHIM(ImageList_Destroy) { RET(c, 1, 1); }

// ---- advapi32: an empty registry (the game falls back to defaults / its INIs) -------------------
SHIM(RegOpenKeyExA) { RET(c, 2, 5); }                // ERROR_FILE_NOT_FOUND
SHIM(RegCreateKeyExA) { if (ARG(c, 7)) P32(ARG(c, 7), 0x00060001); RET(c, 0, 9); }
SHIM(RegQueryValueExA) { RET(c, 2, 6); }
SHIM(RegSetValueExA) { RET(c, 0, 6); }
SHIM(RegCloseKey) { RET(c, 0, 1); }
SHIM(GetUserNameA) { const char *u = "Player"; strcpy((char *)MEM + ARG(c, 0), u); P32(ARG(c, 1), 7); RET(c, 1, 2); }

const char *host_game_dir(void);

// ---- shell32: special folders live under AO_USER_DIR (or UserDocuments) ------
SHIM(SHGetFolderPathA) {
    uint32_t csidl = ARG(c, 1) & 0xFFu;
    const char *gd = host_game_dir();
    (void)csidl;
    const char *ud = getenv("AO_USER_DIR");
    const char *base = (ud && ud[0]) ? ud : "UserDocuments";
    mkdir(base, 0755);
    char p[256];
    snprintf(p, sizeof p, "C:\\Games\\%s\\UserDocuments", gd);
    strcpy((char *)MEM + ARG(c, 4), p);
    RET(c, 0, 5);
}
// Nothing external is launched. The game tests
// the result for != 0, not the documented > 32, so failure has to be 0 for it to carry on cleanly.
SHIM(ShellExecuteA) {
    fprintf(stderr, "[host] ShellExecuteA(%s) -> not launched\n", GSTR(ARG(c, 2)) ? GSTR(ARG(c, 2)) : "");
    RET(c, 0, 6);
}
SHIM(CommandLineToArgvW) { if (ARG(c, 1)) P32(ARG(c, 1), 0); RET(c, gmalloc(8), 2); }

// ---- ole32 -------------------------------------------------------------------------------------
SHIM(CoInitialize) { RET(c, 0, 1); }
SHIM(CoInitializeEx) { RET(c, 0, 2); }
SHIM(CoUninitialize) { RET(c, 0, 0); }
SHIM(CoFreeUnusedLibraries) { RET(c, 0, 0); }
SHIM(CoTaskMemAlloc) { RET(c, gmalloc(ARG(c, 0)), 1); }
SHIM(CoTaskMemFree) { gfree(ARG(c, 0)); RET(c, 0, 1); }
uint32_t dshow_create_filtergraph(uint32_t iid);
uint32_t dsound_create(uint32_t iid);
uint32_t mmdevice_enumerator_create(uint32_t iid);
SHIM(CoCreateInstance) {
    static const uint8_t filter_graph[16] = {
        0xb3,0xeb,0x36,0xe4,0x4f,0x52,0xce,0x11,0x9f,0x53,0x00,0x20,0xaf,0x0b,0xa7,0x70
    };
    static const uint8_t dsound8_clsid[16] = {0x3f,0xcc,0x01,0x39,0xb5,0x84,0xa4,0x4f,0xba,0x35,0xaa,0x81,0x72,0xb8,0xa0,0x9b};
    static const uint8_t mmdevenum_clsid[16] = {0x95,0x03,0xde,0xbc,0x2f,0xe5,0x7c,0x46,0x8e,0x3d,0xc4,0x57,0x92,0x91,0x69,0x2e};
    static const struct {
        const uint8_t *clsid;
        uint32_t (*create)(uint32_t iid);
    } classes[] = {
        { filter_graph,        dshow_create_filtergraph },
        // Wwise creates its DirectSound device through COM; MMDevice is only used for device-change
        // notifications (IMMNotificationClient), never for rendering.
        { dsound8_clsid,       dsound_create },
        { mmdevenum_clsid,     mmdevice_enumerator_create },
    };
    uint32_t clsid=ARG(c,0),out=ARG(c,4);
    if(!out){RET(c,0x80004003u,5);return;}
    P32(out,0);
    if(!clsid||!ARG(c,3)){RET(c,0x80004003u,5);return;}
    for (size_t i = 0; i < sizeof classes / sizeof classes[0]; i++) {
        if (!memcmp(MEM + clsid, classes[i].clsid, 16)) {
            if (ARG(c, 1)) { RET(c, 0x80040110u, 5); return; }
            uint32_t object = classes[i].create(ARG(c, 3));
            P32(out, object);
            RET(c, object ? 0 : 0x80004002u, 5);
            return;
        }
    }
    uint32_t g = ARG(c, 0), ig = ARG(c, 3);
    fprintf(stderr, "[host] CoCreateInstance clsid {%08x-%04x-%04x-...} iid {%08x-...} -> REGDB_E_CLASSNOTREG\n",
            G32(g), G32(g + 4) & 0xFFFF, G32(g + 4) >> 16, G32(ig));
    P32(ARG(c, 4), 0); RET(c, 0x80040154u, 5);
}

// ---- version.dll --------------------------------------------------------------------------------
// Games import the version APIs to log its build. There is no PE version resource to report
// here, so answer "no version information" instead of leaving the imports unbound.
SHIM(GetFileVersionInfoSizeA) { if (ARG(c, 1)) P32(ARG(c, 1), 0); RET(c, 0, 2); }
SHIM(GetFileVersionInfoA) { RET(c, 0, 4); }
SHIM(VerQueryValueA) { if (ARG(c, 2)) P32(ARG(c, 2), 0); if (ARG(c, 3)) P32(ARG(c, 3), 0); RET(c, 0, 4); }

// ---- winmm -------------------------------------------------------------------------------------
SHIM(timeGetTime) { RET(c, (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull), 0); }

SHIM_TABLE(win_shims,
    E(RegisterClassA) E(CreateWindowExA) E(DestroyWindow) E(ShowWindow) E(UpdateWindow) E(SetWindowPos)
    E(SetWindowTextA) E(GetWindowTextA) E(GetClassNameA) E(GetWindow) E(GetWindowLongA) E(GetClassLongA)
    E(EnumChildWindows) E(FindWindowA) E(GetActiveWindow) E(GetForegroundWindow) E(GetFocus) E(SetForegroundWindow) E(GetClientRect)
    E(AdjustWindowRect) E(AdjustWindowRectEx) E(GetSystemMetrics) E(EnumDisplayDevicesA) E(LoadIconA)
    E(LoadCursorA) E(ShowCursor) E(GetDoubleClickTime) E(SwapMouseButton) E(GetAsyncKeyState)
    E(GetKeyState) E(GetKeyboardLayout) E(MapVirtualKeyA) E(ToUnicode) E(GetCursorPos)
    E(GetDlgItem) E(GetWindowInfo) E(SendInput)
    E(SetWindowsHookExA) E(UnhookWindowsHookEx) E(CallNextHookEx) E(PeekMessageA) E(TranslateMessage)
    E(DispatchMessageA) E(SendMessageA) E(DefWindowProcA) E(MessageBoxA) E(GetStockObject)
    E(CreateDCA) E(ExtEscape) E(DeleteDC)
    E(InitCommonControlsEx) E(ImageList_LoadImageA) E(ImageList_Destroy) E(RegOpenKeyExA) E(RegCreateKeyExA)
    E(RegQueryValueExA) E(RegSetValueExA) E(RegCloseKey) E(GetUserNameA) E(SHGetFolderPathA) E(ShellExecuteA)
    E(CommandLineToArgvW) E(CoInitialize) E(CoInitializeEx) E(CoUninitialize) E(CoFreeUnusedLibraries)
    E(CoTaskMemAlloc) E(CoTaskMemFree) E(CoCreateInstance) E(timeGetTime)
    E(GetFileVersionInfoSizeA) E(GetFileVersionInfoA) E(VerQueryValueA))
