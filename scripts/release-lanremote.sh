#!/bin/bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() { printf '用法：%s [--publish] [--extras <目录>] [--notes-file] <发布说明文件>\n默认仅在本地打包。--extras 目录里放同版本的 Windows、Linux 安装包，一并发布。\n更新弹窗用同名的 .short.txt 短说明，最多 200 字纯文本。\n' "$0"; }
publish=false
notes=
extras=
while (( $# )); do
    case "$1" in
        --publish) publish=true ;;
        --extras) shift; [[ $# -gt 0 && -d "$1" ]] || fail '找不到 --extras 目录'; extras=$(cd "$1" && pwd) ;;
        --notes-file) shift; [[ $# -gt 0 && -z "$notes" ]] || fail '请指定一份发布说明文件'; notes=$1 ;;
        -h|--help) usage; exit 0 ;;
        -*) fail "未知参数 $1" ;;
        *) [[ -z "$notes" ]] || fail '只能指定一份发布说明文件'; notes=$1 ;;
    esac
    shift
done
[[ -f "$notes" && -s "$notes" ]] || { usage >&2; exit 1; }
[[ "$notes" == /* ]] || notes="$PWD/$notes"
# 旧版更新弹窗不能滚动，说明太长会把“更新”按钮挤出屏幕，所以不能拿完整说明顶替。
short="${notes%.*}.short.txt"
[[ -f "$short" ]] || fail "缺少更新弹窗的短说明 $short"
python3 -I - "$short" <<'PY' || exit 1
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding='utf-8').strip()
if not text:
    sys.exit('短说明不能为空')
if len(text) > 200 or len(text.splitlines()) > 12:
    sys.exit(f'短说明有 {len(text)} 字、{len(text.splitlines())} 行，最多 200 字、12 行')
if '**' in text:
    sys.exit('短说明不能用 Markdown 粗体')
PY
cd "$(dirname "$0")/.."

repo=ifccod/cc-remote
host=macos/.build/LanRemote.app
pinfile="$HOME/Library/Application Support/LanRemote/signing-identity"
[[ -f "$pinfile" ]] || fail "缺少固定签名指纹 $pinfile"
pin=$(<"$pinfile")
[[ "$pin" =~ ^[0-9A-Fa-f]{40}$ ]] || fail '固定签名指纹格式错误'
plist() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist"; }
version=$(plist "$host" CFBundleShortVersionString)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "版本格式错误 $version"
tag="lanremote-v$version"
out=".build/lanremote-$version"
zip="CCRemote-$version-arm64.zip"
xz_name="CCRemote-$version-arm64.tar.xz"
assets=("$zip" "$xz_name" SHA256SUMS latest.json)
# 清单里的平台名和对应的安装包，与各端更新程序一致。
packages=("windows-x64 CCRemote-$version-windows-x64.zip"
    "windows-x64-setup CCRemote-$version-windows-x64-setup.exe"
    "linux-arch-x86_64 tailremote-$version-1-x86_64.pkg.tar.zst"
    "linux-ubuntu24.04-x86_64 tailremote_$version-ubuntu24.04_amd64.deb"
    "linux-ubuntu26.04-x86_64 tailremote_$version-ubuntu26.04_amd64.deb")

verify_app() {
    local app=$1 id=com.ifccod.lanremote actual exe
    actual=$(plist "$app" CFBundleShortVersionString)
    [[ "$actual" == "$version" ]] || fail "$app 版本为 ${actual}，应为 $version"
    [[ $(plist "$app" CFBundleIdentifier) == "$id" ]] || fail "$app 的 bundle ID 应为 $id"
    exe=$(plist "$app" CFBundleExecutable)
    [[ "$exe" == LanRemote ]] || fail "$app 可执行文件名应为 LanRemote"
    lipo "$app/Contents/MacOS/$exe" -verify_arch arm64 || fail "$app 不支持 arm64"
    codesign --verify --deep --strict -R="identifier \"$id\" and certificate leaf = H\"$pin\"" "$app" ||
        fail "$app 签名不完整或与固定指纹不匹配"
    [[ ! -e "$app/Contents/Frameworks" ]] || fail "$app 不应内嵌框架，请用 --unified-tailrtc 构建"
    actual=$(otool -L "$app/Contents/MacOS/$exe")
    [[ "$actual" != *WebRTC.framework* ]] || fail "$app 仍链接 WebRTC.framework"
}
verify_app "$host"

mkdir -p .build
work=$(mktemp -d "$PWD/.build/.lanremote.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cp "$notes" "$work/notes.md"
cp "$short" "$work/short.txt"
: > "$work/packages"
if [[ -n "$extras" ]]; then
    for file in "$extras"/*; do
        found=
        for entry in "${packages[@]}"; do
            if [[ "${entry#* }" == "${file##*/}" ]]; then found=$entry; fi
        done
        [[ -n "$found" ]] || fail "不认识的安装包 ${file##*/}，版本应为 $version"
        cp "$file" "$work/"
        printf '%s\n' "$found" >> "$work/packages"
        assets+=("${file##*/}")
    done
fi
ditto "$host" "$work/CC远程.app"
# 显式标记 ZIP 路径使用 UTF-8，避免非 macOS 解压工具误读中文名称。
/usr/bin/tar --format zip --options zip:hdrcharset=UTF-8,zip:compression-level=9 --no-mac-metadata -cf "$work/$zip" -C "$work" 'CC远程.app'
# 旧客户端仍只识别标准 ZIP。重压后再解包核验签名和中文目录名。
if command -v advzip >/dev/null; then advzip -z -4 -i 5 "$work/$zip"; fi
ditto -x -k "$work/$zip" "$work/check"
verify_app "$work/check/CC远程.app"
(
    cd "$work"
    # ARM64 指令过滤需要 XZ 5.4 以上，缺少时用系统 tar 的标准 XZ 编码。
    if command -v xz >/dev/null && xz --arm64 --lzma2 -c </dev/null >/dev/null 2>&1; then
        /usr/bin/tar --no-mac-metadata -cf - 'CC远程.app' | xz -T1 --arm64 --lzma2=preset=9e,dict=16MiB -c > "$xz_name"
    else
        /usr/bin/tar --no-mac-metadata -cJf "$xz_name" 'CC远程.app'
    fi
    mkdir check-xz
    /usr/bin/tar -xJf "$xz_name" -C check-xz
    verify_app 'check-xz/CC远程.app'
    shasum -a 256 "$zip" "$xz_name" > SHA256SUMS
    while read -r _ file; do shasum -a 256 "$file"; done < packages >> SHA256SUMS
    python3 -I - "$version" "https://github.com/$repo/releases/download/$tag" <<'PY'
import json, sys
from pathlib import Path
version, base = sys.argv[1:]
notes = Path('short.txt').read_text(encoding='utf-8').strip()
(digest, name), (xz_digest, xz_name), *extras = [line.split() for line in Path('SHA256SUMS').read_text().splitlines()]
url = f'{base}/{name}'
# 2.4.0 优先读取改名前的地址，GitHub 会重定向到新仓库。
legacy = url.replace('/ifccod/cc-remote/', '/ifccod/tailremote/')
platforms = {'macos-arm64': {'url': url, 'urls': [legacy], 'sha256': digest,
                            'xzUrl': f'{base}/{xz_name}', 'xzSha256': xz_digest}}
for line, (sha, file) in zip(Path('packages').read_text().splitlines(), extras):
    platforms[line.split()[0]] = {'version': version, 'url': f'{base}/{file}', 'urls': [f'{base}/{file}'], 'sha256': sha}
manifest = {'version': version, 'notes': notes, 'platforms': platforms}
Path('latest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
PY
)
mkdir -p "$out"
for file in "${assets[@]}"; do mv -f "$work/$file" "$out/$file"; done
printf '已打包至 %s/%s\n' "$PWD" "$out"
$publish || exit 0

# 只读核对本地跟踪分支与远端实际引用。已有标签会使 GitHub 忽略 --target。
changes=$(git --no-optional-locks status --porcelain --untracked-files=normal)
[[ -z "$changes" ]] || fail '工作树不干净，已停止发布'
head=$(git rev-parse --verify HEAD)
[[ $(git rev-parse --verify refs/remotes/origin/main) == "$head" ]] || fail 'HEAD 与 origin/main 不一致'
origin=$(git remote get-url origin)
case "${origin%.git}" in
    "https://github.com/$repo"|"git@github.com:$repo"|"ssh://git@github.com/$repo") ;;
    *) fail "origin 未指向 github.com/$repo" ;;
