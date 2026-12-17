#!/usr/bin/env python3
"""Inject a dylib into an IPA and add LC_LOAD_DYLIB to the main executable.

Designed for TrollStore / ad-hoc re-signing workflows: it only appends one
LC_LOAD_DYLIB load command and keeps the existing code signature and
entitlements blobs intact for the installer to re-sign.
"""
import argparse, os, plistlib, shutil, struct, sys, tempfile, zipfile

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_CODE_SIGNATURE = 0x1D
LC_BUILD_VERSION = 0x32
LC_DYLD_CHAINED_FIXUPS = 0x80000034


def align(v, a):
    return (v + a - 1) & ~(a - 1)


class MachOEditor:
    def __init__(self, path):
        self.path = path
        with open(path, 'rb') as f:
            self.data = bytearray(f.read())
        (self.magic, self.cputype, self.cpusub, self.filetype,
         self.ncmds, self.sizeofcmds, self.flags, self.reserved) = \
            struct.unpack_from('<IiiIIIII', self.data, 0)
        if self.magic != MH_MAGIC_64:
            raise SystemExit('not a 64-bit Mach-O')

    def commands(self):
        out, off = [], 32
        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack_from('<II', self.data, off)
            out.append((off, cmd, cmdsize))
            off += cmdsize
        return out

    def first_section_offset(self):
        best = None
        for off, cmd, cmdsize in self.commands():
            if cmd != LC_SEGMENT_64:
                continue
            nsects, = struct.unpack_from('<I', self.data, off + 64)
            s_off = off + 72
            for _ in range(nsects):
                _, _, _, size, offset = struct.unpack_from('<16s16sQQI', self.data, s_off)
                if offset and size and (best is None or offset < best):
                    best = offset
                s_off += 80
        return best

    def patch_ios3_premium(self):
        """Force Conflux iOS 3.x premium state to Ultra.

        Two version-specific patches for the 3.0.0 binary:
        1. The local MMKV premium-type getter returns 2 immediately.
        2. The ResolvedPremium atom updater is rewritten to store type=2
           and lifetime=1, winning over any server entitlement snapshot.
        Both sites are located by unique byte signatures.
        """
        local_sig = bytes.fromhex('f44fbea9fd7b01a9fd430091e8fe01d0')
        resolve_sig = bytes.fromhex('79030039081b80b9a08319b81c0000127c6b2838')
        local_off = self.data.find(local_sig)
        resolve_off = self.data.find(resolve_sig)
        if local_off < 0 or resolve_off < 0:
            return None

        # mov w0, #2; ret
        self.data[local_off:local_off + 8] = bytes.fromhex('40008052c0035fd6')

        # Reorder the block at the resolved-premium store:
        #   mov w25,#2; strb w25,[x27]; ldrsw x8,[x24,#0x18]; mov w28,#1
        # (the displaced lifetime spill is replaced by moving 1 at its use).
        new_words = [0x52800059, 0x39000379, 0xB9801B08, 0x5280003C]
        for i, word in enumerate(new_words):
            struct.pack_into('<I', self.data, resolve_off + i * 4, word)
        lifetime_use = resolve_off + 0x1DC
        struct.pack_into('<I', self.data, lifetime_use, 0x52800028)  # mov w8,#1
        return local_off, resolve_off, lifetime_use

    def patch_tvos_premium_getter(self):
        """Force the tvOS 2.2.0 PremiumType getter to return 2 (Ultra).

        The function at file offset 0xafa50 reads MMKV key "c" from the
        giwppioca store and maps 1->Pro, 2->Ultra. Replacing its entry with
        `mov w0, #2; ret` makes every premium-state lookup return Ultra.
        The signature is checked first so other builds are left untouched.
        """
        sig = bytes.fromhex('f44fbea9fd7b01a9fd430091e8a301f0')
        off = self.data.find(sig)
        if off < 0:
            return None
        self.data[off:off + 8] = bytes.fromhex('40008052c0035fd6')
        return off

    def build_platform(self):
        for off, cmd, cmdsize in self.commands():
            if cmd == LC_BUILD_VERSION:
                platform, minos, sdk, ntools = struct.unpack_from('<IIII', self.data, off + 8)
                return platform, minos, sdk
        return None

    def has_dylib(self, name):
        for off, cmd, cmdsize in self.commands():
            if cmd != LC_LOAD_DYLIB:
                continue
            nameoff, = struct.unpack_from('<I', self.data, off + 8)
            s = bytes(self.data[off + nameoff:off + cmdsize]).split(b'\0')[0].decode('utf-8', 'replace')
            if os.path.basename(s) == os.path.basename(name):
                return True
        return False

    def add_load_dylib(self, dylib_path):
        blob = dylib_path.encode('utf-8') + b'\0'
        cmdsize = align(24 + len(blob), 8)
        cmd_blob = bytearray(cmdsize)
        struct.pack_into('<IIIIII', cmd_blob, 0, LC_LOAD_DYLIB, cmdsize, 24, 2, 0x10000, 0x10000)
        cmd_blob[24:24 + len(blob)] = blob
        end = 32 + self.sizeofcmds
        first = self.first_section_offset() or end
        if first - end < cmdsize:
            raise SystemExit(f'not enough header slack: {first - end} < {cmdsize}')
        self.data[end:end + cmdsize] = cmd_blob
        self.ncmds += 1
        self.sizeofcmds += cmdsize
        struct.pack_into('<II', self.data, 16, self.ncmds, self.sizeofcmds)


    def backport_ios16(self):
        """Lower deployment target and weaken iOS 17-only dependencies.

        Returns a list of human-readable changes. This is a launchability
        shim: missing symbols become null instead of aborting in dyld, so the
        app can start on iOS 16. Code paths that actually call an unavailable
        API still need a runtime fallback.
        """
        changes = []
        commands = self.commands()
        for off, cmd, cmdsize in commands:
            if cmd == LC_BUILD_VERSION:
                minos, = struct.unpack_from('<I', self.data, off + 12)
                if minos > 0x100000:
                    struct.pack_into('<I', self.data, off + 12, 0x100000)
                    changes.append(f'LC_BUILD_VERSION minos {minos:#x} -> 0x100000')
            elif cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
                nameoff, = struct.unpack_from('<I', self.data, off + 8)
                name = bytes(self.data[off + nameoff:off + cmdsize]).split(b'\x00')[0].decode('utf-8', 'replace')
                weak_required = (
                    'Symbols.framework' in name or
                    'libswiftObservation' in name or
                    'libswiftSynchronization' in name or
                    '_StoreKit_SwiftUI' in name
                )
                if weak_required and cmd == LC_LOAD_DYLIB:
                    struct.pack_into('<I', self.data, off, LC_LOAD_WEAK_DYLIB)
                    changes.append(f'weak-link {name}')
        # Mark every chained import weak. Existing symbols still resolve
        # normally; only genuinely missing symbols become null.
        fixups = next(((off, cmdsize) for off, cmd, cmdsize in commands
                       if cmd == LC_DYLD_CHAINED_FIXUPS), None)
        if fixups:
            off, _ = fixups
            dataoff, datasize = struct.unpack_from('<II', self.data, off + 8)
            version, starts_off, imports_off, symbols_off, count, imp_fmt, sym_fmt =                 struct.unpack_from('<IIIIIII', self.data, dataoff)
            if imp_fmt == 1:
                base = dataoff + imports_off
                weak_count = 0
                for i in range(count):
                    pos = base + i * 4
                    raw, = struct.unpack_from('<I', self.data, pos)
                    if not (raw & (1 << 8)):
                        struct.pack_into('<I', self.data, pos, raw | (1 << 8))
                        weak_count += 1
                changes.append(f'chained imports marked weak: {weak_count}/{count}')
        return changes

    def save(self):
        with open(self.path, 'wb') as f:
            f.write(self.data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--ipa', required=True)
    ap.add_argument('--dylib', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--backport-ios16', action='store_true',
                    help='lower minos to 16.0 and weaken iOS 17-only imports')
    ap.add_argument('--tvos', action='store_true',
                    help='validate tvOS platform for both app and injected dylib')
    ap.add_argument('--extra-dylib', action='append', default=[],
                    help='additional dylib to inject (repeatable); must match --tvos platform')
    ap.add_argument('--force-tvos-ultra', action='store_true',
                    help='patch Conflux tvOS 2.2.0 PremiumType getter to always return Ultra')
    ap.add_argument('--force-ios3-ultra', action='store_true',
                    help='patch Conflux iOS 3.0.0 premium getter and ResolvedPremium updater to Ultra')
    args = ap.parse_args()

    work = tempfile.mkdtemp(prefix='conflux_inject_')
    with zipfile.ZipFile(args.ipa) as z:
        z.extractall(work)
    payload = os.path.join(work, 'Payload')
    app_dir = next(os.path.join(payload, n) for n in os.listdir(payload) if n.endswith('.app'))
    with open(os.path.join(app_dir, 'Info.plist'), 'rb') as f:
        info = plistlib.load(f)
    exe = os.path.join(app_dir, info['CFBundleExecutable'])

    if args.backport_ios16 and args.tvos:
        raise SystemExit('--backport-ios16 is only for the iOS build')
    if args.force_tvos_ultra and args.force_ios3_ultra:
        raise SystemExit('use only one of --force-tvos-ultra / --force-ios3-ultra')
    if args.force_ios3_ultra:
        platforms = info.get('CFBundleSupportedPlatforms', [])
        version = str(info.get('CFBundleShortVersionString', ''))
        if 'iPhoneOS' not in platforms or not version.startswith('3.'):
            raise SystemExit(f'--force-ios3-ultra expects an iOS 3.x IPA, got {platforms} {version}')
    if args.tvos:
        platforms = info.get('CFBundleSupportedPlatforms', [])
        if 'AppleTVOS' not in platforms:
            raise SystemExit(f'input IPA is not tvOS: {platforms}')
        dylib_ed = MachOEditor(args.dylib)
        bp = dylib_ed.build_platform()
        if not bp or bp[0] != 3:
            raise SystemExit(
                'dylib LC_BUILD_VERSION is not tvOS (platform 3); '
                'run patch_platform.py --platform tvos first')
        print(f'[+] tvOS platform verified: app={platforms}, '
              f'dylib platform={bp[0]} minos={bp[1]:#x} sdk={bp[2]:#x}')
        for extra in args.extra_dylib:
            extra_bp = MachOEditor(extra).build_platform()
            if not extra_bp or extra_bp[0] != 3:
                raise SystemExit(f'extra dylib is not tvOS: {extra}')
            print(f'[+] extra tvOS dylib verified: {os.path.basename(extra)}')

    if args.backport_ios16:
        info['MinimumOSVersion'] = '16.0'
        with open(os.path.join(app_dir, 'Info.plist'), 'wb') as f:
            plistlib.dump(info, f, sort_keys=False)
        print('[+] Info.plist MinimumOSVersion -> 16.0')

    fw = os.path.join(app_dir, 'Frameworks')
    os.makedirs(fw, exist_ok=True)

    ed = MachOEditor(exe)
    if args.force_tvos_ultra:
        if not args.tvos:
            raise SystemExit('--force-tvos-ultra requires --tvos')
        patched_at = ed.patch_tvos_premium_getter()
        if patched_at is None:
            raise SystemExit('tvOS 2.2.0 PremiumType getter signature not found')
        print(f'[+] forced PremiumType getter (mov w0,#2; ret) at file offset {patched_at:#x}')
    if args.force_ios3_ultra:
        patched = ed.patch_ios3_premium()
        if patched is None:
            raise SystemExit('iOS 3.0.0 premium patch signatures not found')
        print('[+] forced iOS 3.x premium getter at {:#x}, resolved updater at {:#x}, lifetime use at {:#x}'.format(*patched))
    if args.backport_ios16:
        for change in ed.backport_ios16():
            print('[+] ' + change)

    for dylib in [args.dylib] + list(args.extra_dylib):
        dylib_name = os.path.basename(dylib)
        shutil.copy2(dylib, os.path.join(fw, dylib_name))
        os.chmod(os.path.join(fw, dylib_name), 0o755)
        lc_path = f'@executable_path/Frameworks/{dylib_name}'
        if not ed.has_dylib(dylib_name):
            ed.add_load_dylib(lc_path)
        print(f'[+] injected {dylib_name} -> {lc_path}')
    if args.extra_dylib:
        print(f'[+] injected extras: {", ".join(os.path.basename(x) for x in args.extra_dylib)}')
    ed.save()

    if os.path.exists(args.out):
        os.remove(args.out)
    with zipfile.ZipFile(args.out, 'w', zipfile.ZIP_DEFLATED) as z:
        for root, dirs, files in os.walk(work):
            for fn in files:
                full = os.path.join(root, fn)
                rel = os.path.relpath(full, work).replace(os.sep, '/')
                zi = zipfile.ZipInfo(rel)
                zi.external_attr = (os.stat(full).st_mode & 0xFFFF) << 16
                zi.compress_type = zipfile.ZIP_DEFLATED
                with open(full, 'rb') as f:
                    z.writestr(zi, f.read())
    print(f'[OK] {args.out} ({os.path.getsize(args.out)/1024/1024:.1f} MB)')
    shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    main()
