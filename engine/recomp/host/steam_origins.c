// Arkham Origins: the Steam API on the host, for the Steam edition (and on GOG with the A/B switch below).
//
// The Steam BatmanOrigins.exe converts to GOG's exe (tools/steam2gog.py), which imports the Steam API from
// "common.dll": GOG's Steam-on-Galaxy library. A Steam install has no common.dll, so its 16 exports land
// here instead. Behaviour follows GOG's common.dll slot for slot, always offline:
//  - every constant slot (about 200: "not available", empty strings, invalid CSteamIDs) comes from
//    steam_origins_slots.h, generated from GOG's vtables by tools/origins/steam_slots.py with its pop counts;
//  - the slots with logic are below: RemoteStorage on the same SaveData folder GOG uses (saves move freely
//    between the two editions), achievements in the same list as galaxy.c, the callbacks GOG queues
//    (UserStatsReceived/Stored, LeaderboardFindResult, EncryptedAppTicketResponse), language and DLC checks.
// Interface methods are thiscall (this = ECX) and pop their stack arguments; exports are cdecl.
//
// File ~/Library/Logs/ArkhamOrigins/host-steam-api (read at launch) uses this on GOG too (guest_modules.c).
#ifdef AO_GAME_ORIGINS
#include <dirent.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "com.h"
#include "shims.h"

#define AO_APPID 209000u
#define AO_STEAMID_LO 0xbeefbeefu                 // GOG's fixed CSteamID: individual, public universe, instance 1
#define AO_STEAMID_HI 0x01100001u

static pthread_mutex_t st_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t st_guest_str(const char *s) { uint32_t p = gmalloc((uint32_t)strlen(s) + 1); strcpy((char *)MEM + p, s); return p; }

typedef struct { ShimFn fn; const char *name; } StSlot;
#include "steam_origins_slots.h"

// ---- callbacks and call results ------------------------------------------------------------------
typedef struct { uint32_t obj; int32_t id; } StCb;
typedef struct { uint32_t obj; uint64_t call; } StCr;
typedef struct { uint32_t param; int32_t id; uint64_t call; } StEv;
static StCb cbs[256]; static int ncbs;
static StCr crs[256]; static int ncrs;
static StEv evs[64]; static int nevs;
static uint64_t next_call = 1;

static uint64_t new_call(void) { pthread_mutex_lock(&st_lock); uint64_t h = next_call++; pthread_mutex_unlock(&st_lock); return h; }
static void post(int32_t id, uint32_t param, uint64_t call) {
    pthread_mutex_lock(&st_lock);
    if (nevs < 64) evs[nevs++] = (StEv){param, id, call};
    pthread_mutex_unlock(&st_lock);
}
static uint32_t payload(uint32_t size) { uint32_t p = gmalloc(size); memset(MEM + p, 0, size); return p; }

// CCallbackBase::Run(void *param, bool ioFailure, SteamAPICall_t call) is vtable slot 0 (MSVC orders the
// overloads in reverse), thiscall, 16 bytes of arguments: exactly how GOG's SteamAPI_RunCallbacks calls it.
static void run_cb(CPU *c, uint32_t obj, uint32_t param, uint64_t call) {
    uint32_t fn = G32(G32(obj));
    uint32_t esp = REG(c, R_ESP), sp = (esp - 96) & ~15u;
    P32(sp, HOST_EXIT_THUNK); P32(sp + 4, param); P32(sp + 8, 0); P32(sp + 12, (uint32_t)call); P32(sp + 16, (uint32_t)(call >> 32));
    uint32_t eax = REG(c, R_EAX), ecx = REG(c, R_ECX), edx = REG(c, R_EDX);
    SETREG(c, R_ESP, sp); SETREG(c, R_ECX, obj);
    rt_call(c, fn);
    SETREG(c, R_ESP, esp); SETREG(c, R_EAX, eax); SETREG(c, R_ECX, ecx); SETREG(c, R_EDX, edx);
}

