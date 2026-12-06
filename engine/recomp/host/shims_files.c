// Files, directories, find-first/next, attributes and INI profile functions.
// Windows paths map onto the host: '\' -> '/', a drive letter or the game's install path maps to
// AO_ROOT (default: the current directory, which holds Data/ and the INIs).
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include "shims.h"

__attribute__((weak)) const char *host_game_dir(void) { return "ArkhamOrigins"; }
static const char *game_dir_name(void) { return host_game_dir(); }
void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) __attribute__((weak));
void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) { (void)fn; (void)err; (void)nbytes; (void)ov; }

static void a2w_write(uint32_t dst, const char *s, size_t max_chars) {
    size_t i = 0;
    for (; i + 1 < max_chars && s[i]; i++) {
        uint16_t ch = (uint8_t)s[i];
        memcpy(MEM + dst + 2 * i, &ch, 2);
    }
    if (max_chars) { uint16_t z = 0; memcpy(MEM + dst + 2 * i, &z, 2); }
}

// The game data under the root is read-only, and UE3 probes thousands of missing or differently-cased
// paths there: remember each resolution (directory scans dominated start-up). User-dir paths are live.
typedef struct PathMemo { char *in, *out; struct PathMemo *next; } PathMemo;
static PathMemo *path_memo[8192];
static pthread_mutex_t path_memo_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned path_hash(const char *s) { unsigned h = 2166136261u; for (; *s; s++) h = (h ^ (uint8_t)*s) * 16777619u; return h & 8191; }
static void existing_path_case_uncached(const char *path,char *out,size_t n);
static void existing_path_case(const char *path,char *out,size_t n) {
    if (!n) return;
    const char *root = getenv("AO_ROOT");
    size_t rl = root ? strlen(root) : 0;
    const char *ud = getenv("AO_USER_DIR");
    int cacheable = rl && !strncmp(path, root, rl) && (path[rl] == '/' || !path[rl]) &&
                    !(ud && ud[0] && !strncmp(path, ud, strlen(ud)));
    if (!cacheable) { existing_path_case_uncached(path, out, n); return; }
    if (n > 1024) n = 1024;
    unsigned h = path_hash(path);
    pthread_mutex_lock(&path_memo_lock);
    for (PathMemo *m = path_memo[h]; m; m = m->next)
        if (!strcmp(m->in, path)) { snprintf(out, n, "%s", m->out); pthread_mutex_unlock(&path_memo_lock); return; }
    pthread_mutex_unlock(&path_memo_lock);
    char res[1024];
    existing_path_case_uncached(path, res, sizeof res);
    // Missing paths are remembered too: the resolved string is exactly what a later create would use.
    PathMemo *m = malloc(sizeof *m); m->in = strdup(path); m->out = strdup(res);
    pthread_mutex_lock(&path_memo_lock); m->next = path_memo[h]; path_memo[h] = m; pthread_mutex_unlock(&path_memo_lock);
    snprintf(out, n, "%s", res);
}
static void existing_path_case_uncached(const char *path,char *out,size_t n) {
    if (!n) return;
    struct stat st;
    if (!lstat(path,&st)) { snprintf(out,n,"%s",path); return; }
    char result[1024]="",part[1024],candidate[1024];
    const char *p=path;
    if (*p=='/') { strcpy(result,"/"); p++; }
    while (*p) {
        while (*p=='/') p++;
        if (!*p) break;
        const char *end=strchr(p,'/');size_t length=end?(size_t)(end-p):strlen(p);
        if (length>=sizeof part) break;
        memcpy(part,p,length);part[length]=0;
        size_t used=strlen(result);const char *slash=used&&result[used-1]!='/'?"/":"";
        snprintf(candidate,sizeof candidate,"%s%s%s",result,slash,part);
        if (lstat(candidate,&st)) {
            DIR *directory=opendir(result[0]?result:".");
            if (directory) {
                struct dirent *entry;
                while ((entry=readdir(directory))) if (!strcasecmp(entry->d_name,part)) {
                    snprintf(part,sizeof part,"%s",entry->d_name);break;
                }
                closedir(directory);
            }
        }
        snprintf(candidate,sizeof candidate,"%s%s%s",result,slash,part);
        snprintf(result,sizeof result,"%s",candidate);
        p=end?end+1:p+length;
    }
    snprintf(out,n,"%s",result);
}

