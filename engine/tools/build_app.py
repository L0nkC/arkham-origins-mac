#!/usr/bin/env python3
"""Compile and link the Arkham Origins app bundle from translated C sources.

usage: build_app.py --exe BatmanOrigins.exe --generated <exe emit dir> [--extra-generated <dll emit dir>]...
                    --modules <rebased dll dir> --icon <icon.png> --out <dir> [--cache <dir>] [--jobs N]
       build_app.py --host-check      (compile the host sources only; no game inputs needed)
"""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile

from app_icon import compile_icon

ROOT = Path(__file__).resolve().parents[1]
R = ROOT / 'recomp'
H = R / 'host'
M = ROOT / 'macos'

APP_NAME = 'Batman Arkham Origins'
EXE_NAME = 'ArkhamOrigins'
BUNDLE_ID = 'dev.arkhamoriginsmac.game'
DEFINE = '-DAO_GAME_ORIGINS'


def run(cmd):
    subprocess.run(cmd, check=True)


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for block in iter(lambda: f.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


def deployment_target():
    try:
        major = int(platform.mac_ver()[0].split('.')[0])
    except (ValueError, IndexError):
        return '14.0'
    return f'{max(major, 14)}.0'


def find_unicorn(explicit):
    cands = [explicit] if explicit else []
    try:
        cands.append(Path(subprocess.check_output(['brew', '--prefix', 'unicorn'], text=True,
                                                  stderr=subprocess.DEVNULL).strip()))
    except (OSError, subprocess.CalledProcessError):
        pass
    cands += [Path('/opt/homebrew/opt/unicorn'), Path('/opt/homebrew'), Path('/usr/local/opt/unicorn')]
    for p in cands:
        if p and (p / 'include/unicorn/unicorn.h').is_file() and (p / 'lib/libunicorn.a').is_file():
            return p
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--host-check', action='store_true', help='compile host sources only')
    p.add_argument('--exe', type=Path, help='the BatmanOrigins.exe the sources were translated from')
    p.add_argument('--generated', type=Path, help='emit.py output for the exe')
    p.add_argument('--extra-generated', type=Path, action='append', default=[], help='emit.py output of a game DLL')
    p.add_argument('--modules', type=Path, help='rebased game DLLs, bundled in Resources/modules')
    p.add_argument('--icon', type=Path, help='app icon: PNG (>= 1024 px square) or .icns')
    p.add_argument('--out', type=Path, default=Path('build'))
    p.add_argument('--cache', type=Path, help='object cache directory')
    p.add_argument('--jobs', type=int, default=os.cpu_count() or 4)
    p.add_argument('--unicorn-prefix', type=Path)
    args = p.parse_args()

    if not args.host_check:
        missing = [n for n, v in (('--exe', args.exe), ('--generated', args.generated), ('--modules', args.modules),
                                  ('--icon', args.icon)) if not v or not v.exists()]
        if missing:
            p.error('missing or nonexistent: ' + ', '.join(missing))
    if not shutil.which('xcrun'):
        p.exit(1, 'Xcode Command Line Tools are required: xcode-select --install\n')
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    cc = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--find', 'clang'], text=True).strip()
    unicorn = find_unicorn(args.unicorn_prefix)
    if not unicorn:
        p.exit(1, 'Unicorn engine not found: brew install unicorn\n')

    sig = hashlib.sha256(subprocess.check_output([cc, '--version']) + sdk.encode())
    for hdr in sorted({h for d in (R, M) for h in d.rglob('*.h')}):
        sig.update(str(hdr.relative_to(ROOT)).encode() + hdr.read_bytes())
    config = sig.digest()

    sources = [M / n for n in ('AOApp.m', 'AOGameView.m', 'AOPad.c', 'AODisplay.c', 'AOLSFG.m', 'OptionsOrigins.m',
                               'AOAudioMixer.c', 'AONativeMedia.m', 'AONativeVideo.m')]
    sources += [H / 'd3d9_metal.m', H / 'd3d11.m', H / 'dshow.m', R / 'rt_dispatch.c']
    sources += sorted(H.glob('*.c'))
    if not args.host_check:
        for d in [args.generated] + args.extra_generated:
            sources += [d / 'table.c', d / 'stubs.c'] + sorted(d.glob('tu_*.c'))

    manifest_path = args.cache / 'manifest.json' if args.cache else None
    old_manifest = {}
    if args.cache:
        args.cache.mkdir(parents=True, exist_ok=True)
        if manifest_path.exists():
            old_manifest = json.loads(manifest_path.read_text())

    args.out.mkdir(parents=True, exist_ok=True)
    target = deployment_target()
    base = [cc, '-target', f'arm64-apple-macos{target}', '-isysroot', sdk]
    with tempfile.TemporaryDirectory(dir=args.out) as temp:
        tmp = Path(temp)

        def compile_one(item):
            idx, src = item
            content = src.read_bytes()
            # -O2: same results as -O1 in the differential test (x86 reference vs translated code),
            # and the game's frame is CPU-bound on this code. No per-call trace ring: it costs every call.
            flags = ['-O2', '-I', str(H), '-I', str(R), '-I', str(M), DEFINE]
            if src.name == 'fallback.c':
                flags += ['-I', str(unicorn / 'include')]
            if src.suffix == '.m':
                flags += ['-fobjc-arc', '-Wno-deprecated-declarations']
            # host stand-ins (shims_origins.c): StaticLoadObject is wrapped to emulate its catch (TCHAR*) block;
            # the CRT memcmp is replaced by a native one. The translated definitions are renamed to *_body.
            patched = None
            if args.generated and src.parent.resolve() == args.generated.resolve():
                for fn in (b'491a90', b'41ee90'):
                    old = b'void g_' + fn + b'(CPU *c){'       # the definition (declarations end in ';')
                    if old in content:
                        content = content.replace(old, b'void g_' + fn + b'_body(CPU *c){', 1)
                        patched = tmp / f'patched-{idx}-{src.name}'
                if patched:
                    patched.write_bytes(content)
            key = hashlib.sha256(config + json.dumps(base + flags).encode() + src.name.encode() + content).hexdigest()
            stored = args.cache / (key + '.o') if args.cache else None
            if stored and stored.exists() and old_manifest.get(stored.name) == digest(stored):
                return str(stored), True
            out = tmp / f'{idx}.o'
            cmd = base + flags + ['-c', str(patched or src), '-o', str(out)]
            res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            if res.returncode != 0:
                raise RuntimeError(f'compile failed: {src}\n{res.stdout}')
            if stored:
                os.replace(out, stored)
                out = stored
            return str(out), False

        objects = [None] * len(sources)
        done = reused = 0
        total = len(sources)
        print(f'Compiling {total} source files with {args.jobs} jobs', flush=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futs = {pool.submit(compile_one, it): it[0] for it in enumerate(sources)}
            last = -1
            for fut in concurrent.futures.as_completed(futs):
                objects[futs[fut]], was_cached = fut.result()
                done += 1
                reused += was_cached
                pct = done * 100 // total
                if pct != last:
                    print(f'PROGRESS compile {pct}', flush=True)
                    last = pct
        print(f'Compiled: {done - reused} built, {reused} cached', flush=True)
        if args.cache:
            manifest_path.write_text(json.dumps({Path(o).name: digest(o) for o in objects}))
        if args.host_check:
            print(f'PASS: host sources compile ({len(objects)} files)')
            return

        bundle = tmp / (APP_NAME + '.app')
        contents = bundle / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        resources = contents / 'Resources'
        resources.mkdir()
        frameworks = ['Foundation', 'AppKit', 'Metal', 'MetalFX', 'QuartzCore', 'CoreGraphics', 'AVFoundation',
                      'CoreVideo', 'CoreMedia', 'ImageIO', 'UniformTypeIdentifiers', 'GameController',
                      'CoreHaptics', 'Vision']
        print('Linking', flush=True)
        run(base + objects + [str(unicorn / 'lib/libunicorn.a')] +
            [v for f in frameworks for v in ('-framework', f)] +
            ['-Wl,-stack_size,0x4000000', '-Wl,-headerpad_max_install_names', '-o', str(contents / 'MacOS' / EXE_NAME)])
        shutil.copytree(args.modules, resources / 'modules')
        info = dict(
            CFBundleDevelopmentRegion='en', CFBundleExecutable=EXE_NAME, CFBundleName=APP_NAME,
            CFBundleDisplayName=APP_NAME, CFBundleIdentifier=BUNDLE_ID, CFBundlePackageType='APPL',
            CFBundleVersion='11', CFBundleShortVersionString='2.1.1', CFBundleInfoDictionaryVersion='6.0',
            LSMinimumSystemVersion=target, LSApplicationCategoryType='public.app-category.games',
            NSHighResolutionCapable=True, NSPrefersDisplaySafeAreaCompatibilityMode=False,
            GCSupportedGameControllers=[{'ProfileName': 'ExtendedGamepad'}],
            AOExecutableSHA256=digest(args.exe), AOGuestCallTraceEnabled=False,
        )
        info.update(compile_icon(tmp, resources, args.icon))
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        (contents / 'PkgInfo').write_text('APPL????')
        run(['codesign', '--force', '--deep', '--sign', '-', str(bundle)])
        final = args.out / (APP_NAME + '.app')
        if final.exists():
            shutil.rmtree(final)
        shutil.move(str(bundle), str(final))
        print(final.resolve(), flush=True)


if __name__ == '__main__':
    main()
