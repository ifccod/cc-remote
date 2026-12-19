# 主机和控制端共用本机的证书指纹。正式发布仍可显式指定 Developer ID。
pin="$HOME/Library/Application Support/LanRemote/signing-identity"
if [[ -z "${SIGN_IDENTITY:-}" && -e "$pin" ]]; then
    SIGN_IDENTITY=$(<"$pin")
    if [[ ! "$SIGN_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]] ||
       ! security find-identity -p codesigning | awk -v id="$SIGN_IDENTITY" 'toupper($2) == toupper(id) {found=1} END {exit !found}'; then
        printf '找不到已固定的 LanRemote 签名身份，请检查钥匙串和 %s。\n' "$pin" >&2
        exit 1
    fi
fi
