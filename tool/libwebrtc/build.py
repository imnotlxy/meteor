#!/usr/bin/env python3
"""Builds the patched libwebrtc that Meteor bundles on Linux and Windows.

Fetches the pinned sources (fetch.py), builds gn from source, applies the
patches under patches/ and runs the upstream GN build with the clang of the
Flatpak LLVM extension named in sources.json, with no depot_tools, gclient or
Chromium sysroot. The result is a zip laid out like the ones flutter_webrtc
downloads, plus a manifest of what it was made from, which the build of the
app checks (verify.cmake). Meant to run inside the GNOME SDK that the Flatpak
builds against, also when it builds for Windows (windows.py), see
docs/libwebrtc.md.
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
import windows

TOOL_DIR = Path(__file__).resolve().parent
PATCHES = TOOL_DIR / 'patches'
SOURCES = fetch.SOURCES
# What the app looks up in the Linux library besides flutter_webrtc's interface.
EXPORTS = (TOOL_DIR / 'exports.txt').read_text().split()
OSES = ['linux', 'windows']
FLATPAK_INFO = Path('/.flatpak-info')
# Where a Flatpak SDK has its extensions, each under the last part of its name.
EXTENSIONS = Path('/usr/lib/sdk')
GN_CPUS = {'aarch64': 'arm64', 'x86_64': 'x64'}
WRAPPER_PARTS = ['include', 'src', 'BUILD.gn', 'LICENSE']
# The patches the wrapper's own release builds apply to WebRTC, those of the
# Linux one and then the one only the Windows one has. Each changes code of
# only one of the two, so both build from one tree.
WRAPPER_WEBRTC_PATCHES = [
    'custom_audio_source_m150.patch',
    'add_libwebrtc_build_target.patch',
    'fix_desktop_capture_compile.patch',
    'allow_176k4_192k_shared_mode_formats.patch',
]
# The arguments of the wrapper's release builds, and what this build needs.
GN_ARGS = [
    'is_debug=false',
    'rtc_enable_protobuf=false',
    'treat_warnings_as_errors=false',
    'use_custom_libcxx_for_host=true',
    'use_llvm_libatomic=false',
    'use_clang_modules=false',
    'rtc_include_tests=false',
    'rtc_build_tools=false',
    'rtc_build_examples=false',
    'rtc_libvpx_build_vp9=true',
    'enable_libaom=true',
    'is_component_build=false',
    'ffmpeg_branding="Chrome"',
    'rtc_use_h264=true',
    'rtc_use_h265=true',
    'symbol_level=0',
    'enable_iterator_debugging=false',
    'clang_use_chrome_plugins=false',
    'rtc_rust=false',
    'enable_rust=false',
    'enable_rust_cxx=false',
    'enable_chromium_prelude=false',
    'use_siso=false',
    'use_sysroot=false',
]
LINUX_GN_ARGS = [
    'target_os="linux"',
    'use_custom_libcxx=true',
    'enable_stripping=true',
    'rtc_use_pipewire=true',
    'use_rtti=true',
    'rtc_use_x11=true',
]
# The library's name and the top directory of the zip, by its OS.
LIBRARIES = {'linux': 'libwebrtc.so', 'windows': 'libwebrtc.dll'}
RELEASES = {'linux': 'linux', 'windows': 'win'}


def run(*command, cwd=None, env=None):
    print('+', ' '.join(str(part) for part in command), flush=True)
    subprocess.run([str(part) for part in command], cwd=cwd, env=env, check=True)


def toolchain_env(tools):
    return {
        **os.environ,
        'PATH': f"{tools}{os.pathsep}{os.environ['PATH']}",
        'CC': str(tools / 'clang'),
        'CXX': str(tools / 'clang++'),
        'AR': str(tools / 'llvm-ar'),
        'LDFLAGS': '-fuse-ld=lld',
    }


def build_gn(work, tools):
    source = work / 'gn'
    out = source / 'out'
    gn = out / 'gn'
    stamp = out / '.meteor-gn'
    commit = SOURCES['gn']['commit']
    if gn.exists() and stamp.exists() and stamp.read_text() == commit:
        return gn
    env = toolchain_env(tools)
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


def gn_args(clang, target, cpu):
    args = [
        *GN_ARGS,
        f'clang_base_path="{clang}"',
        f'clang_version="{clang_version(clang)}"',
    ]
    if target == 'windows':
        return ' '.join(args + windows.gn_args(cpu))
    return ' '.join([*args, *LINUX_GN_ARGS, f'target_cpu="{GN_CPUS[cpu]}"'])


def build(work, gn, target, cpu, clang, llvm, winsysroot, jobs):
    """Builds the library with the compiler under `clang`, which `llvm` describes."""
    out = work / 'out' / (cpu if target == 'linux' else f'{target}-{cpu}')
    # Ninja does not tell an updated compiler from the one that built what is
    # there, and the manifest names only one.
    stamp = out / '.meteor-llvm'
    if out.exists() and not (stamp.exists() and stamp.read_text() == llvm['commit']):
        shutil.rmtree(out)
    env = toolchain_env(clang / 'bin')
    if target == 'windows':
        env.update(windows.environment(winsysroot))
    run(gn, 'gen', out, f'--root={work / "src"}', f'--args={gn_args(clang, target, cpu)}', env=env)
    stamp.write_text(llvm['commit'])
    ninja = ['ninja', '-C', out]
    if jobs:
        ninja += ['-j', str(jobs)]
    run(*ninja, 'libwebrtc', env=env)
    return out / LIBRARIES[target]


def text_digest(path):
    """The SHA-256 of a text file with LF line ends, which Windows checkouts and
    flutter_webrtc's Windows release turn into CRLF."""
    return hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest()