SHIM(SteamAPI_RunCallbacks) {
    StEv ev[64]; int n;
    pthread_mutex_lock(&st_lock); n = nevs; memcpy(ev, evs, sizeof *ev * (size_t)n); nevs = 0; pthread_mutex_unlock(&st_lock);
    for (int e = 0; e < n; e++) {
        uint32_t targets[64]; int nt = 0, result = 0;
        pthread_mutex_lock(&st_lock);
        for (int i = 0; ev[e].call && i < ncrs; i++)           // a call result registered for this call: it alone
            if (crs[i].call == ev[e].call) { targets[nt++] = crs[i].obj; crs[i] = crs[--ncrs]; result = 1; break; }
        for (int i = 0; !result && i < ncbs && nt < 64; i++)     // otherwise every callback registered for the id
            if (cbs[i].id == ev[e].id) targets[nt++] = cbs[i].obj;
        pthread_mutex_unlock(&st_lock);
        { static int k; if (k++ < 40) fprintf(stderr, "[steam] callback %d (call %llu) -> %d %s\n", ev[e].id, (unsigned long long)ev[e].call, nt, result ? "call result" : "listener(s)"); }
        for (int t = 0; t < nt; t++) {
            int alive = result;
            pthread_mutex_lock(&st_lock);
            for (int i = 0; !alive && i < ncbs; i++) alive = cbs[i].obj == targets[t] && cbs[i].id == ev[e].id;
            pthread_mutex_unlock(&st_lock);
            if (alive) run_cb(c, targets[t], ev[e].param, ev[e].call);
        }
        gfree(ev[e].param);
    }
    RET(c, 0, 0);
}
SHIM(SteamAPI_RegisterCallback) {                        // (CCallbackBase *cb, int id)
    uint32_t obj = ARG(c, 0); int32_t id = (int32_t)ARG(c, 1);
    if (obj) {
        MEM[obj + 4] |= 1;                                   // k_ECallbackFlagsRegistered
        P32(obj + 8, (uint32_t)id);
        pthread_mutex_lock(&st_lock);
        if (ncbs < 256) cbs[ncbs++] = (StCb){obj, id};
        pthread_mutex_unlock(&st_lock);
        { static int k; if (k++ < 64) fprintf(stderr, "[steam] RegisterCallback(%#x, %d)\n", obj, id); }
    }
    RET(c, 0, 0);
}
SHIM(SteamAPI_UnregisterCallback) {                      // (CCallbackBase *cb)
    uint32_t obj = ARG(c, 0);
    if (obj) {
        MEM[obj + 4] &= (uint8_t)~1u;
        pthread_mutex_lock(&st_lock);
        for (int i = 0; i < ncbs; i++) if (cbs[i].obj == obj) cbs[i--] = cbs[--ncbs];
        pthread_mutex_unlock(&st_lock);
    }
    RET(c, 0, 0);
}
SHIM(SteamAPI_RegisterCallResult) {                      // (CCallbackBase *cb, SteamAPICall_t call)
    uint32_t obj = ARG(c, 0); uint64_t call = ARG(c, 1) | (uint64_t)ARG(c, 2) << 32;
    pthread_mutex_lock(&st_lock);
    if (obj && ncrs < 256) crs[ncrs++] = (StCr){obj, call};
    pthread_mutex_unlock(&st_lock);
    RET(c, 0, 0);
}
SHIM(SteamAPI_UnregisterCallResult) {                    // (CCallbackBase *cb, SteamAPICall_t call)
    uint32_t obj = ARG(c, 0); uint64_t call = ARG(c, 1) | (uint64_t)ARG(c, 2) << 32;
    pthread_mutex_lock(&st_lock);
    for (int i = 0; i < ncrs; i++) if (crs[i].obj == obj && crs[i].call == call) crs[i--] = crs[--ncrs];
    pthread_mutex_unlock(&st_lock);
    RET(c, 0, 0);
}
SHIM(SteamAPI_Init) { fprintf(stderr, "[steam] SteamAPI_Init -> true (host Steam API, offline)\n"); RET(c, 1, 0); }
SHIM(SteamAPI_Shutdown) { RET(c, 0, 0); }
SHIM(SteamGameServer_RunCallbacks) { RET(c, 0, 0); }
SHIM(SteamGameServer_Shutdown) { RET(c, 0, 0); }

