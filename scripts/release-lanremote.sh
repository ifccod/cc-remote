#!/bin/bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() { printf '用法：%s [--publish] [--notes-file] <发布说明文件>\n默认仅在本地打包。\n' "$0"; }
publish=false
notes=
while (( $# )); do
    case "$1" in
        --publish) publish=true ;;
        --notes-file) shift; [[ $# -gt 0 && -z "$notes" ]] || fail '请指定一份发布说明文件'; notes=$1 ;;
        -h|--help) usage; exit 0 ;;
        -*) fail "未知参数 $1" ;;
        *) [[ -z "$notes" ]] || fail '只能指定一份发布说明文件'; notes=$1 ;;
    esac
    shift
done
[[ -f "$notes" && -s "$notes" ]] || { usage >&2; exit 1; }
[[ "$notes" == /* ]] || notes="$PWD/$notes"
cd "$(dirname "$0")/.."

repo=ifccod/cc-remote
host=macos/.build/LanRemote.app
viewer='viewer-macos/.build/LanRemote Viewer.app'
pinfile="$HOME/Library/Application Support/LanRemote/signing-identity"
[[ -f "$pinfile" ]] || fail "缺少固定签名指纹 $pinfile"
pin=$(<"$pinfile")
[[ "$pin" =~ ^[0-9A-Fa-f]{40}$ ]] || fail '固定签名指纹格式错误'
plist() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist"; }
version=$(plist "$host" CFBundleShortVersionString)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "版本格式错误 $version"
tag="lanremote-v$version"
out=".build/lanremote-$version"
assets=("CCRemote-$version-arm64.zip" "LanRemote-Viewer-$version-arm64.zip" SHA256SUMS latest.json)

verify_app() {
    local app=$1 id=$2 actual exe
    actual=$(plist "$app" CFBundleShortVersionString)
    [[ "$actual" == "$version" ]] || fail "$app 版本为 ${actual}，应为 $version"
    [[ $(plist "$app" CFBundleIdentifier) == "$id" ]] || fail "$app 的 bundle ID 应为 $id"
    exe=$(plist "$app" CFBundleExecutable)
    [[ "$exe" == "$3" ]] || fail "$app 可执行文件名应为 $3"
    lipo "$app/Contents/MacOS/$exe" -verify_arch arm64 || fail "$app 不支持 arm64"
    codesign --verify --deep --strict -R="identifier \"$id\" and certificate leaf = H\"$pin\"" "$app" ||
        fail "$app 签名不完整或与固定指纹不匹配"
    [[ -f "$app/Contents/Frameworks/WebRTC.framework/WebRTC" ]] || fail "$app 缺少内嵌 WebRTC.framework"
    [[ $(lipo -archs "$app/Contents/Frameworks/WebRTC.framework/WebRTC") == arm64 ]] ||
        fail "$app 内嵌 WebRTC 不是单架构 arm64"
}
verify_app "$host" com.ifccod.lanremote LanRemote
verify_app "$viewer" com.ifccod.lanremote.viewer LanRemoteViewer

mkdir -p .build
work=$(mktemp -d "$PWD/.build/.lanremote.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cp "$notes" "$work/notes.md"
ditto "$host" "$work/CC远程.app"
pack() {
    # 显式标记 ZIP 路径使用 UTF-8，避免非 macOS 解压工具误读中文名称。
    /usr/bin/tar --format zip --options zip:hdrcharset=UTF-8 --no-mac-metadata -cf "$work/$2" -C "${1%/*}" "${1##*/}"
    ditto -x -k "$work/$2" "$work/check"
    verify_app "$work/check/${1##*/}" "$3" "$4"
}
pack "$work/CC远程.app" "${assets[0]}" com.ifccod.lanremote LanRemote
pack "$viewer" "${assets[1]}" com.ifccod.lanremote.viewer LanRemoteViewer
(
    cd "$work"
    shasum -a 256 "${assets[0]}" "${assets[1]}" > SHA256SUMS
    python3 -I - "$version" "https://github.com/$repo/releases/download/$tag" <<'PY'
import json, sys
from pathlib import Path
version, base = sys.argv[1:]
notes = Path('notes.md').read_text(encoding='utf-8').strip()
if not notes:
    sys.exit('发布说明不能为空')
platforms = {}
for key, line in zip(('macos-arm64', 'viewer-macos-arm64'), Path('SHA256SUMS').read_text().splitlines()):
    digest, name = line.split()
    url = f'{base}/{name}'
    # 2.4.0 会优先读取 urls 并严格匹配改名前的地址，GitHub 将其重定向到新仓库。
    legacy = url.replace('/ifccod/cc-remote/', '/ifccod/tailremote/')
    platforms[key] = {'url': url, 'urls': [legacy], 'sha256': digest}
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

# 仅在四个资产均上传并核对后公开。中断时保留草稿供检查。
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
