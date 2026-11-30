// Win32 windows and message queues for Arkham Origins (user32, wide API).
//
// UE3 runs several message loops: the game window on the main thread, the splash screen on its own
// thread (appShowSplash/appHideSplash post WM_DESTROY to it and wait for that thread to end), and
// helper threads that pump their own queues. So, like Windows:
//   - every window has its own HWND, window procedure and owning thread,
//   - every thread has its own queue; PostMessage goes to the queue of the window's owner thread,
//     PostThreadMessage to that thread, PostQuitMessage to the caller's,
//   - DispatchMessage / DestroyWindow call the procedure of the window the message is for.
// Host input (keyboard, focus) is posted to the main game window: the first window created.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include "shims.h"

void host_pump_events(void);
void w2a(uint32_t w, char *out, size_t n);

#define HWND_BASE 0x00010010u
#define MAXWIN 32
typedef struct { int alive; uint32_t proc, tid, userdata, style, exstyle; char cls[64]; } Win;
static Win wins[MAXWIN]; static int nwins;
static uint32_t main_hwnd;

typedef struct { uint32_t hwnd, msg, wp, lp; } QMsg;
#define QCAP 1024
typedef struct { uint32_t tid; QMsg q[QCAP]; int h, t; pthread_cond_t cv; } Queue;
static Queue *queues[64]; static int nqueues;
static pthread_mutex_t wl = PTHREAD_MUTEX_INITIALIZER;

static uint32_t cur_tid(CPU *c) { return G32(REG(c, 272 /* FS base */) + 0x24); }
static Win *win_of(uint32_t h) {
    uint32_t i = (h - HWND_BASE) / 0x10u;
    if (h < HWND_BASE || (h - HWND_BASE) % 0x10u || i >= (uint32_t)nwins) return NULL;
    return &wins[i];
}
static Queue *queue_of_locked(uint32_t tid) {
    for (int i = 0; i < nqueues; i++) if (queues[i]->tid == tid) return queues[i];
    if (nqueues == 64) return NULL;
    Queue *q = calloc(1, sizeof *q); q->tid = tid; pthread_cond_init(&q->cv, NULL);
    return queues[nqueues++] = q;
}
static void post_locked(uint32_t tid, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    Queue *q = queue_of_locked(tid);
    if (!q) return;
    int n = (q->t + 1) % QCAP;
    if (n == q->h) return;                                   // full: drop, as a saturated Windows queue would
    q->q[q->t] = (QMsg){hwnd, msg, wp, lp}; q->t = n;
    pthread_cond_broadcast(&q->cv);
}
// Host input and activation, for the main game window (before it exists: dropped).
void windows_post_input(uint32_t msg, uint32_t wp, uint32_t lp) {
    pthread_mutex_lock(&wl);
    Win *w = win_of(main_hwnd);
    if (w && w->alive) post_locked(w->tid, main_hwnd, msg, wp, lp);
    pthread_mutex_unlock(&wl);
}

// Call a window procedure (stdcall, 4 args) on the current guest thread.
static uint32_t call_proc(CPU *c, uint32_t proc, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!proc) return 0;
    uint32_t esp = REG(c, R_ESP), sp = (esp - 64) & ~3u;
    P32(sp, HOST_EXIT_THUNK); P32(sp + 4, hwnd); P32(sp + 8, msg); P32(sp + 12, wp); P32(sp + 16, lp);
    SETREG(c, R_ESP, sp);
    rt_call(c, proc);
    uint32_t r = REG(c, R_EAX);
    SETREG(c, R_ESP, esp);
    return r;
}
static uint32_t send(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    pthread_mutex_lock(&wl); Win *w = win_of(hwnd); uint32_t proc = w && w->alive ? w->proc : 0; pthread_mutex_unlock(&wl);
    return call_proc(c, proc, hwnd, msg, wp, lp);
}

// ---- classes and windows ------------------------------------------------------------------------
typedef struct { char name[64]; uint32_t atom, proc; } Cls;
static Cls classes[32]; static int nclasses;
static uint32_t register_class(uint32_t wname, uint32_t proc) {
    char nm[64] = "";
    if (wname >= 0x10000) w2a(wname, nm, sizeof nm);
    pthread_mutex_lock(&wl);
    uint32_t atom = 0;
    if (nclasses < 32) {
        Cls *k = &classes[nclasses]; snprintf(k->name, sizeof k->name, "%s", nm); k->proc = proc;
        atom = k->atom = 0xC100u + (uint32_t)nclasses++;
    }
    pthread_mutex_unlock(&wl);
    fprintf(stderr, "[win] RegisterClass \"%s\" wndproc %#x\n", nm, proc);
    return atom;
}
SHIM(RegisterClassW) { uint32_t w = ARG(c, 0); RET(c, register_class(G32(w + 36), G32(w + 4)), 1); }
SHIM(RegisterClassExW) { uint32_t w = ARG(c, 0); RET(c, register_class(G32(w + 40), G32(w + 8)), 1); }
SHIM(UnregisterClassW) { RET(c, 1, 2); }