// UE3 runs from Binaries\Win32 and opens "..\..\BmGame\..." relative to it: the virtual current
// directory is C:\Games\ArkhamOrigins\Binaries\Win32, and "." / ".." segments are collapsed here.
#define CWD_SUB "\\Binaries\\Win32"
static void win_normalize(const char *in, char *out, size_t n) {
    char buf[1024];
    if (in[0] && in[1] == ':') snprintf(buf, sizeof buf, "%s", in);
    else if (in[0] == '\\' || in[0] == '/') snprintf(buf, sizeof buf, "C:%s", in);
    else if (!strncasecmp(in, "UserDocuments", 13) && (!in[13] || in[13] == '\\' || in[13] == '/')) { snprintf(out, n, "%s", in); return; }
    else snprintf(buf, sizeof buf, "C:\\Games\\ArkhamOrigins" CWD_SUB "\\%s", in);
    const char *seg[128]; size_t len[128]; int ns = 0;
    for (char *p = buf + 2; *p;) {
        while (*p == '\\' || *p == '/') p++;
        if (!*p) break;
        char *e = p; while (*e && *e != '\\' && *e != '/') e++;
        size_t l = (size_t)(e - p);
        if (l == 1 && p[0] == '.') {}
        else if (l == 2 && p[0] == '.' && p[1] == '.') { if (ns) ns--; }
        else if (ns < 128) { seg[ns] = p; len[ns] = l; ns++; }
        p = e;
    }
    size_t k = (size_t)snprintf(out, n, "%c:", buf[0]);
    for (int i = 0; i < ns && k + len[i] + 2 < n; i++) { out[k++] = '\\'; memcpy(out + k, seg[i], len[i]); k += len[i]; }
    if (ns == 0 && k + 1 < n) out[k++] = '\\';
    out[k] = 0;
}
void host_path(const char *win, char *out, size_t n) {
    if (!n) return;
    if (!win) { out[0]=0; return; }
    char norm[1024]; win_normalize(win, norm, sizeof norm); win = norm;
    const char *root = getenv("AO_ROOT");
    const char *user_dir = getenv("AO_USER_DIR");
    char tmp[1024]; size_t k = 0;
    const char *p = win;
    if (p[0] && p[1] == ':') {                         // "C:\Games\ArkhamOrigins\x" -> root + rest
        p += 2;
        const char *game=NULL; size_t glen=0;
        for (const char *q=p;*q;q++) if (q==p||q[-1]=='\\'||q[-1]=='/') {
            if (!strncasecmp(q,"ArkhamOrigins",13) && (!q[13]||q[13]=='\\'||q[13]=='/')) { game=q; glen=13; break; }
        }
        if (game) { p=game+glen; if (*p) p++; }
        else if (*p == '\\'||*p=='/') p++;
        if (user_dir && user_dir[0] && !strncasecmp(p, "UserDocuments", 13) &&
            (!p[13] || p[13] == '\\' || p[13] == '/')) {
            p += 13;
            if (*p == '\\' || *p == '/') p++;
            k = (size_t)snprintf(tmp, sizeof tmp, *p ? "%s/" : "%s", user_dir);
        } else {
            k = (size_t)snprintf(tmp, sizeof tmp, "%s/", root ? root : ".");
        }
        if (k>=sizeof tmp) k=sizeof tmp-1;
    } else if (user_dir && user_dir[0] && !strncasecmp(p, "UserDocuments", 13) &&
               (!p[13] || p[13] == '\\' || p[13] == '/')) {
        p += 13;
        if (*p == '\\' || *p == '/') p++;
        k = (size_t)snprintf(tmp, sizeof tmp, *p ? "%s/" : "%s", user_dir);
        if (k>=sizeof tmp) k=sizeof tmp-1;
    }
    for (; *p && k < sizeof tmp - 1; p++) tmp[k++] = *p == '\\' ? '/' : *p;
    tmp[k] = 0;
    existing_path_case(tmp,out,n);
}

void w2a(uint32_t w, char *out, size_t n) {
    size_t i = 0; uint16_t ch;
    for (; i < n - 1; i++) { memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) break; out[i] = ch < 0x80 ? (char)ch : '?'; }
    out[i] = 0;
}
uint32_t wlen(uint32_t w) { uint32_t i = 0; uint16_t ch; for (;; i++) { memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) return i; } }

static int trace_files(void) { static int t = -1; if (t < 0) t = getenv("AO_TRACE_FILES") != NULL; return t; }

// ---- files -----------------------------------------------------------------------------------
// A file object is referenced by its handle-table slot and by every shim call using it.
// CloseHandle drops the slot's reference; the descriptor is closed when the last one goes,
// so a read racing a close on another thread finishes on its own file instead of on
// whatever file reuses the fd number.
typedef struct { int fd; int refs; char *winpath, *hostpath; } FileObj;   // winpath: normalized, for GetFinalPathNameByHandle
static int files_open;                             // descriptors held by file objects (for the failure log)
static void file_ref(void *obj) { __atomic_fetch_add(&((FileObj *)obj)->refs, 1, __ATOMIC_RELAXED); }
static void file_put(FileObj *f) {
    if (f && __atomic_sub_fetch(&f->refs, 1, __ATOMIC_ACQ_REL) == 0) { close(f->fd); free(f->winpath); free(f->hostpath); free(f); __atomic_fetch_sub(&files_open, 1, __ATOMIC_RELAXED); }
}
void file_close_obj(void *obj) { file_put(obj); }

