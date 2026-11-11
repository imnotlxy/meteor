#!/usr/bin/env python3
"""Checks the notices patch 0006 lets a desktop capture post to the signaling
thread: notifications_test.cc against the header the patch adds.

    tool/libwebrtc/test/notifications.py

Needs clang++, for its ThreadSanitizer, and no built libwebrtc. Exits with 77,
and says what is missing, where it cannot run.
"""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
PATCH = next((HERE.parent / 'patches').glob('0006-*.patch'))
HEADER = 'libwebrtc/src/desktop_capture_notifications.h'
SKIPPED = 77

# RTC_CHECK throws here, so that the test can tell it failed.
CHECKS = '''#pragma once
#include <stdexcept>
struct CheckFailed : std::runtime_error {
  using std::runtime_error::runtime_error;
};
#define RTC_CHECK(condition) \\
  do { if (!(condition)) throw CheckFailed(#condition); } while (0)
'''


def added_file(patch, name):
    """The text of the file `name` that `patch` creates."""
    lines = patch.read_text().splitlines()
    start = lines.index(f'+++ b/{name}')
    text = []
    for line in lines[start + 2:]:
        if not line.startswith('+'):
            break
        text.append(line[1:])
    return '\n'.join(text) + '\n'


def main():
    compiler = shutil.which('clang++')
    if not compiler:
        print('SKIPPED: clang++ is not installed')
        sys.exit(SKIPPED)
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        (scratch / 'src').mkdir()
        (scratch / 'src' / 'desktop_capture_notifications.h').write_text(added_file(PATCH, HEADER))
        (scratch / 'rtc_base').mkdir()
        (scratch / 'rtc_base' / 'checks.h').write_text(CHECKS)
        test = scratch / 'notifications_test'
        subprocess.run([compiler, '-std=c++17', '-Wall', '-Werror', '-pthread', '-fsanitize=thread',
                        '-include', 'rtc_base/checks.h', '-I', scratch,
                        HERE / 'notifications_test.cc', '-o', test], check=True)
        sys.exit(subprocess.run([test]).returncode)


if __name__ == '__main__':
    main()
