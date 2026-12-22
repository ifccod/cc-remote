#!/bin/bash
# 用法：keychain-handoff.sh <测试程序>
# 在独立 HOME、临时钥匙串和临时证书下走真实更新流程，不碰登录钥匙串和已安装的应用。
set -euo pipefail
program=$1
work=$(cd "$(mktemp -d /tmp/cc-keychain-test.XXXXXXXX)" && pwd -P)
real_home=$HOME
real_list=$(security list-keychains -d user)
clean_stage() { # 只删测试程序记下的那一个暂存目录
    local stage
    stage=$(cat "$work/stage" 2>/dev/null) || return 0
    case "$(basename "$stage")" in TailRemote-Update-*) rm -rf "$stage" ;; esac
    rm -f "$work/stage"
}
cleanup() {
    pkill -9 -f "$work/" 2>/dev/null || true
    clean_stage
    rm -rf "$work"
}
trap cleanup EXIT
export HOME="$work/home" TAILREMOTE_SETTINGS_PATH="$work/settings.json"
# 钥匙串必须放在 Library/Keychains 下，系统才会按应用版本限制读取，否则复现不出问题。
mkdir -p "$HOME/Library/Keychains" "$HOME/Library/Preferences" "$work/apps" "$work/payloads"
keychain="$HOME/Library/Keychains/test.keychain-db"
{
    printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=CC Handoff Test\n'
    printf '[ext]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\nbasicConstraints=critical,CA:false\n'
} > "$work/cert.cnf"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 2 -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -passout pass:test -out "$work/cert.p12"
security create-keychain -p test "$keychain"
security list-keychains -d user -s "$keychain"
security default-keychain -d user -s "$keychain"
security set-keychain-settings "$keychain"
security unlock-keychain -p test "$keychain"
security import "$work/cert.p12" -k "$keychain" -P test -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k test "$keychain" >/dev/null

# make <目录> <版本> [额外的 Info.plist 键]：版本号不同，cdhash 就不同。
make() {
    local app="$work/$1/CC远程.app"
    mkdir -p "$app/Contents/MacOS"
    cp "$program" "$app/Contents/MacOS/LanRemote"
    local plist="$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.ifccod.lanremote' -c 'Add :CFBundlePackageType string APPL' \
        -c 'Add :CFBundleExecutable string LanRemote' -c "Add :CFBundleShortVersionString string $2" "$plist" >/dev/null
    if [[ -n "${3:-}" ]]; then /usr/libexec/PlistBuddy -c "Add :$3 bool true" "$plist"; fi
    codesign --force --timestamp=none --sign 'CC Handoff Test' "$app" 2>/dev/null
    ditto -c -k --keepParent "$app" "$work/$1.zip"
}
make v1 1.0.0; make v2 2.0.0; make v3 3.0.0; make hang 2.0.0 TestHang
installed="$work/apps/CC远程.app"
exe="$installed/Contents/MacOS/LanRemote"
new="$work/v2/CC远程.app/Contents/MacOS/LanRemote"

fresh() { # 恢复到旧版已安装、密钥由旧版写入
    security delete-generic-password -s com.ifccod.lanremote.pairing "$keychain" >/dev/null 2>&1 || true
    while security delete-generic-password -s com.ifccod.lanremote.viewer-pairing "$keychain" >/dev/null 2>&1; do :; done
    rm -rf "$installed"
    ditto "$work/v1/CC远程.app" "$installed"
    "$exe" seed
    "$exe" read
}
version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$installed/Contents/Info.plist"; }
wait_version() {
    for _ in $(seq 100); do
        if [[ "$(version 2>/dev/null)" == "$1" ]] && [[ ! -e "$(cat "$work/stage")" ]]; then return; fi
        sleep 0.1
    done
    echo "  失败：没有替换成 $1"; exit 1
}
expect() { # expect <退出码> <命令…>
    local want=$1 got=0; shift
    "$@" || got=$?
    if [[ $got != "$want" ]]; then echo "  失败：退出码 $got，应为 $want：${*##*/}"; exit 1; fi
}

echo "0. 对照：不交接时新版读不到旧版的密钥"
fresh
expect 1 "$new" read

echo "1. 连续两次更新，每次新版都能直接读取"
"$exe" install success "$work/v2.zip" 2.0.0
wait_version 2.0.0; expect 0 "$exe" read
"$exe" install success "$work/v3.zip" 3.0.0
wait_version 3.0.0; expect 0 "$exe" read

echo "2. 伪造父进程"
fresh
"$exe" payloads "$work/payloads"
got=0; "$new" --adopt-pairing < "$work/payloads/good" || got=$?
[[ $got == 10 ]] || { echo "  失败：脚本直接调用，退出码 $got"; exit 1; }
cp "$program" "$work/attacker"; codesign --force --sign - "$work/attacker" 2>/dev/null
expect 10 "$work/attacker" raw "$new" "$work/payloads/good"
expect 10 "$work/attacker" disguise "$new" "$work/payloads/good" "$exe"
expect 0 "$exe" read

echo "3. 坏数据"
for name in garbage large empty service account fingerprint key device duplicate; do
    expect 11 "$exe" raw "$new" "$work/payloads/$name"
done
expect 12 "$exe" raw "$new" "$work/payloads/missing"
expect 0 "$exe" read
[[ $("$exe" count) == 3 ]] || { echo "  失败：新建了条目"; exit 1; }
expect 0 "$exe" raw "$new" "$work/payloads/good"
expect 0 "$new" read

echo "4. 暂存的新版被替换"
fresh
printf '#include <stdio.h>\nint main(void) { fclose(fopen("%s/ran", "w")); return 0; }\n' "$work" > "$work/evil.c"
clang "$work/evil.c" -o "$work/evil"
"$exe" install replaced "$work/v2.zip" 2.0.0 "$work/evil"
wait_version 2.0.0
[[ ! -e "$work/ran" ]] || { echo "  失败：替换进来的程序运行了"; exit 1; }
expect 0 "$work/v1/CC远程.app/Contents/MacOS/LanRemote" read

echo "5. 新版卡死，超时后照常更新"
fresh
"$exe" install timeout "$work/hang.zip" 2.0.0
wait_version 2.0.0
if pgrep -f -- "$work/.*--adopt-pairing" >/dev/null; then echo "  失败：卡死的新版没有结束"; exit 1; fi
expect 0 "$work/v1/CC远程.app/Contents/MacOS/LanRemote" read

echo "6. 替换脚本启动失败，写回后旧版仍可读"
fresh
"$exe" install launch-failure "$work/v2.zip" 2.0.0
[[ $(version) == 1.0.0 ]]; expect 0 "$exe" read; expect 1 "$new" read

echo "7. 交接完成但应用没有退出，写回后旧版仍可读"
fresh
"$exe" install interrupted "$work/v2.zip" 2.0.0 &
wait $!
pkill -9 -f "tailremote-updater.*$work/" 2>/dev/null || true
clean_stage
expect 0 "$work/v1/CC远程.app/Contents/MacOS/LanRemote" read

echo "8. 混有损坏的旧记录，其余照常交接"
fresh
"$exe" seed-broken
"$exe" install success "$work/v2.zip" 2.0.0
wait_version 2.0.0; expect 0 "$exe" read
[[ $("$exe" count) == 4 ]] || { echo "  失败：条目数量变了"; exit 1; }

[[ "$(HOME=$real_home security list-keychains -d user)" == "$real_list" ]] || { echo "失败：真实钥匙串列表变了"; exit 1; }
echo "密钥交接测试通过"