// ---- ISteamApps ----------------------------------------------------------------------------------
const char *origins_language_steam(void) __attribute__((weak));
SHIM(apps_GetCurrentGameLanguage) {                      // slot 4, ()
    static uint32_t s;
    if (!s) { s = st_guest_str(origins_language_steam ? origins_language_steam() : "english"); fprintf(stderr, "[steam] GetCurrentGameLanguage -> %s\n", (char *)MEM + s); }
    RET(c, s, 0);
}
// slots 6/7, BIsSubscribedApp / BIsDlcInstalled(AppId_t): GOG says yes to everything (its edition is complete).
// Steam installs DLC with its own content in DLC/<appid> (Cold, Cold Heart = 277830): that one depends on the folder.
static int dlc_present(uint32_t app) {
    if (app != 277830u) return 1;
    char w[96], p[1024]; struct stat st;
    snprintf(w, sizeof w, "C:\\Games\\ArkhamOrigins\\DLC\\%u", app); host_path(w, p, sizeof p);
    return !stat(p, &st) && S_ISDIR(st.st_mode);
}
SHIM(apps_BIsSubscribedApp) { uint32_t a = ARG(c, 0); int r = dlc_present(a); { static int k; if (k++ < 16) fprintf(stderr, "[steam] BIsSubscribedApp(%u) -> %d\n", a, r); } RET(c, (uint32_t)r, 1); }
SHIM(apps_BIsDlcInstalled) { uint32_t a = ARG(c, 0); int r = dlc_present(a); { static int k; if (k++ < 16) fprintf(stderr, "[steam] BIsDlcInstalled(%u) -> %d\n", a, r); } RET(c, (uint32_t)r, 1); }

