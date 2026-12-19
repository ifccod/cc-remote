#!/usr/bin/env python3
"""CC 远程安装包体积检查：只读 ZIP 目录，不解压。"""
import argparse
import math
import os
import sys
import zipfile

MIB = 1024 * 1024
CATEGORIES = ("WebRTC", "主程序", "网页", "其他")


def category(name):
    if "/WebRTC.framework/" in name:
        return "WebRTC"
    if "/Contents/MacOS/" in name:
        return "主程序"
    if "/Contents/Resources/Web/" in name:
        return "网页"
    return "其他"


def measure(path):
    stats = {c: [0, 0, 0] for c in CATEGORIES}  # 压缩, 解压, 文件数
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            s = stats[category(info.filename)]
            s[0] += info.compress_size
            s[1] += info.file_size
            s[2] += 1
    total = os.path.getsize(path)
    # ponytail: 本地头、中央目录、扩展字段等全部归入元数据 = 文件总长 - 各条目压缩数据之和
    stats["ZIP 元数据"] = [total - sum(s[0] for s in stats.values()), 0, 0]
    return total, stats


def main():
    p = argparse.ArgumentParser(description="CC 远程 ZIP 体积检查")
    p.add_argument("zip")
    p.add_argument("--max-mib", type=float, help="超过该值时返回非零（默认只观察 10 MiB 目标）")
    a = p.parse_args()

    if a.max_mib is not None and (not math.isfinite(a.max_mib) or a.max_mib <= 0):
        p.error('大小上限必须是正数')
    try:
        total, stats = measure(a.zip)
    except (OSError, zipfile.BadZipFile) as error:
        p.error(str(error))
    raw = sum(s[1] for s in stats.values())
    if not raw:
        p.error('安装包为空')
    print(f"安装包：{a.zip}")
    print(f"{'分类':<10}{'文件数':>6}{'压缩(MiB)':>12}{'解压(MiB)':>12}{'压缩率':>9}{'占包体':>9}")
    for name, (c, u, n) in stats.items():
        ratio = f"{c / u:.1%}" if u else "-"
        print(f"{name:<10}{n:>6}{c / MIB:>12.3f}{u / MIB:>12.3f}{ratio:>9}{c / total:>9.1%}")
    print(f"{'合计':<10}{sum(s[2] for s in stats.values()):>6}{total / MIB:>12.3f}{raw / MIB:>12.3f}"
          f"{total / raw:>9.1%}{1:>9.1%}")
    print(f"字节：ZIP {total}，解压 {raw}")

    limit = a.max_mib if a.max_mib is not None else 10
    over = total > limit * MIB
    state = "超限" if over else "达标"
    print(f"{'上限' if a.max_mib is not None else '观察目标'} {limit:g} MiB：{state}"
          f"（{'超出' if over else '余量'} {abs(total - limit * MIB) / MIB:.3f} MiB）")
    return 1 if over and a.max_mib is not None else 0


if __name__ == "__main__":
    sys.exit(main())