SHIM(CreateWindowExW) {
    uint32_t cls = ARG(c, 1);
    char nm[64] = "", title[128] = "";
    if (cls >= 0x10000) w2a(cls, nm, sizeof nm);
    if (ARG(c, 2)) w2a(ARG(c, 2), title, sizeof title);
    pthread_mutex_lock(&wl);
    uint32_t proc = 0;
    for (int i = 0; i < nclasses; i++)
        if ((cls < 0x10000 && classes[i].atom == cls) || (cls >= 0x10000 && !strcasecmp(classes[i].name, nm))) {
            proc = classes[i].proc; if (cls < 0x10000) snprintf(nm, sizeof nm, "%s", classes[i].name);
        }
    if (nwins == MAXWIN) { pthread_mutex_unlock(&wl); SETERR(8); RET(c, 0, 12); return; }
    Win *w = &wins[nwins];
    uint32_t hwnd = HWND_BASE + 0x10u * (uint32_t)nwins++;
    w->alive = 1; w->proc = proc; w->tid = cur_tid(c); w->style = ARG(c, 3); w->exstyle = ARG(c, 0);
    snprintf(w->cls, sizeof w->cls, "%s", nm);
    int is_main = !main_hwnd;
    if (is_main) main_hwnd = hwnd;
    pthread_mutex_unlock(&wl);
    fprintf(stderr, "[win] CreateWindowExW(class \"%s\", \"%s\", %ux%u) -> %#x (thread %u)%s\n", nm, title,
            ARG(c, 6), ARG(c, 7), hwnd, w->tid, is_main ? " [main]" : "");
    // WM_CREATE goes through the procedure synchronously, as on Windows (lParam = CREATESTRUCT, unused here)
    uint32_t cs = gmalloc(48); memset(MEM + cs, 0, 48);
    P32(cs + 0, ARG(c, 11)); P32(cs + 16, ARG(c, 7)); P32(cs + 20, ARG(c, 6)); P32(cs + 32, ARG(c, 3));
    P32(cs + 28, ARG(c, 2)); P32(cs + 36, ARG(c, 1)); P32(cs + 44, ARG(c, 0));
    call_proc(c, proc, hwnd, 0x0001 /* WM_CREATE */, 0, cs);
    gfree(cs);
    if (is_main) {                      // the game window starts active and focused
        windows_post_input(0x001C /* WM_ACTIVATEAPP */, 1, 0);
        windows_post_input(0x0006 /* WM_ACTIVATE */, 1, 0);
        windows_post_input(0x0007 /* WM_SETFOCUS */, 0, 0);
    }
    RET(c, hwnd, 12);
}
SHIM(DestroyWindow) {
    uint32_t h = ARG(c, 0);
    pthread_mutex_lock(&wl); Win *w = win_of(h); int ok = w && w->alive; pthread_mutex_unlock(&wl);
    if (ok) {
        send(c, h, 0x0002 /* WM_DESTROY */, 0, 0);
        send(c, h, 0x0082 /* WM_NCDESTROY */, 0, 0);
        pthread_mutex_lock(&wl); w->alive = 0; pthread_mutex_unlock(&wl);
    }
    RET(c, ok, 1);
}
SHIM(IsWindow) { pthread_mutex_lock(&wl); Win *w = win_of(ARG(c, 0)); int ok = w && w->alive; pthread_mutex_unlock(&wl); RET(c, ok, 1); }
SHIM(DefWindowProcW) {
    uint32_t h = ARG(c, 0), msg = ARG(c, 1);
    if (msg == 0x0010 /* WM_CLOSE */) {
        pthread_mutex_lock(&wl); Win *w = win_of(h); int ok = w && w->alive; pthread_mutex_unlock(&wl);
        if (ok) { send(c, h, 0x0002, 0, 0); send(c, h, 0x0082, 0, 0); pthread_mutex_lock(&wl); w->alive = 0; pthread_mutex_unlock(&wl); }
    }
    RET(c, 0, 4);
}
SHIM(CallWindowProcW) { RET(c, call_proc(c, ARG(c, 0), ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4)), 5); }
SHIM(GetWindowLongW) {
    int32_t idx = (int32_t)ARG(c, 1); uint32_t v = 0;
    pthread_mutex_lock(&wl); Win *w = win_of(ARG(c, 0));
    if (w) v = idx == -4 ? w->proc : idx == -21 ? w->userdata : idx == -16 ? w->style : idx == -20 ? w->exstyle : 0;
    pthread_mutex_unlock(&wl);
    RET(c, v, 2);
}
SHIM(SetWindowLongW) {
    int32_t idx = (int32_t)ARG(c, 1); uint32_t v = ARG(c, 2), old = 0;
    pthread_mutex_lock(&wl); Win *w = win_of(ARG(c, 0));
    if (w) {
        uint32_t *f = idx == -4 ? &w->proc : idx == -21 ? &w->userdata : idx == -16 ? &w->style : idx == -20 ? &w->exstyle : NULL;
        if (f) { old = *f; *f = v; }
    }
    pthread_mutex_unlock(&wl);
    RET(c, old, 3);
}
SHIM(GetActiveWindow) { RET(c, main_hwnd, 0); }
SHIM(GetFocus) { RET(c, main_hwnd, 0); }
SHIM(GetForegroundWindow) { RET(c, main_hwnd, 0); }
SHIM(SetForegroundWindow) { RET(c, 1, 1); }

