#!/usr/bin/env python3
"""Publish a verified macOS release directory without replacing an existing one."""

import ctypes
import os
import sys


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: publish-release.py STAGED_DIRECTORY FINAL_DIRECTORY", file=sys.stderr)
        return 2
    source, destination = map(os.path.abspath, sys.argv[1:])
    if os.path.dirname(source) != os.path.dirname(destination):
        print("release staging and destination must share a parent", file=sys.stderr)
        return 2
    if not os.path.isdir(source) or os.path.islink(source):
        print("release staging directory is missing or unsafe", file=sys.stderr)
        return 2
    libc = ctypes.CDLL(None, use_errno=True)
    rename_exclusive = libc.renamex_np
    rename_exclusive.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename_exclusive.restype = ctypes.c_int
    # RENAME_EXCL from the macOS SDK's sys/stdio.h. Unsupported volumes fail closed.
    if rename_exclusive(os.fsencode(source), os.fsencode(destination), 0x00000004) != 0:
        error = ctypes.get_errno()
        print(f"release publish failed: {os.strerror(error)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
