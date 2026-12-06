// GOG Galaxy emulation for Arkham Origins.
//
// The game links the Steam API from GOG's common.dll, which is recompiled as a guest module. common.dll
// implements Steam on top of 8 Galaxy.dll exports; this file provides those exports and the Galaxy
// objects they return, as an always-signed-in, offline Galaxy.
//
// Galaxy objects are C++ interfaces: methods are thiscall (this in ECX) and the callee pops exactly its
// stack arguments. Every slot's pop count below was measured from the shipped Galaxy.dll implementation
// vtables (PeerUserFacade, FriendsFacade, StatsFacade, AppsFacade, FacadeListenerRegistrar: the first
// `ret N` of each method) and matches the call sites in common.dll. Slots common.dll never calls trap
// with their name instead of guessing a behaviour.
//
// Listener callbacks (sign-in, stats retrieve/store) are queued and delivered from ProcessData(), which
// common.dll calls from SteamAPI_RunCallbacks on the game thread, like the real SDK. The listener
// interfaces' pop counts were measured the same way from common.dll's listener vtables.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include "com.h"
#include "shims.h"

void host_path(const char *win, char *out, size_t n);

// ListenerType values registered by common.dll (Galaxy SDK enum)
enum { LT_AUTH = 7, LT_STATS_RETRIEVE = 12, LT_STATS_STORE = 13 };
#define FAKE_GALAXY_ID_LO 0x00000001u            // GalaxyID: user id 1, ID_TYPE_USER (2) in the top bits
#define FAKE_GALAXY_ID_HI 0x02000000u

static pthread_mutex_t gx_lock = PTHREAD_MUTEX_INITIALIZER;

// ---- calling guest listener methods (thiscall) -------------------------------------------------
static void guest_thiscall(CPU *c, uint32_t obj, int slot, const uint32_t *args, int nargs) {
    uint32_t fn = G32(G32(obj) + 4u * (uint32_t)slot);
    uint32_t esp = REG(c, R_ESP), sp = (esp - 64 - 4u * (uint32_t)nargs) & ~15u;
    P32(sp, HOST_EXIT_THUNK);
    for (int i = 0; i < nargs; i++) P32(sp + 4 + 4u * (uint32_t)i, args[i]);
    uint32_t eax = REG(c, R_EAX), ecx = REG(c, R_ECX), edx = REG(c, R_EDX);
    SETREG(c, R_ESP, sp); SETREG(c, R_ECX, obj);
    rt_call(c, fn);
    SETREG(c, R_ESP, esp); SETREG(c, R_EAX, eax); SETREG(c, R_ECX, ecx); SETREG(c, R_EDX, edx);
}

// ---- listeners -----------------------------------------------------------------------------------
typedef struct { int type; uint32_t obj; } Listener;
static Listener listeners[64]; static int nlisteners;
typedef struct { int type; uint32_t explicit_obj; int slot; uint32_t args[3]; int nargs; } Pending;
static Pending pending[64]; static int npending;

static void queue(int type, uint32_t explicit_obj, int slot, const uint32_t *args, int nargs) {
    pthread_mutex_lock(&gx_lock);
    if (npending < 64) {
        Pending *p = &pending[npending++];
        p->type = type; p->explicit_obj = explicit_obj; p->slot = slot; p->nargs = nargs;
        for (int i = 0; i < nargs; i++) p->args[i] = args[i];
    }
    pthread_mutex_unlock(&gx_lock);
}

