#!/usr/bin/env python3
"""Retarget a 64-bit Mach-O dylib to another Apple platform.

The Objective-C code in ConfluxProUnlock only uses Foundation, so the iOS-built
dylib can be retargeted to tvOS by rewriting LC_BUILD_VERSION. The dylib must
still be re-signed together with the app after injection.
"""
import argparse
import os
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_BUILD_VERSION = 0x32
LC_VERSION_MIN_IPHONEOS = 0x25
LC_VERSION_MIN_TVOS = 0x2F

PLATFORMS = {
    'ios': 2,
    'macos': 1,
    'tvos': 3,
    'watchos': 4,
    'bridgeos': 5,
    'maccatalyst': 6,
    'iossimulator': 7,
    'tvossimulator': 8,
    'watchossimulator': 9,
    'driverkit': 10,
}


def version_word(text):
    parts = [int(x) for x in text.split('.')]
    while len(parts) < 3:
        parts.append(0)
    major, minor, patch = parts[:3]
    return (major << 16) | (minor << 8) | patch


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--input', required=True)
    ap.add_argument('--output', required=True)
    ap.add_argument('--platform', choices=sorted(k for k in PLATFORMS if k != 'macos'), required=True)
    ap.add_argument('--minos', default='16.0')
    ap.add_argument('--sdk', default=None)
    args = ap.parse_args()

    with open(args.input, 'rb') as f:
        data = bytearray(f.read())
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = \
        struct.unpack_from('<IiiIIIII', data, 0)
    if magic != MH_MAGIC_64:
        raise SystemExit('not a 64-bit Mach-O file')
    if filetype != 6:
        raise SystemExit(f'expected MH_DYLIB (6), got filetype {filetype}')

    platform = PLATFORMS[args.platform]
    minos = version_word(args.minos)
    sdk = version_word(args.sdk or args.minos)
    changed = False
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd == LC_BUILD_VERSION:
            old_platform, old_minos, old_sdk, ntools = struct.unpack_from('<IIII', data, off + 8)
            struct.pack_into('<IIII', data, off + 8, platform, minos, sdk, ntools)
            print(f'[+] LC_BUILD_VERSION platform {old_platform} -> {platform}, '
                  f'minos {old_minos:#x} -> {minos:#x}, sdk {old_sdk:#x} -> {sdk:#x}')
            changed = True
        elif cmd == LC_VERSION_MIN_IPHONEOS and args.platform == 'tvos':
            # Convert a legacy version-min command to LC_BUILD_VERSION.
            if cmdsize < 16:
                raise SystemExit('malformed LC_VERSION_MIN_IPHONEOS')
            ntools = 0
            struct.pack_into('<IIIIII', data, off, LC_BUILD_VERSION, 24, platform, minos, sdk, ntools)
            print('[+] converted LC_VERSION_MIN_IPHONEOS to LC_BUILD_VERSION(tvOS)')
            changed = True
        off += cmdsize

    if not changed:
        raise SystemExit('no retargetable LC_BUILD_VERSION / LC_VERSION_MIN_IPHONEOS command found')

    out = os.path.abspath(args.output)
    if out != os.path.abspath(args.input):
        os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, 'wb') as f:
        f.write(data)
    os.chmod(out, 0o755)
    print(f'[OK] {out}')


if __name__ == '__main__':
    main()