def listing_digest(files):
    """The digest of `sha256  name` lines, which verify.cmake computes alike."""
    lines = [f'{text_digest(path)}  {name}\n' for name, path in sorted(files.items())]
    return hashlib.sha256(''.join(lines).encode()).hexdigest()


def inputs_digest():
    """What in this repository decides what the library is."""
    files = {name: TOOL_DIR / name
             for name in ('build.py', 'fetch.py', 'windows.py', 'sources.json', 'exports.txt')}
    files.update({f'patches/{patch.name}': patch for patch in patch_series()})
    return listing_digest(files)


def interface_digest(include):
    """The headers flutter_webrtc is compiled against."""
    return listing_digest({
        header.relative_to(include).as_posix(): header
        for header in include.rglob('*') if header.is_file()})


def runtime_ref(runtime, cpu):
    """A Flatpak runtime sources.json names, by its branch and at any commit of it."""
    return f"runtime/{runtime['id']}/{cpu}/{runtime['branch']}"


def sandbox(flatpak_info):
    host = platform.machine()
    if not flatpak_info.exists():
        sys.exit(f"not running inside {runtime_ref(SOURCES['sdks']['build'], host)}; "
                 'see docs/libwebrtc.md')
    info = configparser.ConfigParser(interpolation=None)
    info.read(flatpak_info)
    return info


def build_sdk(flatpak_info=FLATPAK_INFO):
    """The Flatpak runtime this runs in."""
    info = sandbox(flatpak_info)
    ref = runtime_ref(SOURCES['sdks']['build'], platform.machine())
    found = {'ref': info['Runtime']['runtime'], 'commit': info['Instance']['runtime-commit']}
    if found['ref'] != ref:
        sys.exit(f"sources.json names {ref},\nbut this runs in {found['ref']}.")
    return found


def llvm_directory(extensions=EXTENSIONS):
    return extensions / SOURCES['sdks']['llvm']['id'].rsplit('.', 1)[1]


def llvm_extension(flatpak_info=FLATPAK_INFO, extensions=EXTENSIONS):
    """The SDK extension with the compiler, as the sandbox has it."""
    extension = SOURCES['sdks']['llvm']
    ref = runtime_ref(extension, platform.machine())
    mounted = dict(
        entry.split('=', 1)
        for entry in sandbox(flatpak_info)['Instance'].get('runtime-extensions', '').split(';')
        if '=' in entry)
    description = llvm_directory(extensions) / 'manifest.json'
    if extension['id'] not in mounted or not description.exists():
        sys.exit(f'the sandbox has no {ref}; install it with `just flatpak-deps`')
    described = json.loads(description.read_text())
    found = {
        'ref': f"runtime/{described['id']}/{platform.machine()}/{described['branch']}",
        'commit': mounted[extension['id']],
    }
    if found['ref'] != ref:
        sys.exit(f"sources.json names {ref},\nbut the sandbox has {found['ref']}.")
    return found


def clang_version(clang):
    """The name of clang's resource directory, which is its major version."""
    versions = sorted(entry.name for entry in (clang / 'lib' / 'clang').iterdir())
    if len(versions) != 1:
        sys.exit(f'{clang}/lib/clang has {versions}, and one version was expected')
    return versions[0]


def require_host(parser, target, cpu):
    """The extension's clang only has the code generator of its own architecture."""
    host = platform.machine()
    buildable = host if target == 'linux' else GN_CPUS[host]
    if cpu != buildable:
        parser.error(
            f"{SOURCES['sdks']['llvm']['id']} on {host} compiles for {buildable} only; "
            f'build for {cpu} on a machine of that architecture')


def exported(tools, target, library):
    """The names of EXPORTS' kind that `library` defines."""
    if target == 'windows':
        listing = subprocess.run(
            [tools / 'llvm-readobj', '--coff-exports', library],
            check=True, capture_output=True, text=True).stdout
        symbols = re.findall(r'^\s*Name: (\S+)$', listing, re.MULTILINE)
    else:
        symbols = subprocess.run(
            [tools / 'llvm-nm', '--dynamic', '--defined-only',
             '--format=just-symbols', library],
            check=True, capture_output=True, text=True).stdout.split()
    return sorted(name for name in symbols if name.startswith('meteor_'))


