#!/usr/bin/env python3
"""Builds the patched libwebrtc.so that Meteor bundles on Linux.

Fetches the pinned sources (fetch.py), builds gn from source, applies the
patches under patches/ and runs the upstream GN build with the LLVM release
named in sources.json, with no depot_tools, gclient or Chromium sysroot. The
result is a zip laid out like the ones flutter_webrtc downloads, plus a
manifest of what it was made from, which the Linux build of the app checks
(verify.cmake). Meant to run inside the GNOME SDK that the Flatpak builds
against, see docs/libwebrtc.md.
"""

import argparse
import configparser
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

import fetch

TOOL_DIR = Path(__file__).resolve().parent
PATCHES = TOOL_DIR / 'patches'
SOURCES = fetch.SOURCES
# What the app looks up in the library besides flutter_webrtc's interface.
EXPORTS = (TOOL_DIR / 'exports.txt').read_text().split()
FLATPAK_INFO = Path('/.flatpak-info')
COMMIT = re.compile('[0-9a-f]{64}')
GN_CPUS = {'aarch64': 'arm64', 'x86_64': 'x64'}
WRAPPER_PARTS = ['include', 'src', 'BUILD.gn', 'LICENSE']
# The patches the wrapper's own release build applies to WebRTC, in its order.
WRAPPER_WEBRTC_PATCHES = [
    'custom_audio_source_m150.patch',
    'add_libwebrtc_build_target.patch',
    'fix_desktop_capture_compile.patch',
]
GN_ARGS = [
    'is_debug=false',
    'target_os="linux"',
    'rtc_enable_protobuf=false',
    'treat_warnings_as_errors=false',
    'use_llvm_libatomic=false',
    'use_custom_libcxx=true',
    'use_custom_libcxx_for_host=true',
    'use_clang_modules=false',
    'rtc_include_tests=false',
    'rtc_build_tools=false',
    'rtc_build_examples=false',
    'rtc_libvpx_build_vp9=true',
    'enable_libaom=true',
    'is_component_build=false',
    'enable_stripping=true',
    'ffmpeg_branding="Chrome"',
    'rtc_use_h264=true',
    'rtc_use_h265=true',
    'rtc_use_pipewire=true',
    'symbol_level=0',
    'enable_iterator_debugging=false',
    'use_rtti=true',
    'rtc_use_x11=true',
    'clang_use_chrome_plugins=false',
    'rtc_rust=false',
    'enable_rust=false',
    'enable_rust_cxx=false',
    'enable_chromium_prelude=false',
    'use_siso=false',
    'use_sysroot=false',
]


def run(*command, cwd=None, env=None):
    print('+', ' '.join(str(part) for part in command), flush=True)
    subprocess.run([str(part) for part in command], cwd=cwd, env=env, check=True)


def toolchain_env(work):
    llvm = work / 'llvm' / 'bin'
    return {
        **os.environ,
        'PATH': f"{llvm}{os.pathsep}{os.environ['PATH']}",
        'CC': str(llvm / 'clang'),
        'CXX': str(llvm / 'clang++'),
        'AR': str(llvm / 'llvm-ar'),
        'LDFLAGS': '-fuse-ld=lld',
    }


def build_gn(work):
    source = work / 'gn'
    out = source / 'out'
    gn = out / 'gn'
    stamp = out / '.meteor-gn'
    commit = SOURCES['gn']['commit']
    if gn.exists() and stamp.exists() and stamp.read_text() == commit:
        return gn
    env = toolchain_env(work)
    # The shallow fetch has no tags for gen.py to derive a version from.
    run(sys.executable, 'build/gen.py', '--no-last-commit-position', '--no-static-libstdc++',
        cwd=source, env=env)
    (out / 'last_commit_position.h').write_text(
        '#ifndef OUT_LAST_COMMIT_POSITION_H_\n'
        '#define OUT_LAST_COMMIT_POSITION_H_\n'
        '#define LAST_COMMIT_POSITION_NUM 0\n'
        f'#define LAST_COMMIT_POSITION "{commit[:12]}"\n'
        '#endif\n')
    run('ninja', '-C', out, 'gn', env=env)
    stamp.write_text(commit)
    return gn


def patch_series():
    return sorted(PATCHES.glob('*.patch'))


def prepared_state():
    digest = hashlib.sha256()
    for part in (SOURCES['webrtc']['commit'], SOURCES['wrapper']['commit']):
        digest.update(part.encode())
    for patch in patch_series():
        digest.update(patch.name.encode())
        digest.update(patch.read_bytes())
    return digest.hexdigest()


