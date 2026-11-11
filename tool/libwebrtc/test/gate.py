#!/usr/bin/env python3
"""Checks that verify.cmake takes the archive build.py describes, and no other.

    tool/libwebrtc/test/gate.py

Needs no built libwebrtc: a library of empty functions stands for it, and a
directory made here for flutter_webrtc's. For Windows a script that answers
like dumpbin tells what the DLL and flutter_webrtc's import library have.
The manifest's digests come from build.py, so this also holds the two to
computing them alike.

Exits with 77, and says what is missing, where it cannot run.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL_DIR = HERE.parent
sys.path.insert(0, str(TOOL_DIR))
sys.dont_write_bytecode = True
import build  # noqa: E402
import fetch  # noqa: E402

SKIPPED = 77
RELEASE = build.SOURCES['wrapper']['tag']


def compile_library(path, exports):
    path.parent.mkdir(parents=True, exist_ok=True)
    source = path.with_suffix('.c')
    source.write_text(''.join(f'void {name}(void) {{}}\n' for name in exports))
    subprocess.run(['cc', '-shared', '-fPIC', '-o', path, source], check=True)


# What `dumpbin -nologo -exports` writes, with the names of <file>.names.
FAKE_DUMPBIN = r'''#!/usr/bin/env python3
import sys
from pathlib import Path

path = Path(sys.argv[-1])
names = Path(f'{path}.names').read_text().split()
print(f'\nDump of file {path}\n')
if path.suffix == '.lib':
    print('File Type: LIBRARY\n\n     Exports\n\n       ordinal    name\n')
    for name in names:
        print(f'                  {name} (public: void __cdecl {name}(void))')
else:
    print('File Type: DLL\n\n    ordinal hint RVA      name\n')
    for ordinal, name in enumerate(names, 1):
        print(f'{ordinal:11} {ordinal - 1:4X} {4096 * ordinal:08X} {name}')
print('\n  Summary\n\n        1000 .data\n        2000 .text')
'''
# Names as MSVC gives C++ functions, among them one with brackets.
WINDOWS_IMPORTS = ['??0string@portable@@QEAA@XZ', '?Initialize@LibWebRTC@libwebrtc@@SA_NXZ',
                   '?Create@A@libwebrtc@@SA?AV?$scoped_refptr@VA@libwebrtc@@@2@XZ']


def make_dumpbin(path):
    path.write_text(FAKE_DUMPBIN)
    path.chmod(0o755)
    return path


def make_plugin(directory, imports=WINDOWS_IMPORTS):
    include = directory / 'libwebrtc' / 'include'
    (include / 'base').mkdir(parents=True)
    (include / 'rtc_types.h').write_text('struct A;\n')
    (include / 'base' / 'refcount.h').write_text('struct B;\n')
    (directory / 'libwebrtc_version.ini').write_text(f'[libwebrtc]\nbinary_version = {RELEASE}\n')
    import_library = directory / 'libwebrtc' / 'lib' / 'libwebrtc.dll.lib'
    import_library.parent.mkdir(parents=True)
    import_library.write_bytes(b'!<arch>\n')
    Path(f'{import_library}.names').write_text('\n'.join(imports))
    return directory


def make_archive(directory, plugin, exports=build.EXPORTS, target='linux'):
    if target == 'windows':
        library = directory / 'lib' / 'libwebrtc.dll'
        library.parent.mkdir(parents=True, exist_ok=True)
        library.write_bytes(b'MZ' + '\n'.join(exports).encode())
        Path(f'{library}.names').write_text('\n'.join(exports))
    else:
        library = directory / 'lib' / 'libwebrtc.so'
        compile_library(library, exports)
    (directory / 'manifest.json').write_text(json.dumps({
        'os': target,
        'cpu': 'arm64',
        'wrapper': {'tag': RELEASE},
        'inputs': build.inputs_digest(),
        'interface': build.interface_digest(plugin / 'libwebrtc' / 'include'),
        'library': {'sha256': fetch.sha256_of(library)},
    }))
    return directory


def verify(archive, plugin, cpu='arm64', tool=TOOL_DIR, target='linux', dumpbin=None):
    result = subprocess.run(
        ['cmake', f'-DUNPACKED={archive}', f'-DTARGET_OS={target}', f'-DTARGET_CPU={cpu}',
         f'-DPLUGIN_THIRD_PARTY={plugin}', '-DNM=nm', f'-DDUMPBIN={dumpbin}',
         '-P', tool / 'verify.cmake'],
        capture_output=True, text=True)
    return [line.removeprefix('error: libwebrtc archive: ')
            for line in result.stderr.splitlines() if line.startswith('error: ')], result


def edit_manifest(archive, change):
    path = archive / 'manifest.json'
    manifest = json.loads(path.read_text())
    change(manifest)
    path.write_text(json.dumps(manifest))


def main():
    for program in ('cmake', 'cc', 'nm'):
        if not shutil.which(program):
            print(f'SKIPPED: {program} is not installed')
            sys.exit(SKIPPED)
    failures = []

    def case(name, refusals, result, *expected):
        """Passes when each refusal has its part of `expected`, and there are no others."""
        told = len(refusals) == len(expected) and all(
            part in refusal for part, refusal in zip(expected, refusals))
        if told and (result.returncode == 0) == (not expected):
            print(f'ok     {name}')
        else:
            print(f'FAILED {name}: expected {list(expected)}, got exit {result.returncode}\n'
                  f'{result.stderr}')
            failures.append(name)

    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        plugin = make_plugin(scratch / 'plugin')

        def archive(name, **options):
            return make_archive(scratch / name, plugin, **options)

        case('takes_what_build_describes', *verify(archive('good'), plugin))
        case('refuses_another_architecture', *verify(archive('cpu'), plugin, cpu='x64'),
             'the architecture')

        bare = archive('bare')
        (bare / 'manifest.json').unlink()
        case('refuses_an_archive_without_manifest', *verify(bare, plugin), 'no manifest.json')

        other_release = make_plugin(scratch / 'other-release')
        (other_release / 'libwebrtc_version.ini').write_text(
            '[libwebrtc]\nbinary_version = libwebrtc.m0.0.0\n')
        case('refuses_another_release_of_the_plugin', *verify(archive('release'), other_release),
             'the release')

        other_headers = make_plugin(scratch / 'other-headers')
        (other_headers / 'libwebrtc' / 'include' / 'base' / 'refcount.h').write_text('struct C;\n')
        case('refuses_other_headers', *verify(archive('headers'), other_headers), 'the headers')

        renamed_header = make_plugin(scratch / 'renamed-header')
        include = renamed_header / 'libwebrtc' / 'include'
        (include / 'rtc_types.h').rename(include / 'rtc_kinds.h')
        case('refuses_a_renamed_header', *verify(archive('renamed'), renamed_header), 'the headers')

        other_tool = scratch / 'tool'
        shutil.copytree(TOOL_DIR, other_tool, ignore=shutil.ignore_patterns('test', '__pycache__'))
        patch = sorted((other_tool / 'patches').glob('*.patch'))[-1]
        patch.write_text(patch.read_text() + '\n')
        case('refuses_what_other_patches_built', *verify(archive('patched'), plugin, tool=other_tool),
             'the sources and patches')

        swapped = archive('swapped')
        compile_library(swapped / 'lib' / 'libwebrtc.so', [*build.EXPORTS, 'another'])
        case('refuses_a_library_put_in_place', *verify(swapped, plugin), "the library's SHA-256")

        missing = archive('missing', exports=build.EXPORTS[1:])
        case('refuses_a_library_without_an_export', *verify(missing, plugin),
             f'does not export {build.EXPORTS[0]}')

        # What the download of flutter_webrtc is, under a manifest written for it.
        official = archive('official', exports=['unrelated'])
        case('refuses_a_library_without_any_export', *verify(official, plugin),
             *(f'does not export {name}' for name in build.EXPORTS))

        dumpbin = make_dumpbin(scratch / 'dumpbin')

        def windows(name, plugin=plugin, exports=WINDOWS_IMPORTS, archive_os='windows'):
            return verify(make_archive(scratch / name, plugin, exports=exports, target=archive_os),
                          plugin, target='windows', dumpbin=dumpbin)

        case('takes_a_windows_library_with_what_the_plugin_imports', *windows('win'))
        crlf = make_plugin(scratch / 'crlf-headers')
        for header in (crlf / 'libwebrtc' / 'include').rglob('*.h'):
            header.write_bytes(header.read_bytes().replace(b'\n', b'\r\n'))
        case('takes_headers_with_crlf_line_ends', *verify(
            make_archive(scratch / 'win-crlf', plugin, exports=WINDOWS_IMPORTS, target='windows'),
            crlf, target='windows', dumpbin=dumpbin))
        case('takes_headers_it_was_built_with_crlf_line_ends', *verify(
            make_archive(scratch / 'win-crlf-built', crlf, exports=WINDOWS_IMPORTS,
                         target='windows'),
            plugin, target='windows', dumpbin=dumpbin))
        case('takes_a_windows_library_that_exports_more', *windows(
            'win-more', exports=[*WINDOWS_IMPORTS, '?Other@libwebrtc@@YAXXZ']))
        case('refuses_a_windows_library_without_an_import', *windows(
            'win-missing', exports=WINDOWS_IMPORTS[1:]),
            f'does not export {WINDOWS_IMPORTS[0]}, which flutter_webrtc imports')
        case('refuses_a_linux_archive_for_windows',
             *windows('win-linux', exports=build.EXPORTS, archive_os='linux'),
             'the OS', 'no ')
        empty = make_plugin(scratch / 'empty-import-library', imports=[])
        case('refuses_a_plugin_without_imports', *windows('win-empty', plugin=empty),
             'found no function')
        case('refuses_a_windows_archive_for_linux', *verify(
            make_archive(scratch / 'linux-win', plugin, exports=WINDOWS_IMPORTS, target='windows'),
            plugin), 'the OS', 'no ')

    if failures:
        sys.exit(f'{len(failures)} failed: {", ".join(failures)}')
    print('all passed')


if __name__ == '__main__':
    main()