static uint32_t open_file(const char *winpath, uint32_t access, uint32_t disp) {
    char path[1024]; host_path(winpath, path, sizeof path);
    int fl = 0;
    if ((access & 0x40000000u) && (access & 0x80000000u)) fl = O_RDWR;
    else if (access & 0x40000000u) fl = O_WRONLY;
    else fl = O_RDONLY;
    switch (disp) {
    case 1: fl |= O_CREAT | O_EXCL; break;        // CREATE_NEW
    case 2: fl |= O_CREAT | O_TRUNC; break;       // CREATE_ALWAYS
    case 3: break;                                // OPEN_EXISTING
    case 4: fl |= O_CREAT; break;                 // OPEN_ALWAYS
    case 5: fl |= O_TRUNC; break;                 // TRUNCATE_EXISTING
    }
    int fd = open(path, fl, 0644);
    int error=fd<0?errno:0;
    if (trace_files()) fprintf(stderr, "[file] open %s (%s) -> %d errno=%d\n", winpath, path, fd,error);
    else if (fd >= 0 && (strstr(path, "/DLC/") || strcasestr(path, "Playable_"))) {   // which copy of a DLC package loads
        static unsigned n; if (__atomic_fetch_add(&n, 1, __ATOMIC_RELAXED) < 200) fprintf(stderr, "[file] package %s\n", winpath);
    }
    if (fd < 0 && error != ENOENT) {                 // "not there" is routine; anything else is worth seeing
        static unsigned other, exhausted;              // separate caps: path noise must not hide fd exhaustion
        int emfile = error == EMFILE || error == ENFILE;
        if (__atomic_fetch_add(emfile ? &exhausted : &other, 1, __ATOMIC_RELAXED) < 16)
            fprintf(stderr, "[file] open failed: %s (%s) errno=%d (%s), %d files open\n", winpath, path, error, strerror(error),
                    __atomic_load_n(&files_open, __ATOMIC_RELAXED));
    }
    if (fd < 0) {
        SETERR(error == EEXIST ? 80 : (error == EMFILE || error == ENFILE) ? 4 : (error == EACCES || error == EPERM) ? 5 : 2);
        return 0xFFFFFFFFu;
    }
    FileObj *f = malloc(sizeof *f);
    if (!f) { close(fd); SETERR(8); return 0xFFFFFFFFu; }
    f->fd = fd; f->refs = 1;
    { char norm[1024]; win_normalize(winpath, norm, sizeof norm); f->winpath = strdup(norm); }
    f->hostpath = strdup(path);
    __atomic_fetch_add(&files_open, 1, __ATOMIC_RELAXED);
    uint32_t h = handle_new(H_FILE, f);
    if (!h) { close(fd); free(f); __atomic_fetch_sub(&files_open, 1, __ATOMIC_RELAXED); SETERR(4); return 0xFFFFFFFFu; }
    return h;
}
SHIM(CreateFileA) { RET(c, open_file(GSTR(ARG(c, 0)), ARG(c, 1), ARG(c, 4)), 7); }
SHIM(CreateFileW) { char p[1024]; w2a(ARG(c, 0), p, sizeof p); RET(c, open_file(p, ARG(c, 1), ARG(c, 4)), 7); }
static FileObj *fobj(uint32_t h) { return handle_get_ref(h, H_FILE, file_ref); }   // release with file_put
SHIM(ReadFile) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), got = ARG(c, 3);
    ssize_t r = f ? read(f->fd, MEM + buf, n) : -1;
    file_put(f);
    if (got) P32(got, r > 0 ? (uint32_t)r : 0);
    RET(c, r >= 0, 5);
}
SHIM(WriteFile) {
    uint32_t h = ARG(c, 0), buf = ARG(c, 1), n = ARG(c, 2), put = ARG(c, 3);
    ssize_t r;
    if (h >= 0x10 && h <= 0x13) r = write(2, MEM + buf, n);        // std handles -> stderr
    else { FileObj *f = fobj(h); r = f ? write(f->fd, MEM + buf, n) : -1; file_put(f); }
    if (put) P32(put, r > 0 ? (uint32_t)r : 0);
    RET(c, r >= 0, 5);
}
static uint64_t unix_to_ft(time_t t) { return ((uint64_t)t + 11644473600ull) * 10000000ull; }
SHIM(ReadFileEx) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), ov = ARG(c, 3), cb = ARG(c, 4);
    if (!f || !ov) { file_put(f); SETERR(6); RET(c, 0, 5); return; }
    off_t off = (off_t)(((uint64_t)G32(ov + 12) << 32) | G32(ov + 8));
    ssize_t r = pread(f->fd, MEM + buf, n, off);
    file_put(f);
    if (r < 0) { SETERR(38); RET(c, 0, 5); return; }
    P32(ov, 0); P32(ov + 4, (uint32_t)r);
    host_queue_io_apc(cb, 0, (uint32_t)r, ov);
    SETERR(0); RET(c, 1, 5);
}
SHIM(WriteFileEx) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), ov = ARG(c, 3), cb = ARG(c, 4);
    if (!f || !ov) { file_put(f); SETERR(6); RET(c, 0, 5); return; }
    off_t off = (off_t)(((uint64_t)G32(ov + 12) << 32) | G32(ov + 8));
    ssize_t r = pwrite(f->fd, MEM + buf, n, off);
    file_put(f);
    if (r < 0) { SETERR(29); RET(c, 0, 5); return; }
    P32(ov, 0); P32(ov + 4, (uint32_t)r);
    host_queue_io_apc(cb, 0, (uint32_t)r, ov);
    SETERR(0); RET(c, 1, 5);
}
SHIM(PeekNamedPipe) { SETERR(6); RET(c, 0, 6); }
SHIM(GetFileTime) {
    FileObj *f = fobj(ARG(c, 0)); struct stat st;
    int bad = !f || fstat(f->fd, &st); file_put(f);
    if (bad) { SETERR(6); RET(c, 0, 4); return; }
    uint64_t ct = unix_to_ft(st.st_mtime), at = unix_to_ft(st.st_atime), wt = unix_to_ft(st.st_mtime);
    if (ARG(c, 1)) memcpy(MEM + ARG(c, 1), &ct, 8);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), &at, 8);
    if (ARG(c, 3)) memcpy(MEM + ARG(c, 3), &wt, 8);
    RET(c, 1, 4);
}
SHIM(SetFileTime) { FileObj *f = fobj(ARG(c, 0)); int ok = f != NULL; file_put(f); RET(c, ok, 4); }
SHIM(GetFileInformationByHandle) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t out = ARG(c, 1); struct stat st;
    int bad = !f || !out || fstat(f->fd, &st); file_put(f);
    if (bad) { SETERR(6); RET(c, 0, 2); return; }
    memset(MEM + out, 0, 52);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = unix_to_ft(st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)st.st_dev);
    P32(out + 32, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 36, (uint32_t)st.st_size);
    P32(out + 40, (uint32_t)st.st_nlink);
    P32(out + 44, (uint32_t)(st.st_ino >> 32)); P32(out + 48, (uint32_t)st.st_ino);
    RET(c, 1, 2);
}
// SetFileInformationByHandle: the C++ runtime's std::filesystem::remove (used by common.dll to delete saves) marks the
// file for deletion this way and throws filesystem_error if it fails. macOS can unlink an open file, so do it now.
SHIM(SetFileInformationByHandle) {   // (hFile, FileInformationClass, lpFileInformation, dwBufferSize)
    FileObj *f = fobj(ARG(c, 0)); uint32_t cls = ARG(c, 1), info = ARG(c, 2), size = ARG(c, 3);
    if (!f) { SETERR(6); RET(c, 0, 4); return; }
    const char *path = f->hostpath ? f->hostpath : "";
    int ok = 0, err = 87;                                  // ERROR_INVALID_PARAMETER: callers fall back to older classes
    if ((cls == 4 && size >= 1) || (cls == 21 && size >= 4)) {   // FileDispositionInfo{BOOLEAN} / FileDispositionInfoEx{ULONG flags}
        int del = cls == 4 ? MEM[info] != 0 : (G32(info) & 1) != 0;
        if (!del) ok = 1;
        else { struct stat st; int dir = stat(path, &st) == 0 && S_ISDIR(st.st_mode);
               ok = (dir ? rmdir(path) : unlink(path)) == 0 || errno == ENOENT;
               if (!ok) err = errno == ENOTEMPTY ? 145 : (errno == EACCES || errno == EPERM) ? 5 : 2; }
    } else if (cls == 3 && size >= 12) {                   // FileRenameInfo{BOOLEAN Replace; HANDLE Root; DWORD Len; WCHAR Name[]}
        uint32_t len = G32(info + 8) / 2; char w[1024], to[1024]; uint32_t i = 0;
        for (; i < len && i < sizeof w - 1; i++) w[i] = (char)MEM[info + 12 + 2 * i];   // ASCII paths (saves)
        w[i] = 0; host_path(w, to, sizeof to);
        struct stat st;
        if (!MEM[info] && stat(to, &st) == 0) err = 183;   // ERROR_ALREADY_EXISTS
        else if (rename(path, to) == 0) { ok = 1; char norm[1024]; win_normalize(w, norm, sizeof norm); free(f->winpath); f->winpath = strdup(norm); free(f->hostpath); f->hostpath = strdup(to); }
        else err = 5;
    } else if (cls == 0) ok = 1;                           // FileBasicInfo (times/attributes): accepted, not applied
    if (trace_files() || !ok) fprintf(stderr, "[file] SetFileInformationByHandle(%s, class %u) -> %d\n", f->winpath, cls, ok);
    file_put(f);
    if (!ok) SETERR(err);
    RET(c, ok, 4);
}
SHIM(GetFileSize) {
    FileObj *f = fobj(ARG(c, 0)); struct stat st;
    int bad = !f || fstat(f->fd, &st); file_put(f);
    if (bad) { RET(c, 0xFFFFFFFFu, 2); return; }
    if (ARG(c, 1)) P32(ARG(c, 1), (uint32_t)((uint64_t)st.st_size >> 32));
    RET(c, (uint32_t)st.st_size, 2);
}
SHIM(GetFileSizeEx) {
    FileObj *f = fobj(ARG(c, 0)); struct stat st;
    int bad = !f || fstat(f->fd, &st); file_put(f);
    if (bad) { RET(c, 0, 2); return; }
    uint64_t sz = (uint64_t)st.st_size; memcpy(MEM + ARG(c, 1), &sz, 8);
    RET(c, 1, 2);
}
SHIM(SetFilePointer) {
    FileObj *f = fobj(ARG(c, 0)); int64_t d = (int32_t)ARG(c, 1);
    if (ARG(c, 2)) d = (int64_t)(((uint64_t)G32(ARG(c, 2)) << 32) | (uint32_t)ARG(c, 1));
    off_t r = f ? lseek(f->fd, d, (int)ARG(c, 3)) : -1;
    file_put(f);
    if (ARG(c, 2) && r >= 0) P32(ARG(c, 2), (uint32_t)((uint64_t)r >> 32));
    RET(c, r < 0 ? 0xFFFFFFFFu : (uint32_t)r, 4);
}
SHIM(SetFilePointerEx) {
    FileObj *f = fobj(ARG(c, 0));
    int64_t d = (int64_t)(((uint64_t)ARG(c, 2) << 32) | ARG(c, 1));
    off_t r = f ? lseek(f->fd, d, (int)ARG(c, 4)) : -1;
    file_put(f);
    if (ARG(c, 3) && r >= 0) { uint64_t v = (uint64_t)r; memcpy(MEM + ARG(c, 3), &v, 8); }
    RET(c, r >= 0, 5);
}
SHIM(SetEndOfFile) { FileObj *f = fobj(ARG(c, 0)); int ok = f && ftruncate(f->fd, lseek(f->fd, 0, SEEK_CUR)) == 0; file_put(f); RET(c, ok, 1); }
SHIM(FlushFileBuffers) { RET(c, 1, 1); }
SHIM(DeleteFileA) { char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); RET(c, unlink(p) == 0, 1); }
SHIM(MoveFileA) { char a[1024], b[1024]; host_path(GSTR(ARG(c, 0)), a, sizeof a); host_path(GSTR(ARG(c, 1)), b, sizeof b); RET(c, rename(a, b) == 0, 2); }
SHIM(MoveFileExW) { char wa[1024], wb[1024], a[1024], b[1024]; w2a(ARG(c, 0), wa, sizeof wa); w2a(ARG(c, 1), wb, sizeof wb); host_path(wa, a, sizeof a); host_path(wb, b, sizeof b); RET(c, rename(a, b) == 0, 3); }
SHIM(CopyFileA) {
    char a[1024], b[1024]; host_path(GSTR(ARG(c, 0)), a, sizeof a); host_path(GSTR(ARG(c, 1)), b, sizeof b);
    FILE *in = fopen(a, "rb"), *out = in ? fopen(b, "wb") : NULL; int ok = in && out;
    char buf[65536]; size_t n;
    while (ok && (n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
    if (in) fclose(in); if (out) fclose(out);
    RET(c, ok, 3);
}
SHIM(CreateDirectoryA) { char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); int r = mkdir(p, 0755); RET(c, r == 0, 2); }
// UE3 is a Unicode build: wide twins of the ANSI file APIs above (paths are ASCII in practice).
static uint32_t find_open(const char *win, uint32_t out, int wide);
static void wpath(uint32_t w, char *out, size_t n) { char a[1024]; w2a(w, a, sizeof a); host_path(a, out, n); }
SHIM(DeleteFileW) { char p[1024]; wpath(ARG(c, 0), p, sizeof p); int ok = unlink(p) == 0; if (!ok) SETERR(2); RET(c, ok, 1); }
SHIM(MoveFileW) { char a[1024], b[1024]; wpath(ARG(c, 0), a, sizeof a); wpath(ARG(c, 1), b, sizeof b); RET(c, rename(a, b) == 0, 2); }
SHIM(CopyFileW) {
    char a[1024], b[1024]; wpath(ARG(c, 0), a, sizeof a); wpath(ARG(c, 1), b, sizeof b);
    struct stat st;
    if (ARG(c, 2) && stat(b, &st) == 0) { SETERR(80 /* ERROR_FILE_EXISTS */); RET(c, 0, 3); return; }
    FILE *in = fopen(a, "rb"), *out = in ? fopen(b, "wb") : NULL; int ok = in && out;
    char buf[65536]; size_t n;
    while (ok && (n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
    if (in) fclose(in); if (out) fclose(out);
    if (!ok) SETERR(2);
    RET(c, ok, 3);
}
static int make_dir(const char *p) {
    if (mkdir(p, 0755) == 0) return 1;
    SETERR(errno == EEXIST ? 183 /* ERROR_ALREADY_EXISTS */ : 3 /* ERROR_PATH_NOT_FOUND */);
    return 0;
}
SHIM(CreateDirectoryW) { char p[1024]; wpath(ARG(c, 0), p, sizeof p); RET(c, make_dir(p), 2); }
SHIM(RemoveDirectoryA) { char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); RET(c, rmdir(p) == 0, 1); }
SHIM(RemoveDirectoryW) { char p[1024]; wpath(ARG(c, 0), p, sizeof p); RET(c, rmdir(p) == 0, 1); }
SHIM(SetFileAttributesA) { RET(c, 1, 2); }
SHIM(SetFileAttributesW) { RET(c, 1, 2); }
SHIM(FindFirstFileW) { char p[1024]; w2a(ARG(c, 0), p, sizeof p); RET(c, find_open(p, ARG(c, 1), 1), 2); }
SHIM(FindFirstFileExA) { RET(c, find_open(GSTR(ARG(c, 0)), ARG(c, 2), 0), 6); }
SHIM(GetFileAttributesA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); struct stat st;
    if (stat(p, &st)) { SETERR(2); RET(c, 0xFFFFFFFFu, 1); return; }
    RET(c, S_ISDIR(st.st_mode) ? 0x10 : 0x80, 1);
}
SHIM(GetFileAttributesW) {
    char wp[1024], p[1024]; w2a(ARG(c, 0), wp, sizeof wp); host_path(wp, p, sizeof p); struct stat st;
    if (stat(p, &st)) { SETERR(2); RET(c, 0xFFFFFFFFu, 1); return; }
    RET(c, S_ISDIR(st.st_mode) ? 0x10 : 0x80, 1);
}
SHIM(GetFileAttributesExW) {
    char wp[1024], p[1024]; w2a(ARG(c, 0), wp, sizeof wp); host_path(wp, p, sizeof p);
    uint32_t out = ARG(c, 2); struct stat st;
    if (ARG(c, 1) != 0 || !out || stat(p, &st)) { SETERR(2); RET(c, 0, 3); return; }
    memset(MEM + out, 0, 36);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = unix_to_ft(st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
    RET(c, 1, 3);
}
SHIM(GetFileAttributesExA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); uint32_t out = ARG(c, 2); struct stat st;
    if (!out || stat(p, &st)) { SETERR(2); RET(c, 0, 3); return; }
    memset(MEM + out, 0, 36);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = unix_to_ft(st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
    RET(c, 1, 3);
}
SHIM(GetDiskFreeSpaceExA) {
    char p[1024]; const char *dir = GSTR(ARG(c, 0));
    if (dir && dir[0]) host_path(dir, p, sizeof p); else snprintf(p, sizeof p, ".");
    struct statvfs vfs;
    if (statvfs(p, &vfs) && statvfs(".", &vfs)) { SETERR(3); RET(c, 0, 4); return; }
    uint64_t avail = (uint64_t)vfs.f_bavail * vfs.f_frsize;
    uint64_t total = (uint64_t)vfs.f_blocks * vfs.f_frsize;
    uint64_t freeb = (uint64_t)vfs.f_bfree * vfs.f_frsize;
    if (ARG(c, 1)) memcpy(MEM + ARG(c, 1), &avail, 8);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), &total, 8);
    if (ARG(c, 3)) memcpy(MEM + ARG(c, 3), &freeb, 8);
    RET(c, 1, 4);
}
SHIM(GetCurrentDirectoryA) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    char d[128]; snprintf(d, sizeof d, "C:\\Games\\%s" CWD_SUB, game_dir_name());
    uint32_t l = (uint32_t)strlen(d);
    if (n > l) { memcpy(MEM + buf, d, l + 1); RET(c, l, 2); } else RET(c, l + 1, 2);
}
SHIM(GetCurrentDirectoryW) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    char d[128]; snprintf(d, sizeof d, "C:\\Games\\%s" CWD_SUB, game_dir_name());
    uint32_t l = (uint32_t)strlen(d);
    if (n > l) { a2w_write(buf, d, n); RET(c, l, 2); } else RET(c, l + 1, 2);
}
SHIM(GetFullPathNameA) {
    const char *in = GSTR(ARG(c, 0)); uint32_t n = ARG(c, 1), buf = ARG(c, 2), fp = ARG(c, 3);
    char out[1024];
    win_normalize(in, out, sizeof out);
    uint32_t l = (uint32_t)strlen(out);
    if (n > l) { memcpy(MEM + buf, out, l + 1); if (fp) { char *s = strrchr((char *)MEM + buf, '\\'); P32(fp, s ? buf + (uint32_t)(s - (char *)(MEM + buf)) + 1 : buf); } RET(c, l, 4); }
    else RET(c, l + 1, 4);
}
SHIM(GetFullPathNameW) {
    char in[1024], out[1024]; w2a(ARG(c, 0), in, sizeof in);
    uint32_t n = ARG(c, 1), buf = ARG(c, 2), fp = ARG(c, 3);
    win_normalize(in, out, sizeof out);
    uint32_t l = (uint32_t)strlen(out);
    if (n > l) {
        a2w_write(buf, out, n);
        if (fp) { char *s = strrchr(out, '\\'); P32(fp, s ? buf + 2u * (uint32_t)(s - out + 1) : buf); }
        RET(c, l, 4);
    } else RET(c, l + 1, 4);
}
// Returns "\\?\C:\..." (VOLUME_NAME_DOS) like Windows; MSVC std::filesystem needs it for canonical().
static void final_path(CPU *c, int wide) {
    FileObj *f = fobj(ARG(c, 0));
    if (!f) { SETERR(6); RET(c, 0, 4); return; }
    char out[1100]; snprintf(out, sizeof out, "%s%s", (ARG(c, 3) & 0x4) ? "" : "\\\\?\\", f->winpath ? f->winpath : "");
    file_put(f);
    uint32_t l = (uint32_t)strlen(out), buf = ARG(c, 1), n = ARG(c, 2);
    if (n <= l) { RET(c, l + 1, 4); return; }
    if (wide) a2w_write(buf, out, n); else memcpy(MEM + buf, out, l + 1);
    RET(c, l, 4);
}
SHIM(GetFinalPathNameByHandleW) { final_path(c, 1); }
SHIM(GetFinalPathNameByHandleA) { final_path(c, 0); }
SHIM(GetDriveTypeA) { RET(c, 3, 1); }   // DRIVE_FIXED

