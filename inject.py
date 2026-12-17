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
LC_CODE_SIGNATURE = 0x1D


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

    def save(self):
        with open(self.path, 'wb') as f:
            f.write(self.data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--ipa', required=True)
    ap.add_argument('--dylib', required=True)
    ap.add_argument('--out', required=True)
    args = ap.parse_args()

    work = tempfile.mkdtemp(prefix='conflux_inject_')
    with zipfile.ZipFile(args.ipa) as z:
        z.extractall(work)
    payload = os.path.join(work, 'Payload')
    app_dir = next(os.path.join(payload, n) for n in os.listdir(payload) if n.endswith('.app'))
    with open(os.path.join(app_dir, 'Info.plist'), 'rb') as f:
        info = plistlib.load(f)
    exe = os.path.join(app_dir, info['CFBundleExecutable'])

    fw = os.path.join(app_dir, 'Frameworks')
    os.makedirs(fw, exist_ok=True)
    dylib_name = os.path.basename(args.dylib)
    shutil.copy2(args.dylib, os.path.join(fw, dylib_name))
    os.chmod(os.path.join(fw, dylib_name), 0o755)

    ed = MachOEditor(exe)
    lc_path = f'@executable_path/Frameworks/{dylib_name}'
    if not ed.has_dylib(dylib_name):
        ed.add_load_dylib(lc_path)
        ed.save()
    print(f'[+] injected {dylib_name} -> {lc_path}')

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
