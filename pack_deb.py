#!/usr/bin/env python3
"""把已组装好的目录打包成 rootless deb，不依赖 dpkg-deb。

用法: python3 pack_deb.py <stage_dir> <output.deb>
"""
import io
import os
import sys
import tarfile


def make_targz(root):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT, compresslevel=9) as tf:
        paths = []
        for dirpath, dirnames, filenames in os.walk(root):
            for name in dirnames:
                paths.append(os.path.join(dirpath, name))
            for name in filenames:
                paths.append(os.path.join(dirpath, name))
        paths.sort()
        for path in paths:
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            arcname = "./" + rel
            info = tf.gettarinfo(path, arcname=arcname)
            if info.isfile():
                with open(path, "rb") as f:
                    tf.addfile(info, f)
            else:
                tf.addfile(info)
    return buf.getvalue()


def ar_member(name, data):
    header = (name.ljust(16) + "0".ljust(12) + "0".ljust(6) + "0".ljust(6)
              + "100644".ljust(8) + str(len(data)).ljust(10) + "`\n")
    if len(header) != 60:
        raise RuntimeError("bad ar header length: %d" % len(header))
    out = header.encode("ascii") + data
    if len(data) % 2:
        out += b"\n"
    return out


def main():
    if len(sys.argv) != 3:
        print("usage: pack_deb.py <stage_dir> <output.deb>", file=sys.stderr)
        return 1
    stage, output = sys.argv[1], sys.argv[2]

    control_dir = os.path.join(stage, "DEBIAN")
    data_root_bak = os.path.join(stage, "__control_root__")
    if os.path.exists(data_root_bak):
        raise RuntimeError("unexpected dir: " + data_root_bak)

    # control.tar.gz 只包含 DEBIAN 下的文件，路径去掉 DEBIAN/ 前缀
    control_stage = data_root_bak
    os.makedirs(control_stage, exist_ok=True)
    for name in os.listdir(control_dir):
        src = os.path.join(control_dir, name)
        dst = os.path.join(control_stage, name)
        if os.path.isdir(src):
            continue
        with open(src, "rb") as f:
            data = f.read()
        with open(dst, "wb") as f:
            f.write(data)

    control_tar = make_targz(control_stage)

    # data.tar.gz 包含除 DEBIAN 之外的所有内容
    data_stage = os.path.join(stage, "__data_root__")
    if os.path.exists(data_stage):
        raise RuntimeError("unexpected dir: " + data_stage)
    os.makedirs(data_stage, exist_ok=True)
    for name in os.listdir(stage):
        if name in ("DEBIAN", "__control_root__", "__data_root__"):
            continue
        src = os.path.join(stage, name)
        dst = os.path.join(data_stage, name)
        if os.path.isdir(src):
            import shutil
            shutil.copytree(src, dst, symlinks=True)
        else:
            import shutil
            shutil.copy2(src, dst, follow_symlinks=False)

    data_tar = make_targz(data_stage)

    with open(output, "wb") as f:
        f.write(b"!<arch>\n")
        f.write(ar_member("debian-binary", b"2.0\n"))
        f.write(ar_member("control.tar.gz", control_tar))
        f.write(ar_member("data.tar.gz", data_tar))

    import shutil
    shutil.rmtree(control_stage, ignore_errors=True)
    shutil.rmtree(data_stage, ignore_errors=True)

    print("DEB: %s (%d bytes)" % (output, os.path.getsize(output)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