// ---- ISteamRemoteStorage: files in Documents\WB Games\Batman Arkham Origins\SaveData, like GOG ---------
static int rs_path(uint32_t gname, char *out, size_t n) {
    const char *name = GSTR(gname);
    if (!name || !name[0] || strchr(name, '/') || strchr(name, '\\') || strstr(name, "..")) return 0;
    char w[600]; snprintf(w, sizeof w, "UserDocuments\\WB Games\\Batman Arkham Origins\\SaveData\\%s", name);
    host_path(w, out, n);
    return 1;
}
static void rs_dir(char *out, size_t n) { host_path("UserDocuments\\WB Games\\Batman Arkham Origins\\SaveData", out, n); }
static void mkdirs(const char *dir) {
    char p[1024]; snprintf(p, sizeof p, "%s", dir);
    for (char *s = p + 1; *s; s++) if (*s == '/') { *s = 0; mkdir(p, 0755); *s = '/'; }
    mkdir(p, 0755);
}
SHIM(rs_FileWrite) {                                     // slot 0, (name, data, int32 size) -> bool
    char p[1024], tmp[1100], dir[1024]; int ok = 0;
    int32_t size = (int32_t)ARG(c, 2);
    if (rs_path(ARG(c, 0), p, sizeof p) && size >= 0) {
        rs_dir(dir, sizeof dir); mkdirs(dir);
        snprintf(tmp, sizeof tmp, "%s.tmp", p);              // write-then-rename: a crash never leaves half a save
        FILE *f = fopen(tmp, "wb");
        if (f) {
            ok = fwrite(MEM + ARG(c, 1), 1, (size_t)size, f) == (size_t)size;
            ok = !fclose(f) && ok && !rename(tmp, p);
            if (!ok) unlink(tmp);
        }
    }
    { static int k; if (k++ < 32) fprintf(stderr, "[steam] FileWrite(%s, %d) -> %d\n", GSTR(ARG(c, 0)), size, ok); }
    RET(c, (uint32_t)ok, 3);
}
SHIM(rs_FileRead) {                                      // slot 1, (name, data, int32 size) -> int32 bytes read
    char p[1024]; int32_t got = 0, want = (int32_t)ARG(c, 2);
    if (rs_path(ARG(c, 0), p, sizeof p) && want > 0) {
        FILE *f = fopen(p, "rb");
        if (f) { got = (int32_t)fread(MEM + ARG(c, 1), 1, (size_t)want, f); fclose(f); }
    }
    { static int k; if (k++ < 32) fprintf(stderr, "[steam] FileRead(%s, %d) -> %d\n", GSTR(ARG(c, 0)), want, got); }
    RET(c, (uint32_t)got, 3);
}
SHIM(rs_FileDelete) {                                    // slot 3, (name) -> bool
    char p[1024]; int ok = rs_path(ARG(c, 0), p, sizeof p) && !unlink(p);
    fprintf(stderr, "[steam] FileDelete(%s) -> %d\n", GSTR(ARG(c, 0)), ok);
    RET(c, (uint32_t)ok, 1);
}
SHIM(rs_FileExists) {                                    // slot 10, (name) -> bool
    char p[1024]; struct stat st; int ok = rs_path(ARG(c, 0), p, sizeof p) && !stat(p, &st) && S_ISREG(st.st_mode);
    RET(c, (uint32_t)ok, 1);
}
SHIM(rs_GetFileSize) {                                   // slot 12, (name) -> int32
    char p[1024]; struct stat st; int32_t n = rs_path(ARG(c, 0), p, sizeof p) && !stat(p, &st) ? (int32_t)st.st_size : 0;
    RET(c, (uint32_t)n, 1);
}
SHIM(rs_GetFileTimestamp) {                              // slot 13, (name) -> int64 unix time
    char p[1024]; struct stat st; int64_t t = rs_path(ARG(c, 0), p, sizeof p) && !stat(p, &st) ? (int64_t)st.st_mtime : 0;
    SETREG(c, R_EDX, (uint32_t)((uint64_t)t >> 32));
    RET(c, (uint32_t)t, 1);
}
// slots 15/16: the folder's files, sorted by name (listed afresh by GetFileCount)
static char rs_names[64][256]; static int32_t rs_sizes[64]; static int rs_n;
static int name_cmp(const void *a, const void *b) { return strcmp(a, b); }
SHIM(rs_GetFileCount) {                                  // slot 15, () -> int32
    char dir[1024]; rs_dir(dir, sizeof dir);
    pthread_mutex_lock(&st_lock);
    rs_n = 0;
    DIR *d = opendir(dir);
    for (struct dirent *e; d && (e = readdir(d)) && rs_n < 64;) {
        if (e->d_name[0] == '.' || strlen(e->d_name) >= 256) continue;
        size_t l = strlen(e->d_name);
        if (l > 4 && !strcmp(e->d_name + l - 4, ".tmp")) continue;
        char p[1300]; struct stat st; snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
        if (stat(p, &st) || !S_ISREG(st.st_mode)) continue;
        snprintf(rs_names[rs_n], 256, "%s", e->d_name); rs_n++;
    }
    if (d) closedir(d);
    qsort(rs_names, (size_t)rs_n, sizeof rs_names[0], name_cmp);
    for (int i = 0; i < rs_n; i++) { char p[1300]; struct stat st; snprintf(p, sizeof p, "%s/%s", dir, rs_names[i]); rs_sizes[i] = stat(p, &st) ? 0 : (int32_t)st.st_size; }
    int n = rs_n;
    pthread_mutex_unlock(&st_lock);
    { static int k; if (k++ < 8) fprintf(stderr, "[steam] GetFileCount -> %d\n", n); }
    RET(c, (uint32_t)n, 0);
}
SHIM(rs_GetFileNameAndSize) {                            // slot 16, (int i, int32 *size) -> const char *
    static uint32_t buf; if (!buf) buf = gmalloc(256);
    int i = (int)ARG(c, 0); uint32_t ps = ARG(c, 1);
    pthread_mutex_lock(&st_lock);
    int ok = i >= 0 && i < rs_n;
    strcpy((char *)MEM + buf, ok ? rs_names[i] : "");
    if (ps) P32(ps, ok ? (uint32_t)rs_sizes[i] : 0);
    pthread_mutex_unlock(&st_lock);
    RET(c, buf, 2);
}
SHIM(rs_GetQuota) {                                      // slot 17, (int32 *total, int32 *available) -> bool: 100 MB, as GOG
    if (ARG(c, 0)) P32(ARG(c, 0), 0x6400000u);
    if (ARG(c, 1)) P32(ARG(c, 1), 0x6400000u);
    RET(c, 1, 2);
}