def loaded_dlls(tools, library):
    """The DLLs `library` loads, delay-loaded ones too, in lower case."""
    listing = subprocess.run(
        [tools / 'llvm-readobj', '--coff-imports', library],
        check=True, capture_output=True, text=True).stdout
    return sorted({name.lower() for name in re.findall(r'^\s*Name: (\S+\.dll)$', listing,
                                                       re.MULTILINE | re.IGNORECASE)})


def needed_glibc(tools, library):
    """The oldest glibc that has every symbol `library` takes from it."""
    symbols = subprocess.run(
        [tools / 'llvm-nm', '--dynamic', '--undefined-only', '--format=just-symbols',
         library],
        check=True, capture_output=True, text=True).stdout.split()
    versions = {name.rpartition('@GLIBC_')[2] for name in symbols if '@GLIBC_' in name}
    return max(versions, key=lambda version: tuple(map(int, version.split('.'))))


def manifest(work, tools, target, cpu, library, sdks):
    exports = exported(tools, target, library)
    # The Windows library has none of the portal code these belong to.
    expected = sorted(EXPORTS) if target == 'linux' else []
    if exports != expected:
        sys.exit(f'{library} exports {exports}, and {expected} were expected')
    described = {
        'os': target,
        'cpu': GN_CPUS.get(cpu, cpu),
        'wrapper': {key: SOURCES['wrapper'][key] for key in ('tag', 'commit')},
        'webrtc': {'commit': SOURCES['webrtc']['commit']},
        'inputs': inputs_digest(),
        'interface': interface_digest(work / 'src' / 'libwebrtc' / 'include'),
        'library': {
            'sha256': fetch.sha256_of(library),
            'exports': exports,
        },
        'sdks': sdks,
    }
    if target == 'linux':
        described['library']['glibc'] = needed_glibc(tools, library)
    else:
        # verify.cmake refuses the DLL otherwise; telling it here saves the copy.
        known = (TOOL_DIR / 'windows-dependents.txt').read_text().split()
        unknown = [name for name in loaded_dlls(tools, library) if name not in known]
        if unknown:
            sys.exit(f'{library} loads {unknown}, which windows-dependents.txt does not name')
        described['toolchain'] = {
            **{key: windows.SOURCES[key] for key in ('msvc', 'sdk', 'toolchain')},
            'runtime': windows.SOURCES['runtimes'][cpu]['sha256'],
        }
    return described


def package(work, tools, target, cpu, library, sdks, destination):
    """Writes the zip with the layout of the wrapper's release archives."""
    top = f'{RELEASES[target]}-{GN_CPUS.get(cpu, cpu)}-release'
    in_tree = work / 'src' / 'libwebrtc'
    archive = destination / f'libwebrtc-{top}.zip'
    destination.mkdir(parents=True, exist_ok=True)
    described = json.dumps(manifest(work, tools, target, cpu, library, sdks), indent=2) + '\n'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as out:
        out.write(library, f'{top}/lib/{LIBRARIES[target]}')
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
    parser.add_argument('--os', choices=OSES, default='linux', dest='target',
                        help='the OS the library is for; defaults to Linux')
    parser.add_argument('--cpu', choices=sorted({*GN_CPUS, *windows.CPUS}),
                        help="target architecture, which has to be the host's; "
                             'by the names of Linux (aarch64, x86_64) or of Windows (arm64, x64)')
    parser.add_argument('--toolchain', type=Path,
                        help='the archive of MSVC and the Windows SDK, when building for Windows; '
                             'see docs/libwebrtc.md')
    parser.add_argument('--out', type=Path, help='where the zip goes; defaults to <work>/dist')
    parser.add_argument('--jobs', type=int, help='parallel ninja jobs')
    args = parser.parse_args()
    if args.target == 'windows':
        cpu = args.cpu or GN_CPUS[host]
        if cpu not in windows.CPUS:
            parser.error(f'Windows runs on {", ".join(windows.CPUS)}, not {cpu}')
        if not args.toolchain:
            parser.error('a build for Windows takes --toolchain')
        if not args.toolchain.is_file():
            parser.error(f'{args.toolchain} is missing; make it with:\n'
                         f'{windows.toolchain_command()}')
    else:
        cpu = args.cpu or host
        if cpu not in GN_CPUS:
            parser.error(f'Linux is built for {", ".join(GN_CPUS)}, not {cpu}')
        if args.toolchain:
            parser.error('--toolchain is for building for Windows')
    require_host(parser, args.target, cpu)

    sdks = {'build': build_sdk(), 'llvm': llvm_extension()}
    extension = llvm_directory()
    tools = extension / 'bin'
    work = args.work.resolve()
    fetch.fetch_all(work)
    gn = build_gn(work, tools)
    prepare_sources(work)
    clang, winsysroot = extension, None
    if args.target == 'windows':
        clang = windows.clang_tree(
            work, work / 'downloads', cpu, extension, clang_version(extension))
        winsysroot = windows.prepare_toolchain(work, args.toolchain.resolve(), work / 'src')
    library = build(work, gn, args.target, cpu, clang, sdks['llvm'], winsysroot, args.jobs)
    package(work, tools, args.target, cpu, library, sdks, (args.out or work / 'dist').resolve())


if __name__ == '__main__':
    main()
