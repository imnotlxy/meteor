"""What building libwebrtc.dll on Linux takes besides what the Linux build does.

The MSVC headers and libraries and those of the Windows SDK come from an
archive of an installation of the Visual Studio Build Tools (see
docs/libwebrtc.md), checked against the digest of its files that
sources.json names. Windows headers and sources name these files in any
case, which a case-sensitive file system does not find, so the unpacked
tree gets links in every spelling the headers and the sources use. The
compiler is the clang-cl of the LLVM extension the Linux build uses, with the
clang runtime library for Windows taken from LLVM's release for Windows.
"""

import hashlib
import json
import os
import re
import shutil
import sys
import tarfile
from pathlib import Path

import fetch

SOURCES = fetch.SOURCES['windows']
# The architectures of Windows by the names GN and flutter_webrtc give them,
# and the ones of clang's runtime library.
CPUS = {'arm64': 'aarch64', 'x64': 'x86_64'}
SDK_INCLUDES = ['ucrt', 'um', 'shared', 'winrt', 'cppwinrt']
SDK_LIBS = ['ucrt', 'um']
INCLUDE = re.compile(rb'^\s*#\s*(?:include|import)\s*[<"]([^>"]+)[>"]', re.MULTILINE)
PRAGMA_LIB = re.compile(rb'#\s*pragma\s+comment\s*\(\s*lib\s*,\s*"([^"]+)"', re.IGNORECASE)
GN_LIB = re.compile(rb'"([A-Za-z0-9_.\-]+\.lib)"', re.IGNORECASE)
SCANNED = {'.h', '.hh', '.hpp', '.hxx', '.inl', '.inc', '.c', '.cc', '.cpp', '.cxx', '.idl',
           '.gn', '.gni'}


def msvc_dir(root):
    return root / 'VC' / 'Tools' / 'MSVC' / SOURCES['msvc']


def kits_dir(root):
    return root / 'Windows Kits' / '10'


def toolchain_command():
    """What makes the archive, run on Windows by the tar that Windows has."""
    msvc, sdk = SOURCES['msvc'], SOURCES['sdk']
    msvc_parts = [f'{msvc}/include', *(f'{msvc}/lib/{cpu}' for cpu in CPUS)]
    sdk_parts = [f'Include/{sdk}',
                 *(f'Lib/{sdk}/{kind}/{cpu}' for kind in SDK_LIBS for cpu in CPUS)]
    return ('tar -cf msvc-sdk.tar '
            f'-C "<Visual Studio>\\VC\\Tools\\MSVC" {" ".join(msvc_parts)} '
            f'-C "C:\\Program Files (x86)\\Windows Kits\\10" {" ".join(sdk_parts)}')


def tree_digest(root):
    """The digest of `sha256  path` lines of every file under `root`, links left out."""
    files = {}
    for directory, _, names in os.walk(root):
        for name in names:
            path = Path(directory) / name
            if not path.is_symlink():
                files[path.relative_to(root).as_posix()] = path
    lines = [f'{fetch.sha256_of(path)}  {name}\n' for name, path in sorted(files.items())]
    return hashlib.sha256(''.join(lines).encode()).hexdigest()


def unpack_toolchain(archive, root):
    """Puts the archive's MSVC and SDK parts where clang-cl's /winsysroot looks."""
    msvc = SOURCES['msvc']
    with tarfile.open(archive) as tar:
        for member in tar:
            name = member.name.replace('\\', '/').lstrip('./')
            if name.startswith(f'{msvc}/'):
                target = root / 'VC' / 'Tools' / 'MSVC'
            elif name.startswith(('Include/', 'Lib/')):
                target = kits_dir(root)
            else:
                sys.exit(f'{archive} has {member.name}, which is no part of MSVC {msvc} '
                         f'or of the Windows SDK; make it with:\n{toolchain_command()}')
            member.name = name
            tar.extract(member, target, filter='data')