// ---- ISteamUser ------------------------------------------------------------------------------------
SHIM(user_GetSteamID) {                                  // slot 2, CSteamID through the hidden pointer
    uint32_t p = ARG(c, 0); P32(p, AO_STEAMID_LO); P32(p + 4, AO_STEAMID_HI);
    RET(c, p, 1);
}
static uint8_t ticket[1024]; static uint32_t ticket_n;
SHIM(user_RequestEncryptedAppTicket) {                   // slot 20, (void *data, int size) -> SteamAPICall_t; queues 154
    uint32_t n = ARG(c, 1) < sizeof ticket ? ARG(c, 1) : (uint32_t)sizeof ticket;
    if (ARG(c, 0)) memcpy(ticket, MEM + ARG(c, 0), n);
    ticket_n = n;
    uint64_t h = new_call(); uint32_t p = payload(8); P32(p, 1 /* k_EResultOK */);
    post(154, p, h);
    SETREG(c, R_EDX, (uint32_t)(h >> 32));
    RET(c, (uint32_t)h, 2);
}
SHIM(user_GetEncryptedAppTicket) {                       // slot 21, (void *buf, int max, uint32 *len) -> bool (as GOG: echoes the request data)
    if ((int32_t)ARG(c, 1) < 0x13) { RET(c, 0, 3); return; }
    uint32_t n = ticket_n < ARG(c, 1) ? ticket_n : ARG(c, 1);
    if (ARG(c, 0)) memcpy(MEM + ARG(c, 0), ticket, n);
    if (ARG(c, 2)) P32(ARG(c, 2), 0x13);
    RET(c, 1, 3);
}

// ---- ISteamUserStats -------------------------------------------------------------------------------
int origins_ach_op(const char *name, int op);
static uint32_t stats_received(uint32_t id_lo, uint32_t id_hi) {   // UserStatsReceived_t, MSVC layout (24 bytes)
    uint32_t p = payload(24);
    P32(p, AO_APPID); P32(p + 8, 1 /* k_EResultOK */); P32(p + 16, id_lo); P32(p + 20, id_hi);
    return p;
}
SHIM(stats_RequestCurrentStats) {                        // slot 0, () -> bool; queues 1101
    origins_ach_op(NULL, 0);
    post(1101, stats_received(0, 0), new_call());          // GOG fills an invalid CSteamID here
    RET(c, 1, 0);
}
SHIM(stats_GetAchievement) {                             // slot 6, (name, bool *achieved) -> bool
    const char *n = GSTR(ARG(c, 0));
    if (ARG(c, 1)) MEM[ARG(c, 1)] = (uint8_t)(n && origins_ach_op(n, 0));
    RET(c, n != NULL, 2);
}
SHIM(stats_SetAchievement) { const char *n = GSTR(ARG(c, 0)); if (n) origins_ach_op(n, 1); RET(c, n != NULL, 1); }   // slot 7
SHIM(stats_ClearAchievement) { const char *n = GSTR(ARG(c, 0)); if (n) origins_ach_op(n, 2); RET(c, n != NULL, 1); } // slot 8
SHIM(stats_GetAchievementAndUnlockTime) {                // slot 9, (name, bool *achieved, uint32 *time) -> bool
    const char *n = GSTR(ARG(c, 0));
    if (ARG(c, 1)) MEM[ARG(c, 1)] = (uint8_t)(n && origins_ach_op(n, 0));
    if (ARG(c, 2)) P32(ARG(c, 2), 0);
    RET(c, n != NULL, 3);
}
SHIM(stats_StoreStats) {                                 // slot 10, () -> bool; queues 1102
    origins_ach_op(NULL, 3);
    uint32_t p = payload(16); P32(p, AO_APPID); P32(p + 8, 1);
    post(1102, p, new_call());
    RET(c, 1, 0);
}
SHIM(stats_GetAchievementDisplayAttribute) {             // slot 12, (name, key) -> const char *
    static uint32_t empty, zero; if (!empty) { empty = st_guest_str(""); zero = st_guest_str("0"); }
    const char *k = GSTR(ARG(c, 1));
    RET(c, k && !strcmp(k, "hidden") ? zero : empty, 2);
}
SHIM(stats_GetAchievementName) {                         // slot 15, (uint32 i) -> const char * (GetNumAchievements is 0, as GOG)
    static uint32_t empty; if (!empty) empty = st_guest_str("");
    { static int k; if (k++ < 4) fprintf(stderr, "[steam] GetAchievementName(%u)\n", ARG(c, 0)); }
    RET(c, empty, 1);
}
SHIM(stats_RequestUserStats) {                           // slot 16, (CSteamID) -> SteamAPICall_t; queues 1101
    uint64_t h = new_call();
    post(1101, stats_received(ARG(c, 0), ARG(c, 1)), h);
    SETREG(c, R_EDX, (uint32_t)(h >> 32));
    RET(c, (uint32_t)h, 2);
}
SHIM(stats_GetUserStatFloat) { if (ARG(c, 3)) P32(ARG(c, 3), 0x3f800000u); RET(c, 1, 4); }   // slot 17, (CSteamID, name, float *) as GOG: 1.0
SHIM(stats_GetUserStatInt) { if (ARG(c, 3)) P32(ARG(c, 3), 1); RET(c, 1, 4); }               // slot 18, (CSteamID, name, int32 *) as GOG: 1
SHIM(stats_FindLeaderboard) {                            // slot 23, (name) -> SteamAPICall_t; queues 1104 (found, handle 1)
    uint64_t h = new_call(); uint32_t p = payload(16); P32(p, 1); MEM[p + 8] = 1;
    post(1104, p, h);
    SETREG(c, R_EDX, (uint32_t)(h >> 32));
    RET(c, (uint32_t)h, 1);
}