// ---- messages -----------------------------------------------------------------------------------
static void fill_msg(uint32_t m, QMsg q) {
    P32(m, q.hwnd); P32(m + 4, q.msg); P32(m + 8, q.wp); P32(m + 12, q.lp);
    P32(m + 16, (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000)); P32(m + 20, 0); P32(m + 24, 0);
}
// Takes the first message matching (hwnd filter, [min,max]) from the caller's queue.
static int take(Queue *q, uint32_t hfilter, uint32_t mn, uint32_t mx, int remove, QMsg *out) {
    for (int i = q->h; i != q->t; i = (i + 1) % QCAP) {
        QMsg m = q->q[i];
        if (hfilter && m.hwnd != hfilter && m.msg != 0x0012) continue;
        if ((mn || mx) && (m.msg < mn || m.msg > mx) && m.msg != 0x0012) continue;
        *out = m;
        if (remove) {                                         // close the gap: later messages keep their order
            int j = i;
            for (;;) { int k = (j + 1) % QCAP; if (k == q->t) break; q->q[j] = q->q[k]; j = k; }
            q->t = j;
        }
        return 1;
    }
    return 0;
}
static int is_main_thread(CPU *c) {
    pthread_mutex_lock(&wl); Win *w = win_of(main_hwnd); int r = w && w->tid == cur_tid(c); pthread_mutex_unlock(&wl);
    return r;
}
SHIM(PeekMessageW) {
    if (is_main_thread(c)) host_pump_events();
    uint32_t tid = cur_tid(c); QMsg m; int got;
    pthread_mutex_lock(&wl);
    Queue *q = queue_of_locked(tid);
    got = q && take(q, ARG(c, 1), ARG(c, 2), ARG(c, 3), (int)(ARG(c, 4) & 1), &m);
    pthread_mutex_unlock(&wl);
    if (got) fill_msg(ARG(c, 0), m);
    RET(c, (uint32_t)got, 5);
}
SHIM(GetMessageW) {
    uint32_t tid = cur_tid(c); QMsg m;
    int main_thread = is_main_thread(c);
    pthread_mutex_lock(&wl);
    Queue *q = queue_of_locked(tid);
    if (!q) { pthread_mutex_unlock(&wl); RET(c, 0xFFFFFFFFu, 4); return; }
    for (;;) {
        if (q && take(q, ARG(c, 1), ARG(c, 2), ARG(c, 3), 1, &m)) break;
        if (main_thread) { pthread_mutex_unlock(&wl); host_pump_events(); pthread_mutex_lock(&wl); if (take(q, ARG(c, 1), ARG(c, 2), ARG(c, 3), 1, &m)) break; }
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_nsec += 5000000; if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
        pthread_cond_timedwait(&q->cv, &wl, &ts);
    }
    pthread_mutex_unlock(&wl);
    fill_msg(ARG(c, 0), m);
    RET(c, m.msg != 0x0012 /* WM_QUIT */, 4);
}
SHIM(DispatchMessageW) { uint32_t m = ARG(c, 0); RET(c, G32(m) ? send(c, G32(m), G32(m + 4), G32(m + 8), G32(m + 12)) : 0, 1); }
SHIM(PostMessageW) {
    uint32_t h = ARG(c, 0);
    pthread_mutex_lock(&wl);
    Win *w = win_of(h);
    uint32_t tid = h ? (w && w->alive ? w->tid : 0) : cur_tid(c);
    if (tid) post_locked(tid, h, ARG(c, 1), ARG(c, 2), ARG(c, 3));
    pthread_mutex_unlock(&wl);
    if (!tid) SETERR(1400 /* ERROR_INVALID_WINDOW_HANDLE */);
    RET(c, tid != 0, 4);
}
SHIM(PostThreadMessageW) {
    pthread_mutex_lock(&wl); post_locked(ARG(c, 0), 0, ARG(c, 1), ARG(c, 2), ARG(c, 3)); pthread_mutex_unlock(&wl);
    RET(c, 1, 4);
}
SHIM(PostQuitMessage) {
    pthread_mutex_lock(&wl); post_locked(cur_tid(c), 0, 0x0012, ARG(c, 0), 0); pthread_mutex_unlock(&wl);
    RET(c, 0, 1);
}

SHIM_TABLE(window_shims,
    E(RegisterClassW) E(RegisterClassExW) E(UnregisterClassW) E(CreateWindowExW) E(DestroyWindow) E(IsWindow)
    E(DefWindowProcW) E(CallWindowProcW) E(GetWindowLongW) E(SetWindowLongW) E(GetActiveWindow) E(GetFocus)
    E(GetForegroundWindow) E(SetForegroundWindow) E(PeekMessageW) E(GetMessageW) E(DispatchMessageW)
    E(PostMessageW) E(PostThreadMessageW) E(PostQuitMessage)
)
