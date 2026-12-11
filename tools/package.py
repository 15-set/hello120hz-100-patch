#!/usr/bin/env python3
"""最小 deb 打包器（不依赖 dpkg-deb / fakeroot，Windows/macOS/Linux 均可运行）。

用法：
    python3 tools/package.py --dylib build/0aaa100hz.dylib \
        --out dist/com.king.hz100_1.0.0_iphoneos-arm.deb

产物结构：
    /Library/MobileSubstrate/DynamicLibraries/0aaa100hz.dylib
    /Library/MobileSubstrate/DynamicLibraries/0aaa100hz.plist   (来自 layout/)
    DEBIAN/{control,postinst,postrm}
"""

import argparse
import gzip
import io
import os
import re
import shutil
import sys
import tarfile
import tempfile

DYLIB_DEST = "Library/MobileSubstrate/DynamicLibraries"


def gz(data):
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", compresslevel=9, mtime=0) as g:
        g.write(data)
    return buf.getvalue()


def tar_bytes(entries):
    """entries: [(arcname, srcpath, mode, is_dir)]"""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for arc, src, mode, is_dir in entries:
            ti = tarfile.TarInfo(arc)
            ti.mtime = 0
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            if is_dir:
                ti.type = tarfile.DIRTYPE
                ti.mode = 0o755
                tf.addfile(ti)
            else:
                ti.type = tarfile.REGTYPE
                ti.mode = mode
                ti.size = os.path.getsize(src)
                with open(src, "rb") as fh:
                    tf.addfile(ti, fh)
    return buf.getvalue()


def walk_entries(root):
    root = os.path.abspath(root)
    out = []
    for cur, dirs, files in os.walk(root):
        dirs.sort()
        files.sort()
        rel = os.path.relpath(cur, root)
        if rel != ".":
            out.append(("./" + rel.replace(os.sep, "/"),
                        cur, 0o755, True))
        for f in files:
            p = os.path.join(cur, f)
            arc = "./" + os.path.relpath(p, root).replace(os.sep, "/")
            mode = 0o755 if (f.endswith(".dylib") or f == "Bottom-xPrefs") else 0o644
            out.append((arc, p, mode, False))
    return out


def ar_write(out, name, data):
    # 成员名不加结尾 '/'（BSD ar 会把它当文件名导致解包失败），用空格补齐
    header = "{:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n".format(
        name, "0", "0", "0", "100644", str(len(data)))
    if len(header) != 60:
        raise RuntimeError("ar header size %d" % len(header))
    out.write(header.encode("ascii"))
    out.write(data)
    if len(data) % 2:
        out.write(b"\n")


def make_deb(layout, debian, dylib, out_path, version, dylib_name):
    if not os.path.isfile(dylib):
        sys.exit("找不到 dylib: %s" % dylib)

    stage = tempfile.mkdtemp(prefix="hz100-deb-")
    try:
        payload = os.path.join(stage, "payload")
        shutil.copytree(layout, payload)

        dest_dir = os.path.join(payload, DYLIB_DEST)
        os.makedirs(dest_dir, exist_ok=True)
        dest = os.path.join(dest_dir, dylib_name)
        shutil.copy2(dylib, dest)
        os.chmod(dest, 0o755)

        plist = os.path.join(dest_dir, os.path.splitext(dylib_name)[0] + ".plist")
        if not os.path.isfile(plist):
            sys.exit("layout 里缺少过滤器 plist: %s" % plist)

        bundle_bin = os.path.join("build", "Bottom-xPrefs")
        if os.path.isfile(bundle_bin):
            bdir = os.path.join(payload, "Library/PreferenceBundles/Bottom-xPrefs.bundle")
            os.makedirs(bdir, exist_ok=True)
            bdst = os.path.join(bdir, "Bottom-xPrefs")
            shutil.copy2(bundle_bin, bdst)
            os.chmod(bdst, 0o755)

        data_entries = walk_entries(payload)

        ctrl_dir = os.path.join(stage, "control")
        os.makedirs(ctrl_dir)
        with open(os.path.join(debian, "control"), "r", encoding="utf-8") as fh:
            control = fh.read()
        control = control.replace("__VERSION__", version)
        control = re.sub(r"(?m)^Version:.*$", "Version: " + version, control)
        ctrl_path = os.path.join(ctrl_dir, "control")
        with open(ctrl_path, "w", encoding="utf-8") as fh:
            fh.write(control)

        ctrl_entries = [("./control", ctrl_path, 0o644, False)]
        for script in ("preinst", "postinst", "prerm", "postrm"):
            p = os.path.join(debian, script)
            if os.path.isfile(p):
                ctrl_entries.append(("./" + script, p, 0o755, False))

        data_gz = gz(tar_bytes(data_entries))
        ctrl_gz = gz(tar_bytes(ctrl_entries))

        os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
        with open(out_path, "wb") as out:
            out.write(b"!<arch>\n")
            ar_write(out, "debian-binary", b"2.0\n")
            ar_write(out, "control.tar.gz", ctrl_gz)
            ar_write(out, "data.tar.gz", data_gz)

        print("已生成 %s (%d 字节)" % (out_path, os.path.getsize(out_path)))
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--layout", default="layout")
    ap.add_argument("--debian", default="debian")
    ap.add_argument("--dylib", required=True)
    ap.add_argument("--dylib-name", default="0aaa100hz.dylib")
    ap.add_argument("--version", default="1.0.0")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    make_deb(a.layout, a.debian, a.dylib, a.out, a.version, a.dylib_name)


if __name__ == "__main__":
    main()