// ---- achievements (persisted as one API name per line in the user directory) ------------------------
static char ach[256][64]; static int nach; static int ach_loaded;
static void ach_path(char *out, size_t n) { host_path("UserDocuments\\galaxy_achievements.txt", out, n); }
static void ach_load(void) {
    if (ach_loaded) return;
    ach_loaded = 1;
    char p[1024]; ach_path(p, sizeof p);
    FILE *f = fopen(p, "r");
    if (!f) return;
    char line[128];
    while (nach < 256 && fgets(line, sizeof line, f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (line[0]) snprintf(ach[nach++], sizeof ach[0], "%s", line);
    }
    fclose(f);
}
static void ach_save(void) {
    char p[1024]; ach_path(p, sizeof p);
    FILE *f = fopen(p, "w");
    if (!f) return;
    for (int i = 0; i < nach; i++) fprintf(f, "%s\n", ach[i]);
    fclose(f);
}
static int ach_find(const char *n) { for (int i = 0; i < nach; i++) if (!strcmp(ach[i], n)) return i; return -1; }
// Shared with the host Steam API (steam_origins.c), so GOG and Steam installs keep one achievement list.
// op: 0 = query, 1 = unlock, 2 = clear, 3 = save to disk. Returns whether `name` is unlocked (after the op).
int origins_ach_op(const char *name, int op) {
    pthread_mutex_lock(&gx_lock); ach_load();
    int i = name ? ach_find(name) : -1;
    if (op == 1 && name && i < 0 && nach < 256) { snprintf(ach[nach], sizeof ach[0], "%s", name); i = nach++; fprintf(stderr, "[steam] achievement unlocked: %s\n", name); }
    if (op == 2 && i >= 0) { memmove(ach[i], ach[i + 1], sizeof ach[0] * (size_t)(nach - i - 1)); nach--; i = -1; }
    if (op == 3) ach_save();
    pthread_mutex_unlock(&gx_lock);
    return i >= 0;
}

// ---- object construction -------------------------------------------------------------------------
static void gx_missing(CPU *c) {
    fprintf(stderr, "[galaxy] unimplemented Galaxy method called (return %#x)\n", G32(REG(c, R_ESP)));
    rt_trap(c, TRAP_IMPORT, 0);
}
typedef struct { int slot; ShimFn fn; const char *name; } Slot;
static uint32_t make_object(const char *iface, int nslots, const Slot *s, int n) {
    uint32_t vt = gmalloc(4u * (uint32_t)nslots), missing = host_thunk(iface, gx_missing);
    for (int i = 0; i < nslots; i++) P32(vt + 4u * (uint32_t)i, missing);
    for (int i = 0; i < n; i++) {
        char nm[96]; snprintf(nm, sizeof nm, "galaxy::%s::%s", iface, s[i].name);
        P32(vt + 4u * (uint32_t)s[i].slot, host_thunk(nm, s[i].fn));
    }
    uint32_t obj = gmalloc(16); memset(MEM + obj, 0, 16); P32(obj, vt);
    return obj;
}
static uint32_t guest_str(const char *s) { uint32_t p = gmalloc((uint32_t)strlen(s) + 1); strcpy((char *)MEM + p, s); return p; }

// thiscall methods: this = ECX, arguments from ARG(c, 0), RET pops `bytes / 4` stack words
SHIM(gx_dtor) { RET(c, REG(c, R_ECX), 1); }                          // deleting destructor (flags): objects are static

// IUser (PeerUserFacade): slot 6 = SignInGalaxy(bool requireOnline, IAuthListener *listener), 8 bytes
SHIM(user_SignInGalaxy) {
    fprintf(stderr, "[galaxy] SignInGalaxy -> signed in (offline)\n");
    queue(LT_AUTH, ARG(c, 1), 1 /* OnAuthSuccess() */, NULL, 0);
    RET(c, 0, 2);
}
// IFriends (FriendsFacade): slot 5 = GetPersonaName(), 0 bytes
static uint32_t persona;
SHIM(friends_GetPersonaName) {
    if (!persona) { const char *u = getenv("USER"); persona = guest_str(u && u[0] ? u : "Player"); }
    RET(c, persona, 0);
}
// IApps (AppsFacade): slot 1 = IsDlcInstalled(ProductID: uint64), 8 bytes; slot 2 = GetCurrentGameLanguage(ProductID), 8 bytes.
// The GOG offline installer ships the complete game including its DLC packages.
SHIM(apps_IsDlcInstalled) { fprintf(stderr, "[galaxy] IsDlcInstalled(%u) -> true\n", ARG(c, 0)); RET(c, 1, 2); }
static uint32_t language;
const char *origins_language_steam(void) __attribute__((weak));   // shims_origins.c: the game's language setting
SHIM(apps_GetCurrentGameLanguage) {
    if (!language) language = guest_str(origins_language_steam ? origins_language_steam() : "english");
    { static int n; if (n++ < 4) fprintf(stderr, "[galaxy] GetCurrentGameLanguage -> %s\n", (char *)MEM + language); }
    RET(c, language, 2);
}
// IStats (StatsFacade)
// slot 1 = RequestUserStatsAndAchievements(GalaxyID userID, IUserStatsAndAchievementsRetrieveListener *), 12 bytes
SHIM(stats_Request) {
    uint32_t id[2] = {ARG(c, 0), ARG(c, 1)};
    if (!id[0] && !id[1]) { id[0] = FAKE_GALAXY_ID_LO; id[1] = FAKE_GALAXY_ID_HI; }
    pthread_mutex_lock(&gx_lock); ach_load(); pthread_mutex_unlock(&gx_lock);
    queue(LT_STATS_RETRIEVE, ARG(c, 2), 1 /* OnUserStatsAndAchievementsRetrieveSuccess(GalaxyID) */, id, 2);
    RET(c, 0, 3);
}
// slot 7 = GetAchievement(const char *name, bool &unlocked, uint32 &unlockTime, GalaxyID userID), 20 bytes
SHIM(stats_GetAchievement) {
    const char *n = GSTR(ARG(c, 0));
    pthread_mutex_lock(&gx_lock); ach_load(); int have = n && ach_find(n) >= 0; pthread_mutex_unlock(&gx_lock);
    if (ARG(c, 1)) MEM[ARG(c, 1)] = (uint8_t)have;
    if (ARG(c, 2)) P32(ARG(c, 2), 0);
    RET(c, 0, 5);
}
// slot 8 = SetAchievement(const char *name), 4 bytes
SHIM(stats_SetAchievement) {
    const char *n = GSTR(ARG(c, 0));
    pthread_mutex_lock(&gx_lock); ach_load();
    if (n && ach_find(n) < 0 && nach < 256) { snprintf(ach[nach++], sizeof ach[0], "%s", n); fprintf(stderr, "[galaxy] achievement unlocked: %s\n", n); }
    pthread_mutex_unlock(&gx_lock);
    RET(c, 0, 1);
}
// slot 9 = ClearAchievement(const char *name), 4 bytes
SHIM(stats_ClearAchievement) {
    const char *n = GSTR(ARG(c, 0));
    pthread_mutex_lock(&gx_lock); ach_load();
    int i = n ? ach_find(n) : -1;
    if (i >= 0) { memmove(ach[i], ach[i + 1], sizeof ach[0] * (size_t)(nach - i - 1)); nach--; }
    pthread_mutex_unlock(&gx_lock);
    RET(c, 0, 1);
}
// slot 10 = StoreStatsAndAchievements(IStatsAndAchievementsStoreListener *), 4 bytes
SHIM(stats_Store) {
    pthread_mutex_lock(&gx_lock); ach_save(); pthread_mutex_unlock(&gx_lock);
    queue(LT_STATS_STORE, ARG(c, 0), 1 /* OnUserStatsAndAchievementsStoreSuccess() */, NULL, 0);
    RET(c, 0, 1);
}
// IListenerRegistrar (FacadeListenerRegistrar): slot 1 = Register(ListenerType, IGalaxyListener *), slot 2 = Unregister, 8 bytes each
SHIM(reg_Register) {
    pthread_mutex_lock(&gx_lock);
    if (nlisteners < 64) { listeners[nlisteners].type = (int)ARG(c, 0); listeners[nlisteners].obj = ARG(c, 1); nlisteners++; }
    pthread_mutex_unlock(&gx_lock);
    RET(c, 0, 2);
}
SHIM(reg_Unregister) {
    pthread_mutex_lock(&gx_lock);
    for (int i = 0; i < nlisteners; i++)
        if (listeners[i].type == (int)ARG(c, 0) && listeners[i].obj == ARG(c, 1)) { listeners[i] = listeners[--nlisteners]; break; }
    pthread_mutex_unlock(&gx_lock);
    RET(c, 0, 2);
}

static uint32_t o_user, o_friends, o_stats, o_apps, o_registrar;
static void make_objects(void) {
    if (o_user) return;
    static const Slot user[] = {{0, gx_dtor_, "~IUser"}, {6, user_SignInGalaxy_, "SignInGalaxy"}};
    static const Slot friends[] = {{0, gx_dtor_, "~IFriends"}, {5, friends_GetPersonaName_, "GetPersonaName"}};
    static const Slot apps[] = {{0, gx_dtor_, "~IApps"}, {1, apps_IsDlcInstalled_, "IsDlcInstalled"},
                                {2, apps_GetCurrentGameLanguage_, "GetCurrentGameLanguage"}};
    static const Slot stats[] = {{0, gx_dtor_, "~IStats"}, {1, stats_Request_, "RequestUserStatsAndAchievements"},
                                 {7, stats_GetAchievement_, "GetAchievement"}, {8, stats_SetAchievement_, "SetAchievement"},
                                 {9, stats_ClearAchievement_, "ClearAchievement"}, {10, stats_Store_, "StoreStatsAndAchievements"}};
    static const Slot reg[] = {{0, gx_dtor_, "~IListenerRegistrar"}, {1, reg_Register_, "Register"}, {2, reg_Unregister_, "Unregister"}};
    o_user = make_object("IUser", 28, user, 2);
    o_friends = make_object("IFriends", 39, friends, 2);
    o_apps = make_object("IApps", 4, apps, 3);
    o_stats = make_object("IStats", 35, stats, 6);
    o_registrar = make_object("IListenerRegistrar", 3, reg, 3);
}

// ---- Galaxy.dll exports (cdecl) -------------------------------------------------------------------
SHIM(gx_Init) { pthread_mutex_lock(&gx_lock); make_objects(); pthread_mutex_unlock(&gx_lock); fprintf(stderr, "[galaxy] Init (offline emulation)\n"); RET(c, 0, 0); }
SHIM(gx_Shutdown) { RET(c, 0, 0); }
#define ACCESSOR(n, o) SHIM(gx_##n) { pthread_mutex_lock(&gx_lock); make_objects(); pthread_mutex_unlock(&gx_lock); RET(c, o, 0); }
ACCESSOR(User, o_user) ACCESSOR(Friends, o_friends) ACCESSOR(Stats, o_stats) ACCESSOR(Apps, o_apps) ACCESSOR(ListenerRegistrar, o_registrar)
SHIM(gx_ProcessData) {
    for (;;) {
        pthread_mutex_lock(&gx_lock);
        if (!npending) { pthread_mutex_unlock(&gx_lock); break; }
        Pending p = pending[0];
        memmove(pending, pending + 1, sizeof *pending * (size_t)--npending);
        uint32_t targets[64]; int nt = 0;
        if (p.explicit_obj) targets[nt++] = p.explicit_obj;
        else for (int i = 0; i < nlisteners; i++) if (listeners[i].type == p.type) targets[nt++] = listeners[i].obj;
        pthread_mutex_unlock(&gx_lock);
        for (int i = 0; i < nt; i++) guest_thiscall(c, targets[i], p.slot, p.args, p.nargs);
    }
    RET(c, 0, 0);
}

SHIM_TABLE(galaxy_shims,
    { "?Init@api@galaxy@@YAXABUInitOptions@12@@Z", gx_Init_ },
    { "?Shutdown@api@galaxy@@YAXXZ", gx_Shutdown_ },
    { "?ProcessData@api@galaxy@@YAXXZ", gx_ProcessData_ },
    { "?User@api@galaxy@@YAPAVIUser@12@XZ", gx_User_ },
    { "?Friends@api@galaxy@@YAPAVIFriends@12@XZ", gx_Friends_ },
    { "?Stats@api@galaxy@@YAPAVIStats@12@XZ", gx_Stats_ },
    { "?Apps@api@galaxy@@YAPAVIApps@12@XZ", gx_Apps_ },
    { "?ListenerRegistrar@api@galaxy@@YAPAVIListenerRegistrar@12@XZ", gx_ListenerRegistrar_ },
)