def prepare_sources(work):
    """Puts the wrapper into the WebRTC tree and applies every patch once."""
    src = work / 'src'
    wrapper = work / 'wrapper'
    stamp = work / '.meteor-prepared'
    state = prepared_state()
    if stamp.exists() and stamp.read_text() == state:
        return
    stamp.unlink(missing_ok=True)
    fetch.git(src, 'checkout', '--quiet', '--force', SOURCES['webrtc']['commit'])
    in_tree = src / 'libwebrtc'
    shutil.rmtree(in_tree, ignore_errors=True)
    in_tree.mkdir()
    for part in WRAPPER_PARTS:
        if (wrapper / part).is_dir():
            shutil.copytree(wrapper / part, in_tree / part)
        else:
            shutil.copy2(wrapper / part, in_tree / part)
    apply = ['git', 'apply', '--ignore-space-change', '--ignore-whitespace', '--whitespace=nowarn']
    for name in WRAPPER_WEBRTC_PATCHES:
        run(*apply, wrapper / 'patches' / name, cwd=src)
    for patch in patch_series():
        run(*apply, patch, cwd=src)
    write_gclient_outputs(src)
    stamp.write_text(state)


def write_gclient_outputs(src):
    """Writes what gclient derives from DEPS and what its lastchange hook leaves."""
    build = src / 'build'
    (build / 'config' / 'gclient_args.gni').write_text('generate_location_tags = false\n')
    commit, committed, year = fetch.git(
        build, 'log', '-1', '--format=%H %ct %cd', '--date=format:%Y', capture=True).split()
    (build / 'util' / 'LASTCHANGE').write_text(f'LASTCHANGE={commit}\nLASTCHANGE_YEAR={year}\n')
    (build / 'util' / 'LASTCHANGE.committime').write_text(committed)


def make_sysroot(work, cpu, sdk_files):
    """Shapes a Flatpak runtime's files, which hold only /usr, like a root."""
    sysroot = work / f'sysroot-{cpu}'
    shutil.rmtree(sysroot, ignore_errors=True)
    sysroot.mkdir()
    (sysroot / 'usr').symlink_to(sdk_files)
    for name in ('lib', 'lib64', 'bin'):
        if (sdk_files / name).exists():
            (sysroot / name).symlink_to(f'usr/{name}')
    return sysroot


def gn_args(work, cpu, sysroot):
    args = [
        *GN_ARGS,
        f'target_cpu="{GN_CPUS[cpu]}"',
        f'clang_base_path="{work / "llvm"}"',
        f'clang_version="{SOURCES["llvm"]["version"].split(".")[0]}"',
    ]
    if sysroot:
        args += [
            f'target_sysroot="{sysroot}"',
            f'system_libdir="lib/{cpu}-linux-gnu"',
        ]
    return ' '.join(args)


def build(work, gn, cpu, sysroot, jobs):
    out = work / 'out' / cpu
    env = toolchain_env(work)
    run(gn, 'gen', out, f'--root={work / "src"}', f'--args={gn_args(work, cpu, sysroot)}', env=env)
    ninja = ['ninja', '-C', out]
    if jobs:
        ninja += ['-j', str(jobs)]
    run(*ninja, 'libwebrtc', env=env)
    return out / 'libwebrtc.so'


def listing_digest(files):
    """The digest of `sha256  name` lines, which verify.cmake computes alike."""
    lines = [f'{fetch.sha256_of(path)}  {name}\n' for name, path in sorted(files.items())]
    return hashlib.sha256(''.join(lines).encode()).hexdigest()


def inputs_digest():
    """What in this repository decides what the library is."""
    files = {name: TOOL_DIR / name for name in ('build.py', 'fetch.py', 'sources.json', 'exports.txt')}
    files.update({f'patches/{patch.name}': patch for patch in patch_series()})
    return listing_digest(files)


def interface_digest(include):
    """The headers flutter_webrtc is compiled against."""
    return listing_digest({
        header.relative_to(include).as_posix(): header
        for header in include.rglob('*') if header.is_file()})


def sdk_ref(cpu):
    """The Flatpak runtime sources.json names, by its branch and at any commit of it."""
    sdk = SOURCES['sdks']['build']
    return f"runtime/{sdk['id']}/{cpu}/{sdk['branch']}"


def build_sdk(flatpak_info=FLATPAK_INFO):
    """The Flatpak runtime this runs in."""
    host = platform.machine()
    if not flatpak_info.exists():
        sys.exit(f'not running inside {sdk_ref(host)}; see docs/libwebrtc.md')
    info = configparser.ConfigParser(interpolation=None)
    info.read(flatpak_info)
    found = {'ref': info['Runtime']['runtime'], 'commit': info['Instance']['runtime-commit']}
    return require_sdk(found, host, 'this runs in')