// ---- ISteamUtils / ISteamFriends / ISteamMatchmakingServers --------------------------------------
SHIM(utils_GetAppID) { RET(c, AO_APPID, 0); }            // slot 9
SHIM(friends_GetPersonaName) {                           // slot 0 (GOG: the Windows user name)
    static uint32_t s; if (!s) { const char *u = getenv("USER"); s = st_guest_str(u && u[0] ? u : "Player"); }
    RET(c, s, 0);
}
static uint32_t empty_str(void) { static uint32_t s; if (!s) s = st_guest_str(""); return s; }
SHIM(friends_str_p8) { RET(c, empty_str(), 2); }         // slots 7, 13, 14: (CSteamID) -> ""
SHIM(friends_str_p12) { RET(c, empty_str(), 3); }        // slots 9, 38, 40: (CSteamID, int) -> ""
SHIM(mms_dtor) { RET(c, REG(c, R_ECX), 1); }             // slot 17, scalar deleting destructor: objects are static

// ---- interface objects ---------------------------------------------------------------------------
typedef struct { int slot; ShimFn fn; const char *name; } StHand;
static void st_missing(CPU *c) {
    fprintf(stderr, "[steam] unimplemented Steam interface slot called (return %#x)\n", G32(REG(c, R_ESP)));
    rt_trap(c, TRAP_IMPORT, 0);
}
static uint32_t make_iface(const char *iface, const StSlot *gen, int n, const StHand *h, int nh, uint32_t objsize) {
    uint32_t vt = gmalloc(4u * (uint32_t)n);
    for (int i = 0; i < n; i++) {
        char nm[128];
        if (gen[i].fn) { snprintf(nm, sizeof nm, "steam::%s::%d::%s", iface, i, gen[i].name); P32(vt + 4u * (uint32_t)i, host_thunk(nm, gen[i].fn)); }
        else { snprintf(nm, sizeof nm, "steam::%s::%d::missing", iface, i); P32(vt + 4u * (uint32_t)i, host_thunk(nm, st_missing)); }
    }
    for (int i = 0; i < nh; i++) {
        char nm[128]; snprintf(nm, sizeof nm, "steam::%s::%s", iface, h[i].name);
        if (gen[h[i].slot].fn) fprintf(stderr, "[steam] %s slot %d is generated and hand-written\n", iface, h[i].slot);
        P32(vt + 4u * (uint32_t)h[i].slot, host_thunk(nm, h[i].fn));
    }
    uint32_t obj = payload(objsize); P32(obj, vt);
    return obj;
}
#define N(a) ((int)(sizeof a / sizeof *a))
#define H(s, f) {s, f##_, #f}
static uint32_t o_apps, o_rs, o_user, o_stats, o_utils, o_friends, o_mms;
static void make_ifaces(void) {
    pthread_mutex_lock(&st_lock);
    if (!o_apps) {
        static const StHand apps[] = {H(4, apps_GetCurrentGameLanguage), H(6, apps_BIsSubscribedApp), H(7, apps_BIsDlcInstalled)};
        static const StHand rs[] = {H(0, rs_FileWrite), H(1, rs_FileRead), H(3, rs_FileDelete), H(10, rs_FileExists), H(12, rs_GetFileSize),
                                    H(13, rs_GetFileTimestamp), H(15, rs_GetFileCount), H(16, rs_GetFileNameAndSize), H(17, rs_GetQuota)};
        static const StHand user[] = {H(2, user_GetSteamID), H(20, user_RequestEncryptedAppTicket), H(21, user_GetEncryptedAppTicket)};
        static const StHand stats[] = {H(0, stats_RequestCurrentStats), H(6, stats_GetAchievement), H(7, stats_SetAchievement), H(8, stats_ClearAchievement),
                                       H(9, stats_GetAchievementAndUnlockTime), H(10, stats_StoreStats), H(12, stats_GetAchievementDisplayAttribute),
                                       H(15, stats_GetAchievementName), H(16, stats_RequestUserStats), H(17, stats_GetUserStatFloat),
                                       H(18, stats_GetUserStatInt), H(23, stats_FindLeaderboard)};
        static const StHand utils[] = {H(9, utils_GetAppID)};
        static const StHand friends[] = {H(0, friends_GetPersonaName), H(7, friends_str_p8), H(9, friends_str_p12), H(13, friends_str_p8),
                                         H(14, friends_str_p8), H(38, friends_str_p12), H(40, friends_str_p12)};
        static const StHand mms[] = {H(17, mms_dtor)};
        o_rs = make_iface("ISteamRemoteStorage", st_rs, N(st_rs), rs, N(rs), 16);
        o_user = make_iface("ISteamUser", st_user, N(st_user), user, N(user), 0x1c);
        o_stats = make_iface("ISteamUserStats", st_stats, N(st_stats), stats, N(stats), 16);
        o_utils = make_iface("ISteamUtils", st_utils, N(st_utils), utils, N(utils), 16);
        o_friends = make_iface("ISteamFriends", st_friends, N(st_friends), friends, N(friends), 16);
        o_mms = make_iface("ISteamMatchmakingServers", st_mms, N(st_mms), mms, N(mms), 16);
        o_apps = make_iface("ISteamApps", st_apps, N(st_apps), apps, N(apps), 16);
    }
    pthread_mutex_unlock(&st_lock);
}
SHIM(SteamApps) { make_ifaces(); RET(c, o_apps, 0); }
SHIM(SteamRemoteStorage) { make_ifaces(); RET(c, o_rs, 0); }
SHIM(SteamUser) { make_ifaces(); RET(c, o_user, 0); }
SHIM(SteamUserStats) { make_ifaces(); RET(c, o_stats, 0); }
SHIM(SteamUtils) { make_ifaces(); RET(c, o_utils, 0); }
SHIM(SteamFriends) { make_ifaces(); RET(c, o_friends, 0); }
SHIM(SteamMatchmakingServers) { make_ifaces(); RET(c, o_mms, 0); }

SHIM_TABLE(steam_origins_shims,
    E(SteamAPI_Init) E(SteamAPI_Shutdown) E(SteamAPI_RunCallbacks) E(SteamAPI_RegisterCallback) E(SteamAPI_UnregisterCallback)
    E(SteamAPI_RegisterCallResult) E(SteamAPI_UnregisterCallResult) E(SteamGameServer_RunCallbacks) E(SteamGameServer_Shutdown)
    E(SteamApps) E(SteamRemoteStorage) E(SteamUser) E(SteamUserStats) E(SteamUtils) E(SteamFriends) E(SteamMatchmakingServers))
#endif