esac
refs=$(git ls-remote --refs origin refs/heads/main "refs/tags/$tag")
[[ "$refs" == "$head"$'\trefs/heads/main' ]] || fail "远端 main 与 HEAD 不一致或标签 $tag 已存在"

# 仅在全部资产均上传并核对后公开。中断时保留草稿供检查。
(
    cd "$out"
    gh release create "$tag" --repo "github.com/$repo" --target "$head" --draft \
        --title "CC 远程 $version" --notes-file "$work/notes.md" "${assets[@]}"
    gh release view "$tag" --repo "github.com/$repo" --json isDraft,isPrerelease,targetCommitish,assets |
        python3 -I -c '
import hashlib, json, sys
from pathlib import Path
release = json.load(sys.stdin)
if not release["isDraft"] or release["isPrerelease"] or release["targetCommitish"] != sys.argv[1]:
    sys.exit("草稿状态或目标提交不匹配，未公开")
files = {name: Path(name) for name in sys.argv[2:]}
if sorted(a["name"] for a in release["assets"]) != sorted(files):
    sys.exit("草稿资产列表不匹配，未公开")
for asset in release["assets"]:
    path = files[asset["name"]]
    if asset["state"].lower() != "uploaded" or asset["size"] != path.stat().st_size:
        sys.exit(f"{path} 未完整上传，未公开")
    if asset.get("digest") and asset["digest"] != "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest():
        sys.exit(f"{path} 摘要不匹配，未公开")
' "$head" "${assets[@]}"
    gh release edit "$tag" --repo "github.com/$repo" --draft=false --latest
)