// Some games enumerate drive roots at startup to locate install/save volumes. Report a single
// fixed C: drive; returning an empty list makes the engine abort before creating its window.
SHIM(GetLogicalDriveStringsA) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    if (buf && n) MEM[buf] = 0;             // empty drive list: the launcher probe is skipped
    (void)n;
    RET(c, 0, 2);
}

// DuplicateHandle is used by the save/load path. Return a new slot that keeps the same underlying
// object alive (FILE handles carry a refcount; other handle kinds are shared by pointer).
SHIM(DuplicateHandle) {
    uint32_t src = ARG(c, 1), out = ARG(c, 3);
    int type = handle_type(src);
    void *obj = type ? handle_get(src, type) : NULL;
    if (!obj || !out) { SETERR(6 /* ERROR_INVALID_HANDLE */); RET(c, 0, 7); return; }
    if (type == H_FILE) file_ref(obj);
    uint32_t dup = handle_new(type, obj);
    if (!dup) { if (type == H_FILE) file_put(obj); SETERR(8 /* ERROR_NOT_ENOUGH_MEMORY */); RET(c, 0, 7); return; }
    P32(out, dup);
    RET(c, 1, 7);
}
SHIM(GetDriveTypeW) { RET(c, 3, 1); }   // DRIVE_FIXED
SHIM(CompareFileTime) {
    uint64_t a, b; memcpy(&a, MEM + ARG(c, 0), 8); memcpy(&b, MEM + ARG(c, 1), 8);
    RET(c, a < b ? 0xFFFFFFFFu : a > b, 2);
}