def include_dirs(root):
    sdk = kits_dir(root) / 'Include' / SOURCES['sdk']
    return [msvc_dir(root) / 'include', *(sdk / kind for kind in SDK_INCLUDES)]


def lib_dirs(root, cpu):
    sdk = kits_dir(root) / 'Lib' / SOURCES['sdk']
    return [msvc_dir(root) / 'lib' / cpu, *(sdk / kind / cpu for kind in SDK_LIBS)]


def link_lowercase(root):
    """Gives every file and directory with capitals a lowercase name too."""
    for directory, directories, names in os.walk(root):
        present = set(directories) | set(names)
        for name in directories + names:
            lower = name.lower()
            if lower != name and lower not in present:
                (Path(directory) / lower).symlink_to(name)
                present.add(lower)


def resolve_spelling(base, spelling):
    """Makes `spelling` under `base` name what it names in another case, if anything."""
    current = base
    for part in spelling.split('/'):
        if part in ('', '.', '..'):
            return
        candidate = current / part
        if not candidate.exists() and not candidate.is_symlink():
            if not current.is_dir():
                return
            matches = [entry for entry in os.listdir(current) if entry.lower() == part.lower()]
            if not matches:
                return
            candidate.symlink_to(matches[0])
        current = candidate


def spellings(trees):
    """The headers and libraries that the files under `trees` name."""
    headers, libraries = set(), set()
    for tree in trees:
        for directory, _, names in os.walk(tree):
            for name in names:
                path = Path(directory) / name
                if path.suffix.lower() not in SCANNED or path.is_symlink():
                    continue
                text = path.read_bytes()
                headers.update(m.decode(errors='replace') for m in INCLUDE.findall(text))
                libraries.update(m.decode(errors='replace') for m in PRAGMA_LIB.findall(text))
                if path.suffix in ('.gn', '.gni'):
                    libraries.update(m.decode() for m in GN_LIB.findall(text))
    return headers, {lib if lib.lower().endswith('.lib') else f'{lib}.lib' for lib in libraries}


def link_spellings(root, sources):
    headers, libraries = spellings([*include_dirs(root), sources])
    for directory in include_dirs(root):
        for header in headers:
            resolve_spelling(directory, header.replace('\\', '/'))
    for cpu in CPUS:
        for directory in lib_dirs(root, cpu):
            for library in libraries:
                if '/' not in library and '\\' not in library:
                    resolve_spelling(directory, library)


def write_environments(root):
    """Writes the SetEnv.<cpu>.json that //build/toolchain/win/setup_toolchain.py reads.

    Only include and library paths matter here: the compiler and linker are
    clang-cl and lld-link, and the cl.exe that the script looks for on PATH
    is never run, so an empty file stands for it.
    """
    msvc = msvc_dir(root).relative_to(root).parts
    sdk = kits_dir(root).relative_to(root).parts
    # GN asks for an x86 environment too whenever it targets x64, and builds
    # nothing with it, so it has empty library directories, which the script
    # only checks to be there.
    for cpu in [*CPUS, 'x86']:
        bin_dir = [*msvc, 'bin', 'Hostx64', cpu]
        (root.joinpath(*bin_dir)).mkdir(parents=True, exist_ok=True)
        root.joinpath(*bin_dir, 'cl.exe').touch()
        if cpu not in CPUS:
            for directory in lib_dirs(root, cpu):
                directory.mkdir(parents=True, exist_ok=True)
        environment = {
            'env': {
                'PATH': [bin_dir],
                'INCLUDE': [[*sdk, 'Include', SOURCES['sdk'], kind] for kind in SDK_INCLUDES]
                           + [[*msvc, 'include']],
                'LIB': [[*msvc, 'lib', cpu]]
                       + [[*sdk, 'Lib', SOURCES['sdk'], kind, cpu] for kind in SDK_LIBS],
                'LIBPATH': [[*msvc, 'lib', cpu]],
                'VSINSTALLDIR': [['.']],
            },
        }
        bin_sdk = kits_dir(root) / 'bin'
        bin_sdk.mkdir(exist_ok=True)
        (bin_sdk / f'SetEnv.{cpu}.json').write_text(json.dumps(environment, indent=2) + '\n')