def sysroot_sdk(cpu, deployment):
    """The same runtime for the target architecture, when that is not the host's."""
    # Flatpak deploys to runtime/<id>/<architecture>/<branch>/<commit>.
    *ref, commit = deployment.parts[-5:]
    if (len(ref) != 4 or ref[0] != 'runtime' or not COMMIT.fullmatch(commit)
            or not (deployment / 'files').is_dir()):
        sys.exit(f'{deployment} is not where Flatpak has a runtime;\n'
                 f'take it from: flatpak info --show-location {sdk_ref(cpu)}')
    found = {'ref': '/'.join(ref), 'commit': commit}
    return require_sdk(found, cpu, f'{deployment} is')


def require_sdk(found, cpu, where):
    ref = sdk_ref(cpu)
    if found['ref'] != ref:
        sys.exit(f"sources.json names {ref},\nbut {where} {found['ref']}.")
    return found


def exported(work, library):
    """The names of EXPORTS' kind that `library` defines."""
    symbols = subprocess.run(
        [work / 'llvm' / 'bin' / 'llvm-nm', '--dynamic', '--defined-only', '--format=just-symbols',
         library],
        check=True, capture_output=True, text=True).stdout.split()
    return sorted(name for name in symbols if name.startswith('meteor_'))


def needed_glibc(work, library):
    """The oldest glibc that has every symbol `library` takes from it."""
    symbols = subprocess.run(
        [work / 'llvm' / 'bin' / 'llvm-nm', '--dynamic', '--undefined-only', '--format=just-symbols',
         library],
        check=True, capture_output=True, text=True).stdout.split()
    versions = {name.rpartition('@GLIBC_')[2] for name in symbols if '@GLIBC_' in name}
    return max(versions, key=lambda version: tuple(map(int, version.split('.'))))


def manifest(work, cpu, library, sdks):
    exports = exported(work, library)
    if exports != sorted(EXPORTS):
        sys.exit(f'{library} exports {exports}, and exports.txt lists {sorted(EXPORTS)}')
    llvm = SOURCES['llvm']
    return {
        'cpu': GN_CPUS[cpu],
        'wrapper': {key: SOURCES['wrapper'][key] for key in ('tag', 'commit')},
        'webrtc': {'commit': SOURCES['webrtc']['commit']},
        'inputs': inputs_digest(),
        'interface': interface_digest(work / 'src' / 'libwebrtc' / 'include'),
        'library': {
            'sha256': fetch.sha256_of(library),
            'exports': exports,
            'glibc': needed_glibc(work, library),
        },
        'llvm': {
            'version': llvm['version'],
            'sha256': llvm['archives'][platform.machine()]['sha256'],
        },
        'sdks': sdks,
    }


def package(work, cpu, library, sdks, destination):
    """Writes the zip with the layout of the wrapper's release archives."""
    top = f'linux-{GN_CPUS[cpu]}-release'
    in_tree = work / 'src' / 'libwebrtc'
    archive = destination / f'libwebrtc-{top}.zip'
    destination.mkdir(parents=True, exist_ok=True)
    described = json.dumps(manifest(work, cpu, library, sdks), indent=2) + '\n'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as out:
        out.write(library, f'{top}/lib/libwebrtc.so')
        out.writestr(f'{top}/manifest.json', described)
        out.write(in_tree / 'LICENSE', f'{top}/LICENSE')
        for header in sorted((in_tree / 'include').rglob('*')):
            if header.is_file():
                out.write(header, f'{top}/include/{header.relative_to(in_tree / "include")}')
    print(described, end='')
    print(f'wrote {archive}')
    return archive


def main():
    host = platform.machine()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path, help='directory for sources and build output')
    parser.add_argument('--cpu', choices=sorted(GN_CPUS), default=host,
                        help='target architecture; defaults to the host')
    parser.add_argument('--sdk', type=Path,
                        help="where Flatpak has the target architecture's SDK (flatpak info "
                             "--show-location), when building for another than the host's")
    parser.add_argument('--out', type=Path, help='where the zip goes; defaults to <work>/dist')
    parser.add_argument('--jobs', type=int, help='parallel ninja jobs')
    args = parser.parse_args()
    if (args.cpu != host) != bool(args.sdk):
        parser.error(f'--sdk is for building for another architecture than {host}, and needed then')
    deployment = args.sdk.resolve() if args.sdk else None

    sdks = {
        'build': build_sdk(),
        'sysroot': sysroot_sdk(args.cpu, deployment) if deployment else None,
    }
    work = args.work.resolve()
    fetch.fetch_all(work, work / 'downloads', [args.cpu])
    gn = build_gn(work)
    prepare_sources(work)
    sysroot = make_sysroot(work, args.cpu, deployment / 'files') if deployment else None
    library = build(work, gn, args.cpu, sysroot, args.jobs)
    package(work, args.cpu, library, sdks, (args.out or work / 'dist').resolve())


if __name__ == '__main__':
    main()