// ---- FindFirstFile / FindNextFile ------------------------------------------------------------
typedef struct { DIR *d; char dir[1024]; char pat[256]; } FindObj;
// Windows wildcard rules, not fnmatch's: "*.*" matches every name (UE3 lists the Localization folders INT, DEU, RUS
// with it; fnmatch required a dot, so only the built-in INT was known and every other language fell back to English),
// and a trailing ".*" also matches names without an extension.
static int win_match(const char *pat, const char *name) {
    if (!strcmp(pat, "*.*") || !strcmp(pat, "*")) return 1;
    if (!fnmatch(pat, name, FNM_CASEFOLD)) return 1;
    size_t n = strlen(pat);
    if (n > 2 && !strcmp(pat + n - 2, ".*") && !strchr(name, '.')) {
        char p[256]; snprintf(p, sizeof p, "%.*s", (int)(n - 2), pat);
        return !fnmatch(p, name, FNM_CASEFOLD);
    }
    return 0;
}
static int find_fill_common(FindObj *f, uint32_t out, int wide) {
    struct dirent *e;
    while ((e = readdir(f->d))) {
        if (e->d_name[0] == '.' && e->d_name[1] == '_') continue;     // exFAT AppleDouble junk
        if (!win_match(f->pat, e->d_name)) continue;
        char full[1400]; snprintf(full, sizeof full, "%s/%s", f->dir, e->d_name);
        struct stat st; if (stat(full, &st)) continue;
        memset(MEM + out, 0, wide ? 592 : 320);
        P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
        uint64_t ft = ((uint64_t)st.st_mtime + 11644473600ull) * 10000000ull;
        memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
        P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
        if (wide) a2w_write(out + 44, e->d_name, 260);
        else snprintf((char *)MEM + out + 44, 260, "%s", e->d_name);
        return 1;
    }
    return 0;
}
static uint32_t find_open(const char *win, uint32_t out, int wide) {
    char p[1024]; host_path(win, p, sizeof p);
    FindObj *f = calloc(1, sizeof *f);
    char *slash = strrchr(p, '/');
    if (slash) { *slash = 0; snprintf(f->dir, sizeof f->dir, "%s", p[0] ? p : "/"); snprintf(f->pat, sizeof f->pat, "%s", slash + 1); }
    else { snprintf(f->dir, sizeof f->dir, "."); snprintf(f->pat, sizeof f->pat, "%s", p); }
    f->d = opendir(f->dir);
    if (!f->d || !find_fill_common(f, out, wide)) {
        if (trace_files() || strcasestr(win, "DLC")) fprintf(stderr, "[file] find %s (%s / %s) -> none\n", win, f->dir, f->pat);
        if (f->d) closedir(f->d); free(f); SETERR(2); return 0xFFFFFFFFu;
    }
    if (trace_files() || strcasestr(win, "DLC")) fprintf(stderr, "[file] find %s (%s / %s) -> found\n", win, f->dir, f->pat);
    return handle_new(H_FIND, f);
}
SHIM(FindFirstFileA) { RET(c, find_open(GSTR(ARG(c, 0)), ARG(c, 1), 0), 2); }
SHIM(FindFirstFileExW) { char p[1024]; w2a(ARG(c, 0), p, sizeof p); RET(c, find_open(p, ARG(c, 2), 1), 6); }
SHIM(FindNextFileA) {
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    int ok = f && find_fill_common(f, ARG(c, 1), 0);
    if (!ok) SETERR(18);    // ERROR_NO_MORE_FILES
    RET(c, ok, 2);
}
SHIM(FindNextFileW) {
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    int ok = f && find_fill_common(f, ARG(c, 1), 1);
    if (!ok) SETERR(18);    // ERROR_NO_MORE_FILES
    RET(c, ok, 2);
}
SHIM(FindClose) { FindObj *f = handle_get(ARG(c, 0), H_FIND); if (f) { closedir(f->d); free(f); handle_close(ARG(c, 0)); } RET(c, 1, 1); }

