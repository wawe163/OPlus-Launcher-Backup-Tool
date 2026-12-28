# -*- coding: utf-8 -*-
"""
weiwei牛 手机助手 · 归档重打包工具（不落盘解压，避免 Windows 文件名编码问题）

手机 tar 里的中文/emoji 文件名在 Windows 上解压会被按 ANSI 代码页错误转码（乱码甚至解压失败），
所以备份与恢复都不在电脑上解包，而是用本脚本对 tar 流直接换壳：

  tozst <in.tar> <out.tar.zst> [--pkg <包名>] [--exclude-cache]
      手机端普通 tar（未压缩） -> tar.zst；保留原始 UTF-8 文件名与属主/权限/时间。
      --exclude-cache: 再剔除 <包名>/cache、<包名>/code_cache 整棵目录与 *.clog
  togz  <in.tar.zst> <out.tar.gz>
      tar.zst -> tar.gz，供 adb push 到手机后用手机端 tar 解包（任意文件名原样保留）

说明：会顺带跳过 macOS 垃圾（__MACOSX、._*）。
"""
import sys
import os
import gzip
import json
import tarfile

try:
    import zstandard
except Exception:  # pragma: no cover
    zstandard = None


def is_junk(name):
    parts = name.split('/')
    if '__MACOSX' in parts:
        return True
    if parts and parts[-1].startswith('._'):
        return True
    return False


def is_cache(name, pkg):
    if name.endswith('.clog'):
        return True
    parts = [p for p in name.split('/') if p != '']
    if not parts:
        return False
    # 去掉顶层包名（归档成员为 <pkg>/...）
    if pkg and parts[0] == pkg:
        parts = parts[1:]
    elif parts[0] == pkg:
        parts = parts[1:]
    return len(parts) >= 1 and parts[0] in ('cache', 'code_cache')


def copy_members(src, out, exclude_cache=False, pkg=''):
    kept = 0
    skipped = 0
    for m in src:
        if is_junk(m.name):
            skipped += 1
            continue
        if exclude_cache and is_cache(m.name, pkg):
            skipped += 1
            continue
        f = None
        if m.isreg():
            try:
                f = src.extractfile(m)
            except Exception:
                f = None
        out.addfile(m, f)
        kept += 1
    return kept, skipped


def to_zst(src_path, dst_path, pkg='', exclude_cache=False):
    if zstandard is None:
        raise SystemExit('缺少 zstandard 模块')
    cctx = zstandard.ZstdCompressor(level=10, threads=-1)
    with open(dst_path, 'wb') as fh, cctx.stream_writer(fh, closefd=False) as zw:
        with tarfile.open(fileobj=zw, mode='w|', format=tarfile.PAX_FORMAT,
                          encoding='utf-8', errors='surrogateescape') as out:
            with tarfile.open(src_path, mode='r:', encoding='utf-8', errors='surrogateescape') as src:
                kept, skipped = copy_members(src, out, exclude_cache=exclude_cache, pkg=pkg)
    return {'kept': kept, 'skipped': skipped, 'out': dst_path, 'size': os.path.getsize(dst_path)}


def to_gz(src_path, dst_path):
    if zstandard is None:
        raise SystemExit('缺少 zstandard 模块')
    dctx = zstandard.ZstdDecompressor()
    with open(src_path, 'rb') as raw, dctx.stream_reader(raw) as zr:
        with open(dst_path, 'wb') as fh, gzip.GzipFile(fileobj=fh, mode='wb', compresslevel=6, mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode='w|', format=tarfile.PAX_FORMAT,
                              encoding='utf-8', errors='surrogateescape') as out:
                with tarfile.open(fileobj=zr, mode='r|', encoding='utf-8', errors='surrogateescape') as src:
                    kept, skipped = copy_members(src, out)
    return {'kept': kept, 'skipped': skipped, 'out': dst_path, 'size': os.path.getsize(dst_path)}


def main(argv):
    if len(argv) < 4:
        print(json.dumps({'err': 'usage: repack_tar.py tozst <in.tar> <out.tar.zst> [--pkg P] [--exclude-cache] | togz <in.tar.zst> <out.tar.gz>'}))
        return 2
    cmd = argv[1]
    src_path, dst_path = argv[2], argv[3]
    try:
        if cmd == 'tozst':
            pkg = ''
            ex = False
            i = 4
            while i < len(argv):
                if argv[i] == '--pkg' and i + 1 < len(argv):
                    pkg = argv[i + 1]; i += 2
                elif argv[i] == '--exclude-cache':
                    ex = True; i += 1
                else:
                    i += 1
            res = to_zst(src_path, dst_path, pkg=pkg, exclude_cache=ex)
        elif cmd == 'togz':
            res = to_gz(src_path, dst_path)
        else:
            print(json.dumps({'err': 'unknown cmd ' + cmd}))
            return 2
        print(json.dumps(res, ensure_ascii=False))
        return 0
    except Exception as e:
        print(json.dumps({'err': type(e).__name__ + ': ' + str(e)}, ensure_ascii=False))
        return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))