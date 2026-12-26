#!/bin/bash
# 离线演练。使用已构建 App 的副本，保留真实签名检查，不调用真实 git 和 gh。
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lanremote-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{scripts,macos/.build,bin} "$work/Library/Application Support/LanRemote"
cp scripts/release-lanremote.sh "$work/scripts/"
cp "$HOME/Library/Application Support/LanRemote/signing-identity" "$work/Library/Application Support/LanRemote/"
ditto macos/.build/LanRemote.app "$work/macos/.build/LanRemote.app"
cd "$work"
export HOME="$work" PATH="$work/bin:/usr/bin:/bin"
printf '离线测试 "版本"\n\n第二行。\n' > 'notes file.md'
printf '弹窗 "短说明"\n' > 'notes file.short.txt'
cat > bin/git <<'SH'
#!/bin/bash
case "$*" in
    '--no-optional-locks status --porcelain --untracked-files=normal') if [[ $scenario == dirty ]]; then printf ' M file\n'; fi ;;
    'rev-parse --verify HEAD') printf '%s\n' "$commit" ;;
    'rev-parse --verify refs/remotes/origin/main') if [[ $scenario == behind ]]; then printf 'old\n'; else printf '%s\n' "$commit"; fi ;;
    'remote get-url origin') printf 'https://github.com/ifccod/cc-remote.git\n' ;;
    'ls-remote --refs origin refs/heads/main refs/tags/lanremote-v9.8.7')
        printf '%s\trefs/heads/main\n' "$commit"
        if [[ $scenario == tagged ]]; then printf 'other\trefs/tags/lanremote-v9.8.7\n'; fi ;;
    *) exit 90 ;;
esac
SH
cat > bin/gh <<'SH'
#!/bin/bash
set -eu
[[ $1 == release && $3 == lanremote-v9.8.7 && $5 == github.com/ifccod/cc-remote ]]
printf '%s\n' "$2" >> "$HOME/calls"
case "$2" in
    create)
        [[ $6 == --target && $7 == "$commit" && $8 == --draft && $9 == --title && ${10} == 'CC 远程 9.8.7' ]]
        [[ ${11} == --notes-file && ${13} == CCRemote-9.8.7-arm64.zip && ${14} == CCRemote-9.8.7-arm64.tar.xz && ${15} == SHA256SUMS && ${16} == latest.json && $# == 16 ]]
        cmp "${12}" "$HOME/notes file.md"
        shift 12
        shasum -a 256 "$@" > "$HOME/assets" ;;
    view)
        python3 -I - <<'PY'
import json, os, pathlib
assets = []
for line in (pathlib.Path.home() / 'assets').read_text().splitlines():
    sha, name = line.split()
    assets.append(dict(name=name, size=os.stat(name).st_size, digest='sha256:' + sha, state='uploaded'))
if os.environ['scenario'] == 'missing': assets.pop()
if os.environ['scenario'] == 'digest': assets[0]['digest'] = 'sha256:' + '0' * 64
print(json.dumps(dict(isDraft=True, isPrerelease=False, targetCommitish=os.environ['commit'], assets=assets)))
PY
        ;;
    edit) [[ $6 == --draft=false && $7 == --latest ]] ;;
    *) exit 91 ;;