// ---- INI profile functions (game INI files) -------------------------------------------
static int ini_get(const char *file, const char *sec, const char *key, char *out, size_t n) {
    char p[1024]; host_path(file, p, sizeof p);
    FILE *f = fopen(p, "r");
    if (trace_files()) fprintf(stderr,"[ini] read %s (%s) section=%s key=%s opened=%d\n",file,p,sec,key,f!=NULL);
    if (!f) return 0;
    char line[2048], cur[256] = ""; int found = 0;
    while (fgets(line, sizeof line, f)) {
        char *s = line; while (*s == ' ' || *s == '\t') s++;
        if (*s == '[') { char *e = strchr(s, ']'); if (e) { *e = 0; snprintf(cur, sizeof cur, "%s", s + 1); } continue; }
        if (strcasecmp(cur, sec)) continue;
        char *eq = strchr(s, '='); if (!eq) continue;
        *eq = 0; char *k = s, *v = eq + 1;
        for (char *t = eq - 1; t >= k && (*t == ' ' || *t == '\t'); t--) *t = 0;
        if (strcasecmp(k, key)) continue;
        v[strcspn(v, "\r\n")] = 0;
        while (*v == ' ' || *v == '\t') v++;
        size_t vl = strlen(v);
        while (vl && (v[vl - 1] == ' ' || v[vl - 1] == '\t')) v[--vl] = 0;
        // Windows strips one pair of matching surrounding quotes from profile values
        if (vl >= 2 && (v[0] == '"' || v[0] == '\'') && v[vl - 1] == v[0]) { v[vl - 1] = 0; v++; }
        snprintf(out, n, "%s", v); found = 1; break;
    }
    fclose(f);
    return found;
}
SHIM(GetPrivateProfileStringA) {
    const char *sec = GSTR(ARG(c, 0)), *key = GSTR(ARG(c, 1)), *def = GSTR(ARG(c, 2));
    uint32_t buf = ARG(c, 3), n = ARG(c, 4); const char *file = GSTR(ARG(c, 5));
    char v[2048];
    if (!sec || !key || !ini_get(file, sec, key, v, sizeof v)) snprintf(v, sizeof v, "%s", def ? def : "");
    uint32_t l = (uint32_t)strlen(v); if (l >= n) l = n - 1;
    memcpy(MEM + buf, v, l); MEM[buf + l] = 0;
    RET(c, l, 6);
}
SHIM(GetPrivateProfileIntA) {
    char v[256];
    uint32_t r = ini_get(GSTR(ARG(c, 3)), GSTR(ARG(c, 0)), GSTR(ARG(c, 1)), v, sizeof v) ? (uint32_t)strtol(v, NULL, 0) : ARG(c, 2);
    RET(c, r, 4);
}
// Under the static recompiler, guest float formatting occasionally emits non-numeric
// strings (e.g. 0.000D, ?00.0000, D0.0000, I000.0000, <5000.0000) when writing INI settings.
// Guard float keys (f[A-Z]*) so corrupted values never overwrite valid settings
// (keeping the previous valid value, a stock default, or skipping the corrupted write).
static int is_float_ini_key(const char *key) {
    return key && key[0] == 'f' && key[1] >= 'A' && key[1] <= 'Z';
}