def prepare_toolchain(work, archive, sources):
    """Unpacks the archive once per archive and sources, and checks its files."""
    root = work / 'winsysroot'
    stamp = work / '.meteor-winsysroot'
    state = hashlib.sha256(' '.join([
        fetch.sha256_of(archive), fetch.sha256_of(__file__), sources_state(work),
    ]).encode()).hexdigest()
    if stamp.exists() and stamp.read_text() == state:
        return root
    stamp.unlink(missing_ok=True)
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    unpack_toolchain(archive, root)
    found = tree_digest(root)
    if found != SOURCES['toolchain']:
        sys.exit(f'The files of {archive} have digest {found},\n'
                 f"and sources.json names {SOURCES['toolchain']} for MSVC {SOURCES['msvc']} "
                 f"and Windows SDK {SOURCES['sdk']}.\nMake it with:\n{toolchain_command()}")
    link_lowercase(root)
    link_spellings(root, sources)
    write_environments(root)
    stamp.write_text(state)
    return root


def sources_state(work):
    stamp = work / '.meteor-prepared'
    return stamp.read_text() if stamp.exists() else ''


def fetch_runtime(work, downloads, cpu):
    """Unpacks clang's runtime library for Windows on `cpu` from its pinned archive."""
    runtime = SOURCES['runtimes'][cpu]
    unpacked = work / f'windows-runtime-{cpu}'
    stamp = unpacked / '.meteor-runtime'
    name = f'clang_rt.builtins-{CPUS[cpu]}.lib'
    if not (stamp.exists() and stamp.read_text() == runtime['sha256']):
        shutil.rmtree(unpacked, ignore_errors=True)
        archive = downloads / runtime['url'].rsplit('/', 1)[1]
        fetch.download(runtime['url'], runtime['sha256'], archive)
        fetch.unpack(archive, [f'lib/clang/*/lib/windows/{name}'], unpacked)
        stamp.write_text(runtime['sha256'])
    libraries = list(unpacked.glob(f'lib/clang/*/lib/windows/{name}'))
    if len(libraries) != 1:
        sys.exit(f"{runtime['url']} has {len(libraries)} {name}, and one was expected")
    return libraries[0]


def clang_tree(work, downloads, cpu, extension, version):
    """A tree of links to the LLVM extension, which cannot be written to, with
    the runtime library for Windows where GN looks for it under the compiler."""
    runtime = fetch_runtime(work, downloads, cpu)
    tree = work / 'llvm'
    shutil.rmtree(tree, ignore_errors=True)
    resources = Path('lib') / 'clang' / version
    (tree / resources / 'lib' / 'windows').mkdir(parents=True)
    (tree / 'bin').symlink_to(extension / 'bin')
    for directory in (resources, resources / 'lib'):
        for entry in (extension / directory).iterdir():
            link = tree / directory / entry.name
            if not link.exists():
                link.symlink_to(entry)
    (tree / resources / 'lib' / 'windows' / runtime.name).symlink_to(runtime)
    return tree


def gn_args(cpu):
    return [
        'target_os="win"',
        f'target_cpu="{cpu}"',
        'is_clang=true',
        'use_custom_libcxx=false',
    ]


def environment(root):
    """What //build/vs_toolchain.py takes the toolchain from where it has no installed one.

    GN runs it again when ninja regenerates, so ninja needs it too.
    """
    return {
        'GYP_MSVS_OVERRIDE_PATH': str(root),
        'WINDOWSSDKDIR': str(kits_dir(root)),
    }