esac
SH
# 独立构建可能尚未同步版本，只模拟版本读取，签名、bundle ID、压缩和摘要均实测。
cat > bin/plutil <<'SH'
#!/bin/bash
if [[ $2 == CFBundleShortVersionString ]]; then
    if [[ $scenario == mismatch && $6 == */check/* ]]; then printf '9.8.6\n'; else printf '9.8.7\n'; fi
else
    exec /usr/bin/plutil "$@"
fi
SH
chmod +x bin/*
export commit=1234567890123456789012345678901234567890 scenario=local
run() { scripts/release-lanremote.sh --notes-file 'notes file.md' "$@"; }
reject() {
    local reason=$1
    shift
    if run "$@" > log 2>&1; then printf '未拦截 %s\n' "$scenario" >&2; exit 1; fi
    grep -Fq "$reason" log || { cat log >&2; exit 1; }
}
run
[[ ! -e calls ]]
(
    cd .build/lanremote-9.8.7
    shasum -a 256 -c SHA256SUMS
    python3 -I - <<'PY'
import hashlib, json, pathlib, zipfile
p = pathlib.Path
m = json.loads(p('latest.json').read_text())
assert m['version'] == '9.8.7' and m['notes'] == p('../../notes file.short.txt').read_text().strip()
name = 'CCRemote-9.8.7-arm64.zip'
xz = 'CCRemote-9.8.7-arm64.tar.xz'
assert {f.name for f in p('.').iterdir()} == {name, xz, 'SHA256SUMS', 'latest.json'}
digest = hashlib.sha256(p(name).read_bytes()).hexdigest()
xz_digest = hashlib.sha256(p(xz).read_bytes()).hexdigest()
assert p('SHA256SUMS').read_text().split() == [digest, name, xz_digest, xz]
assert m['platforms'] == {'macos-arm64': dict(
    url='https://github.com/ifccod/cc-remote/releases/download/lanremote-v9.8.7/' + name,
    urls=['https://github.com/ifccod/tailremote/releases/download/lanremote-v9.8.7/' + name],
    sha256=digest, xzSha256=xz_digest,
    xzUrl='https://github.com/ifccod/cc-remote/releases/download/lanremote-v9.8.7/' + xz)}
with zipfile.ZipFile(name) as z:
    assert {f.split('/')[0] for f in z.namelist()} == {'CC远程.app'}
    assert 'CC远程.app/Contents/MacOS/LanRemote' in z.namelist()
    assert not any('Contents/Frameworks' in f for f in z.namelist())
PY
    mkdir zip-contents xz-contents
    ditto -x -k CCRemote-9.8.7-arm64.zip zip-contents
    /usr/bin/tar -xJf CCRemote-9.8.7-arm64.tar.xz -C xz-contents
    diff -qr zip-contents xz-contents
)
mkdir extras
printf deb > extras/tailremote_9.8.7-ubuntu24.04_amd64.deb
printf exe > extras/CCRemote-9.8.7-windows-x64-setup.exe
run --extras extras
(
    cd .build/lanremote-9.8.7
    shasum -a 256 -c SHA256SUMS
    python3 -I - <<'PY'
import hashlib, json, pathlib
m = json.loads(pathlib.Path('latest.json').read_text())['platforms']
assert set(m) == {'macos-arm64', 'windows-x64-setup', 'linux-ubuntu24.04-x86_64'}
deb = m['linux-ubuntu24.04-x86_64']
assert deb['urls'] == ['https://github.com/ifccod/cc-remote/releases/download/lanremote-v9.8.7/tailremote_9.8.7-ubuntu24.04_amd64.deb']
assert deb['sha256'] == hashlib.sha256(b'deb').hexdigest()
assert m['windows-x64-setup']['sha256'] == hashlib.sha256(b'exe').hexdigest()
PY
)
printf old > extras/tailremote_9.8.6-ubuntu24.04_amd64.deb
reject '不认识的安装包' --extras extras
mv 'notes file.short.txt' good.txt
reject '缺少更新弹窗的短说明'
: > 'notes file.short.txt'; reject '短说明不能为空'
printf '字%.0s' {1..201} > 'notes file.short.txt'; reject '短说明有 201 字'
printf '字\n%.0s' {1..13} > 'notes file.short.txt'; reject '13 行'
printf '**粗体**' > 'notes file.short.txt'; reject '不能用 Markdown 粗体'
mv good.txt 'notes file.short.txt'
scenario=mismatch; reject '版本为 9.8.6' --publish
scenario=dirty; reject '工作树不干净' --publish
scenario=behind; reject 'HEAD 与 origin/main 不一致' --publish
scenario=tagged; reject '标签 lanremote-v9.8.7 已存在' --publish
[[ ! -e calls ]]
scenario=missing
reject '草稿资产列表不匹配' --publish
[[ $(<calls) == $'create\nview' ]]
scenario=digest
reject '摘要不匹配' --publish
[[ $(<calls) == $'create\nview\ncreate\nview' ]]
scenario=complete
run --publish
[[ $(<calls) == $'create\nview\ncreate\nview\ncreate\nview\nedit' ]]
scenario=pin
printf '%040d\n' 0 > 'Library/Application Support/LanRemote/signing-identity'
reject '签名不完整或与固定指纹不匹配'
printf '离线演练通过，未调用真实 Git 或 GitHub。\n'