static int float_setting_valid(const char *s) {
    if (!s || !*s) return 0;
    char *end = NULL;
    errno = 0;
    (void)strtod(s, &end);
    if (end == s || errno == ERANGE) return 0;
    while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
    return *end == 0;
}

static const char *float_setting_default(const char *key) {
    if (!strcasecmp(key, "fMouseSensitivity")) return "0.0020";
    if (!strcasecmp(key, "fXenonVertLookSpeed")) return "1200.0000";
    if (!strcasecmp(key, "fXenonHorizLookSpeed")) return "1500.0000";
    return NULL;
}

// INI write: replace key in its section, or append to the section, or append a new section.
// A NULL key deletes the section, a NULL value deletes the key (Windows semantics).
SHIM(WritePrivateProfileStringA) {
    const char *sec = GSTR(ARG(c, 0)), *key = GSTR(ARG(c, 1)), *val = GSTR(ARG(c, 2)), *file = GSTR(ARG(c, 3));
    char valbuf[64];
    if (key && val && file && is_float_ini_key(key) && !float_setting_valid(val)) {
        char previous[64];
        const char *fallback = float_setting_default(key);
        if (sec && ini_get(file, sec, key, previous, sizeof previous) && float_setting_valid(previous)) {
            snprintf(valbuf, sizeof valbuf, "%s", previous);
            if (trace_files()) fprintf(stderr, "[ini] preserved %s=%s (rejected %s)\n", key, valbuf, val);
            val = valbuf;
        } else if (fallback) {
            snprintf(valbuf, sizeof valbuf, "%s", fallback);
            if (trace_files()) fprintf(stderr, "[ini] repaired %s=%s -> %s\n", key, val, valbuf);
            val = valbuf;
        } else {
            if (trace_files()) fprintf(stderr, "[ini] skipped corrupted float %s=%s\n", key, val);
            RET(c, 1, 4);
            return;
        }
    }
    char p[1024]; host_path(file, p, sizeof p);
    FILE *f = fopen(p, "r");
    size_t cap = 1 << 16, len = 0; char *out = malloc(cap); out[0] = 0;
#define APPEND(str) do { size_t l_ = strlen(str); while (len + l_ + 1 > cap) { cap *= 2; out = realloc(out, cap); } memcpy(out + len, str, l_ + 1); len += l_; } while (0)
    char line[2048], cur[256] = ""; int in_sec = 0, done = 0, seen_sec = 0;
    while (f && fgets(line, sizeof line, f)) {
        char *t = line; while (*t == ' ' || *t == '\t') t++;
        if (*t == '[') {
            if (in_sec && !done && key && val) { char kv[2300]; snprintf(kv, sizeof kv, "%s=%s\n", key, val); APPEND(kv); done = 1; }
            char *e = strchr(t, ']'); if (e) { size_t n = (size_t)(e - t - 1); if (n >= sizeof cur) n = sizeof cur - 1; memcpy(cur, t + 1, n); cur[n] = 0; }
            in_sec = !strcasecmp(cur, sec); if (in_sec) seen_sec = 1;
            if (in_sec && !key) continue;                       // deleting the section header
            APPEND(line); continue;
        }
        if (in_sec) {
            if (!key) continue;                                 // deleting the whole section
            char *eq = strchr(t, '=');
            if (eq) {
                char k[256]; size_t n = (size_t)(eq - t); while (n && (t[n - 1] == ' ' || t[n - 1] == '\t')) n--;
                if (n >= sizeof k) n = sizeof k - 1;
                memcpy(k, t, n); k[n] = 0;
                if (!strcasecmp(k, key)) {
                    if (val && !done) { char kv[2300]; snprintf(kv, sizeof kv, "%s=%s\n", key, val); APPEND(kv); }
                    done = 1; continue;
                }
            }
        }
        APPEND(line);
    }
    if (f) fclose(f);
    if (key && val && !done) {
        char kv[2600];
        if (in_sec) snprintf(kv, sizeof kv, "%s=%s\n", key, val);
        else snprintf(kv, sizeof kv, "%s[%s]\n%s=%s\n", len && out[len - 1] != '\n' ? "\n" : "", sec, key, val);
        if (seen_sec && !in_sec) {
            // section exists but was not the last one: rewrite by inserting after its header
            char hdr[300]; snprintf(hdr, sizeof hdr, "[%s]", sec);
            char *h = strcasestr(out, hdr);
            if (h) { char *nl = strchr(h, '\n'); size_t at = nl ? (size_t)(nl - out) + 1 : len; char ins[2300]; snprintf(ins, sizeof ins, "%s=%s\n", key, val);
                     size_t il = strlen(ins); while (len + il + 1 > cap) { cap *= 2; out = realloc(out, cap); }
                     memmove(out + at + il, out + at, len - at + 1); memcpy(out + at, ins, il); len += il; }
        } else APPEND(kv);
    }
#undef APPEND
    FILE *w = fopen(p, "w");
    if (w) { fwrite(out, 1, len, w); fclose(w); }
    free(out);
    RET(c, w != NULL, 4);
}

