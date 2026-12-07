#!/usr/bin/env python3
"""Build Batman: Arkham Origins for Apple Silicon from the user's own GOG or Steam copy.

usage: install_game.py <source> [--dest DIR] [--work DIR] [--jobs N] [--keep-work]

<source> is one of
  - the GOG offline installer: setup_batman_arkham_origins_*.exe (its .bin parts next to it)
  - an installed copy: the game folder, or its SinglePlayer folder (GOG, or Steam: steamapps/common/Batman Arkham Origins)

Result: DIR/Batman Arkham Origins.app and DIR/game/SinglePlayer (default DIR: ~/Applications/Batman Arkham Origins).
Progress lines for the installer app start with "STEP n/N" and "PROGRESS".
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import subprocess
import sys

TOOLS = Path(__file__).resolve().parent
ENGINE = TOOLS.parent
GHIDRA_SCRIPTS = TOOLS / 'ghidra'
DATA = TOOLS / 'data'

EXE_SHA256 = 'ccf09da52f91bb4a308377de036676288f177c499035f4771f5c315b57049703'   # GOG build 37592
# The Steam exe is the same game build behind Steam's DRM wrapper; origins/steam2gog.py turns it into the GOG file.
STEAM_EXE_SHA256 = '1c373ed6edd3f5d42b097fcb2fc592811671b6f7d54b764b043b01e47871e5c2'
# Steam has no common.dll (GOG's Steam API library): the app then provides the Steam API itself.
OPTIONAL_DLLS = {'common.dll'}
# game DLLs that are translated to native code. The PhysX/APEX physics run every frame (cloth, particles,
# destruction, ragdolls); left in the interpreter they made combat lag badly.
TRANSLATED_DLLS = ['msvcr100.dll', 'PhysXExtensions.dll', 'ApexFrameworkCHECKED_x86.dll', 'common.dll',
                   'APEX_ParticlesCHECKED_x86.dll', 'APEX_ClothingCHECKED_x86.dll', 'APEX_DestructibleCHECKED_x86.dll',
                   'APEX_TurbulenceFSCHECKED_x86.dll', 'PhysXCore.dll', 'APEX_LegacyCHECKED_x86.dll',
                   'APEX_Framework_Legacy_x86.dll', 'PhysXCooking.dll', 'NxCharacter.dll', 'PhysXLoader.dll',
                   'PhysXDevice.dll', 'GFSDK_SSAO.win32.dll', 'GFSDK_ShadowLib.win32.dll']
STEPS = ['Checking this Mac', 'Getting the game files', 'Checking the game files', 'Preparing game libraries',
         'Analysing the game (this is the long part)', 'Analysing the game libraries', 'Translating to native code',
         'Building the app', 'Finishing']


def step(i, msg):
    print(f'STEP {i}/{len(STEPS)} {msg}', flush=True)


def log(msg):
    print(msg, flush=True)


def fail(msg):
    print(f'ERROR {msg}', flush=True)
    sys.exit(1)


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()


def brew_prefix(formula):
    try:
        out = subprocess.check_output(['brew', '--prefix', formula], text=True, stderr=subprocess.DEVNULL).strip()
        return Path(out) if out and Path(out).exists() else None
    except (OSError, subprocess.CalledProcessError):
        return None


def run_logged(cmd, logfile, env=None, cwd=None):
    with open(logfile, 'w') as lf:
        r = subprocess.run(cmd, stdout=lf, stderr=subprocess.STDOUT, env=env, cwd=cwd)
    return r.returncode


# ---------------------------------------------------------------------------------------------------- checks
def check_mac(need_innoextract):
    if platform.machine() != 'arm64':
        fail('This port needs an Apple Silicon Mac (M1 or newer).')
    major = int(platform.mac_ver()[0].split('.')[0] or 0)
    if major < 14:
        fail('macOS 14 Sonoma or newer is required.')
    if subprocess.run(['xcrun', '--find', 'clang'], capture_output=True).returncode != 0:
        fail('Xcode Command Line Tools are missing. Run: xcode-select --install')
    if not shutil.which('brew'):
        fail('Homebrew is missing. Install it from https://brew.sh, then try again.')
    need = ['unicorn', 'ghidra'] + (['innoextract'] if need_innoextract else [])
    missing = [f for f in need if not brew_prefix(f)]
    if missing:
        fail('Missing Homebrew packages: ' + ' '.join(missing) + '. Run: brew install ' + ' '.join(missing))
    mem_gb = int(subprocess.check_output(['sysctl', '-n', 'hw.memsize'])) // (1 << 30)
    if mem_gb < 8:
        fail('At least 8 GB of memory is required.')
    log(f'Mac OK: macOS {platform.mac_ver()[0]}, {mem_gb} GB memory')
    return mem_gb


def java_home():
    for f in ('openjdk', 'openjdk@25', 'openjdk@21'):
        p = brew_prefix(f)
        if p and (p / 'libexec/openjdk.jdk/Contents/Home/bin/java').exists():
            return p / 'libexec/openjdk.jdk/Contents/Home'
    try:
        return Path(subprocess.check_output(['/usr/libexec/java_home', '-v', '21+'], text=True,
                                            stderr=subprocess.DEVNULL).strip())
    except (OSError, subprocess.CalledProcessError):
        fail('A Java runtime (21 or newer) is required for Ghidra. Run: brew install openjdk')


def free_gb(path):
    st = os.statvfs(path)
    return st.f_bavail * st.f_frsize / (1 << 30)


# ---------------------------------------------------------------------------------------------------- game files
def find_singleplayer(folder):
    folder = Path(folder)
    for c in (folder, folder / 'SinglePlayer', folder / 'app' / 'SinglePlayer'):
        if (c / 'Binaries/Win32/BatmanOrigins.exe').is_file():
            return c
    hits = list(folder.glob('**/SinglePlayer/Binaries/Win32/BatmanOrigins.exe'))
    return hits[0].parents[2] if hits else None


def get_game(source, dest):
    game_link = dest / 'game' / 'SinglePlayer'
    if source.is_file() and source.suffix.lower() == '.exe':
        if find_singleplayer(dest / 'game'):
            log('Game files already extracted; reusing them')
            return find_singleplayer(dest / 'game')
        if free_gb(dest) < 40:
            fail(f'Not enough free disk space: about 40 GB is needed, {free_gb(dest):.0f} GB is free.')
        (dest / 'game').mkdir(parents=True, exist_ok=True)
        log('Extracting the GOG installer (about 17 GB, this takes a few minutes)...')
        rc = run_logged(['innoextract', '-s', '-I', 'SinglePlayer', '-d', str(dest / 'game'), str(source)],
                        dest / 'extract.log')
        if rc != 0:
            fail('The installer could not be extracted (are all its .bin parts next to the .exe?). See extract.log.')
        sp = find_singleplayer(dest / 'game')
        if not sp:
            fail('The installer did not contain Batman: Arkham Origins.')
        return sp
    sp = find_singleplayer(source)
    if not sp:
        fail(f'No Batman: Arkham Origins installation found in {source}')
    if sha256(sp / 'Binaries/Win32/BatmanOrigins.exe') == STEAM_EXE_SHA256:
        return steam_copy(sp, dest)
    if free_gb(dest) < 20:
        fail(f'Not enough free disk space: about 20 GB is needed, {free_gb(dest):.0f} GB is free.')
    game_link.parent.mkdir(parents=True, exist_ok=True)
    if game_link.is_symlink() and game_link.resolve() != sp.resolve():
        # an earlier install used another game folder: re-point the link (only the link changes, no game files)
        log(f'Replacing the link to the previously used game folder ({os.readlink(game_link)}).')
        game_link.unlink()
    if game_link.is_symlink() or game_link.exists():
        if game_link.resolve() != sp.resolve():
            fail(f'{game_link} already exists and is not a link to a game folder; move it away first.')
    else:
        game_link.symlink_to(sp.resolve(), target_is_directory=True)
    log(f'Using the installed game in place: {sp}')
    return sp


def steam_copy(sp, dest):
    """Steam copy: the game writes its settings into its folder and its exe has to be converted, so it runs from a
    copy in DEST/game (an APFS clone when on the same disk: no extra space), never from the Steam folder itself."""
    copy = dest / 'game' / 'SinglePlayer'
    exe = copy / 'Binaries/Win32/BatmanOrigins.exe'
    if copy.is_symlink():
        # left by an earlier install that used a game folder in place: only the link is removed, never its target
        log(f'Replacing the link to the previously used game folder ({os.readlink(copy)}); that folder is not changed.')
        copy.unlink()
    if copy.is_dir() and exe.is_file() and sha256(exe) == EXE_SHA256:
        log(f'Steam copy already prepared: {copy}')
        return copy
    if copy.exists():
        fail(f'{copy} already exists but is not a prepared Steam copy; remove it first.')
    copy.parent.mkdir(parents=True, exist_ok=True)
    log('Steam version: copying the game folder (the Steam folder itself is not changed)...')
    if subprocess.run(['cp', '-cR', str(sp), str(copy)], capture_output=True).returncode != 0:
        shutil.rmtree(copy, ignore_errors=True)
        if free_gb(dest) < 20:
            fail(f'Not enough free disk space for a copy of the game: about 20 GB is needed, {free_gb(dest):.0f} GB is free.')
        log('  (a full copy, as the Steam folder is on another disk; about 15 GB)')
        if subprocess.run(['cp', '-R', str(sp), str(copy)], capture_output=True).returncode != 0:
            shutil.rmtree(copy, ignore_errors=True)
            fail('Copying the Steam game folder failed.')
    steam_exe = exe.with_name('BatmanOrigins.exe.steam')
    exe.rename(steam_exe)
    if run_logged([sys.executable, str(TOOLS / 'origins/steam2gog.py'), str(steam_exe), str(exe)], dest / 'steam2gog.log'):
        shutil.rmtree(copy, ignore_errors=True)     # our own copy: removed so the next attempt starts clean
        fail(f'Converting the Steam BatmanOrigins.exe failed; see {dest / "steam2gog.log"}')
    steam_exe.unlink()
    log(f'Using a copy of the Steam game: {copy}')
    return copy


def verify_game(sp, modules_manifest):
    win32 = sp / 'Binaries/Win32'
    exe = win32 / 'BatmanOrigins.exe'
    if sha256(exe) != EXE_SHA256:
        fail('BatmanOrigins.exe is not a version this port supports (GOG build 37592, or the current Steam version).')
    for m in modules_manifest['modules']:
        p = win32 / m['source']
        if m['source'] in OPTIONAL_DLLS and not p.exists():
            continue
        if not p.is_file() or sha256(p) != m['sha256']:
            fail(f'Game file {m["source"]} is missing or different from the supported game version (GOG build 37592 or the current Steam version).')
    for need in ('BMGame/CookedPCConsole', 'BMGame/Config/DefaultEngine.ini'):
        if not (sp / need).exists():
            fail(f'The game installation is incomplete: {need} is missing.')
    log('Game files verified' + (' (Steam version)' if not (win32 / 'common.dll').exists() else ' (GOG build 37592)'))
    return exe


# ---------------------------------------------------------------------------------------------------- translation
class Ghidra:
    def __init__(self, mem_gb):
        self.home = java_home()
        self.headless = brew_prefix('ghidra') / 'libexec/support/analyzeHeadless'
        if not self.headless.exists():
            fail('Ghidra is installed but analyzeHeadless was not found.')
        self.maxmem = f'{max(4, min(10, mem_gb - 4))}G'

    def run(self, proj_dir, proj, args, logfile, config_dir):
        env = dict(os.environ, JAVA_HOME=str(self.home), XDG_CONFIG_HOME=str(config_dir),
                   GHIDRA_HEADLESS_MAXMEM=self.maxmem, PATH=f'{self.home}/bin:' + os.environ.get('PATH', ''))
        return run_logged([str(self.headless), str(proj_dir), proj] + args, logfile, env=env)


def merge_extra(passes):
    merged = {}
    for name in ('extra_entries.json', 'crt-extra.json'):
        try:
            data = json.load(open(passes / name))
        except FileNotFoundError:
            continue
        for k, vals in data.items():
            merged.setdefault(k, [])
            for v in vals:
                if v not in merged[k]:
                    merged[k].append(v)
    json.dump(merged, open(passes / 'merged-extra-entries.json', 'w'))


def analyse(gh, binary, name, proj, wdir, missed=None):
    """Import + auto-analysis, the reference repair passes and the P-code export, as for the original build."""
    gdir, cfg, passes = wdir / 'ghidra', wdir / 'ghidra-config', wdir / 'passes'
    for d in (gdir, cfg, passes):
        d.mkdir(parents=True, exist_ok=True)
    S = ['-scriptPath', str(GHIDRA_SCRIPTS)]
    glog = ['-log', str(wdir / 'ghidra.log')]
    if not (gdir / 'import.done').exists():
        if gh.run(gdir, proj, ['-import', str(binary)] + glog, wdir / 'import.log', cfg):
            fail(f'Ghidra could not analyse {binary.name}; see {wdir / "import.log"}')
        (gdir / 'import.done').touch()
    if gh.run(gdir, proj, ['-process', name, '-noanalysis'] + S +
              ['-postScript', 'FixNoReturn.java', '-postScript', 'ResolveJumpTables.java',
               '-postScript', 'FixEntries.java', str(passes)] + glog, wdir / 'pass1.log', cfg):
        fail(f'Analysis pass 1 failed for {binary.name}; see {wdir / "pass1.log"}')
    crt = ['-postScript', 'ResolveCrtOperationTables.java', 'apply', str(passes / 'crt-report.json'),
           str(passes / 'crt-extra.json')]
    tail = ['-postScript', 'FixEntries.java', str(passes), '-postScript', 'DumpPcode.java', str(wdir / 'all.jsonl'), 'all']
    head = ['-process', name, '-noanalysis'] + S + ['-postScript', 'FixNoReturn.java', '-postScript', 'ResolveJumpTables.java']
    if gh.run(gdir, proj, head + crt + tail + glog, wdir / 'pass2.log', cfg):
        log('CRT table pass failed; continuing without it')
        for f in ('crt-report.json', 'crt-extra.json'):
            (passes / f).unlink(missing_ok=True)
        if gh.run(gdir, proj, head + tail + glog, wdir / 'pass2b.log', cfg):
            fail(f'Analysis pass 2 failed for {binary.name}; see {wdir / "pass2b.log"}')
    if missed:
        if gh.run(gdir, proj, ['-process', name, '-noanalysis'] + S +
                  ['-postScript', 'CreateFunctionsAt.java', str(missed), '-postScript', 'ResolveJumpTables.java'] +
                  tail + glog, wdir / 'pass3.log', cfg):
            fail(f'Analysis pass 3 failed for {binary.name}; see {wdir / "pass3.log"}')
    merge_extra(passes)


def emit(wdir, prefix=None):
    out = wdir / 'generated'
    if out.exists():
        shutil.rmtree(out)
    cmd = [sys.executable, str(TOOLS / 'translate/emit.py'), str(wdir / 'all.jsonl'), str(out),
           '--extra', str(wdir / 'passes/merged-extra-entries.json')]
    if prefix:
        cmd += ['--table-prefix', prefix]
    if run_logged(cmd, wdir / 'emit.log'):
        fail(f'Translation failed; see {wdir / "emit.log"}')
    log(f'  {wdir.name}: ' + (wdir / 'emit.log').read_text().strip().splitlines()[-1])
    return out


# ---------------------------------------------------------------------------------------------------- main
def stop_everything(signum, frame):
    """Stop: end Ghidra, the compilers and everything else this build started."""
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    os.killpg(0, signal.SIGTERM)
    print('ERROR Stopped.', flush=True)
    sys.exit(15)


def main():
    if os.getpgrp() != os.getpid():
        os.setpgrp()                      # own process group, so Stop reaches every child process
    signal.signal(signal.SIGTERM, stop_everything)
    signal.signal(signal.SIGINT, stop_everything)
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('source', type=Path)
    ap.add_argument('--dest', type=Path, default=Path.home() / 'Applications/Batman Arkham Origins')
    ap.add_argument('--work', type=Path, default=Path.home() / 'Library/Caches/ArkhamOriginsInstaller')
    ap.add_argument('--jobs', type=int, default=os.cpu_count() or 4)
    ap.add_argument('--keep-work', action='store_true', help='keep the intermediate files (about 5 GB)')
    args = ap.parse_args()
    source, dest, work = args.source.expanduser().resolve(), args.dest.expanduser(), args.work.expanduser()
    is_installer = source.is_file()
    if not source.exists():
        fail(f'{source} does not exist')
    dest.mkdir(parents=True, exist_ok=True)
    work.mkdir(parents=True, exist_ok=True)

    step(1, STEPS[0])
    mem_gb = check_mac(is_installer)
    if free_gb(work) < 8:
        fail(f'Not enough free disk space for the build: about 8 GB is needed, {free_gb(work):.0f} GB is free.')

    step(2, STEPS[1])
    sp = get_game(source, dest)

    step(3, STEPS[2])
    manifest = json.load(open(DATA / 'modules.json'))
    exe = verify_game(sp, manifest)

    step(4, STEPS[3])
    if run_logged([sys.executable, str(TOOLS / 'origins/rebase_pe.py'), str(sp / 'Binaries/Win32'), str(work / 'modules')],
                  work / 'rebase.log'):
        fail(f'Preparing the game libraries failed; see {work / "rebase.log"}')
    rebased = work / 'modules/rebased'
    got = json.load(open(work / 'modules/modules.json'))
    want = {m['name']: m['rebased_sha256'] for m in manifest['modules']}
    for m in got['modules']:
        if want.get(m['name']) != m['rebased_sha256']:
            fail(f'Prepared library {m["name"]} differs from the expected result.')

    gh = Ghidra(mem_gb)
    step(5, STEPS[4])
    log('Ghidra is analysing the game; this takes 10 to 30 minutes and uses a lot of memory.')
    exe_w = work / 'translate-exe'
    analyse(gh, exe, 'BatmanOrigins.exe', 'origins', exe_w, missed=DATA / 'missed-entries.txt')

    step(6, STEPS[5])
    dll_dirs = []
    for dll in TRANSLATED_DLLS:
        if dll in OPTIONAL_DLLS and not (rebased / dll).exists():
            continue
        ident = dll.rsplit('.', 1)[0].lower()
        log(f'  {dll}')
        w = work / f'translate-{ident}'
        analyse(gh, rebased / dll, dll, ident, w)
        dll_dirs.append((w, 'gm_' + ''.join(ch if ch.isalnum() else '_' for ch in ident)))

    step(7, STEPS[6])
    gen = emit(exe_w)
    extra = [emit(w, prefix) for w, prefix in dll_dirs]

    step(8, STEPS[7])
    icon_png = work / 'icon.png'
    if run_logged([sys.executable, str(TOOLS / 'extract_icon.py'), str(exe), str(work / 'icon-src.png')], work / 'icon.log') == 0:
        tool = work / 'make_mac_icon'
        if subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-framework', 'AppKit', str(TOOLS / 'make_mac_icon.m'),
                           '-o', str(tool)], capture_output=True).returncode == 0:
            subprocess.run([str(tool), str(work / 'icon-src.png'), str(icon_png)], capture_output=True)
    if not icon_png.exists():
        fail(f'Could not create the app icon; see {work / "icon.log"}')
    cmd = [sys.executable, str(TOOLS / 'build_app.py'), '--exe', str(exe), '--generated', str(gen),
           '--modules', str(rebased), '--icon', str(icon_png), '--out', str(dest),
           '--cache', str(work / 'build-cache'), '--jobs', str(args.jobs)]
    for e in extra:
        cmd += ['--extra-generated', str(e)]
    with open(work / 'build.log', 'w') as lf:
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for line in p.stdout:
            lf.write(line)
            if line.startswith('PROGRESS'):
                print(line.strip(), flush=True)
        if p.wait():
            fail(f'Building the app failed; see {work / "build.log"}')

    step(9, STEPS[8])
    app = dest / 'Batman Arkham Origins.app'
    if not args.keep_work:
        for sub in ['translate-exe', 'modules', 'build-cache'] + [w.name for w, _ in dll_dirs]:
            shutil.rmtree(work / sub, ignore_errors=True)
    log(f'DONE {app}')


if __name__ == '__main__':
    main()