SHIM_TABLE(file_shims,
    E(CreateFileA) E(CreateFileW) E(ReadFile) E(WriteFile) E(ReadFileEx) E(WriteFileEx) E(PeekNamedPipe)
    E(GetFileTime) E(SetFileTime) E(GetFileInformationByHandle) E(GetFileSize) E(GetFileSizeEx) E(SetFilePointer)
    E(SetFilePointerEx) E(SetEndOfFile) E(FlushFileBuffers) E(DeleteFileA) E(MoveFileA) E(MoveFileExW) E(CopyFileA)
    E(CreateDirectoryA) E(GetFileAttributesA) E(GetFileAttributesW) E(GetFileAttributesExA) E(GetFileAttributesExW)
    E(GetDiskFreeSpaceExA) E(GetCurrentDirectoryA) E(GetCurrentDirectoryW) E(GetFullPathNameA) E(GetFinalPathNameByHandleW) E(GetFinalPathNameByHandleA) E(GetFullPathNameW)
    E(GetDriveTypeA) E(GetDriveTypeW)
    E(CompareFileTime) E(FindFirstFileA) E(FindFirstFileExW) E(FindNextFileA) E(FindNextFileW) E(FindClose)
    E(GetPrivateProfileStringA) E(GetPrivateProfileIntA) E(WritePrivateProfileStringA)
    E(DuplicateHandle) E(GetLogicalDriveStringsA)
    E(DeleteFileW) E(SetFileInformationByHandle) E(MoveFileW) E(CopyFileW) E(CreateDirectoryW) E(RemoveDirectoryA) E(RemoveDirectoryW)
    E(SetFileAttributesA) E(SetFileAttributesW) E(FindFirstFileW) E(FindFirstFileExA)
    )
