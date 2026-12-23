#!/bin/bash
# Persist only the certificate fingerprint. The private key stays in Keychain.
set -euo pipefail
config="$HOME/Library/Application Support/dev.leo.touchlab"
pin="$config/apple-development.sha1"

fail() { printf '%s\n' "$*" >&2; exit 1; }
development_ids() {
    /usr/bin/security find-identity -v -p codesigning |
        /usr/bin/awk '/"Apple Development: / && length($2)==40 { print toupper($2) }' |
        LC_ALL=C /usr/bin/sort -u
}

if [[ "${1:-}" == --configure ]]; then
    [[ $# -le 2 ]] || fail '用法  bash mac/signing.sh --configure [证书指纹]'
    available="$(development_ids)"
    [[ -n "$available" ]] || fail '未找到有效的 Apple Development 签名身份。请核对证书、配套私钥和中间证书。'
    chosen="$(printf '%s' "${2:-$available}" | tr '[:lower:]' '[:upper:]')"
    [[ "$chosen" =~ ^[A-F0-9]{40}$ ]] || fail '请从 security find-identity -v -p codesigning 选择一个 Apple Development 证书的完整指纹。'
    grep -Fxq "$chosen" <<<"$available" || fail '指定的开发证书不可用，已保留原设置。'
    umask 077
    mkdir -p "$config"
    tmp="$(mktemp "$config/.apple-development.XXXXXXXX")"
    printf '%s\n' "$chosen" > "$tmp"
    mv -f "$tmp" "$pin"
    printf '已为当前用户固定 Apple Development 证书（指纹前八位 %s）。\n' "${chosen:0:8}"
    exit 0
fi

[[ $# == 0 ]] || fail '用法  bash mac/signing.sh [--configure [证书指纹]]'
if [[ -e "$pin" || -L "$pin" ]]; then
    [[ -f "$pin" && ! -L "$pin" && -r "$pin" ]] || fail '无法读取触界签名配置，停止构建。'
    chosen="$(cat "$pin")"
    [[ "$chosen" =~ ^[A-F0-9]{40}$ ]] || fail '触界签名指纹格式异常，停止构建。'
    [[ -z "${TOUCHLAB_SIGN_IDENTITY:-}" || "$TOUCHLAB_SIGN_IDENTITY" == "$chosen" ]] ||
        fail '环境变量与固定证书冲突。请取消 TOUCHLAB_SIGN_IDENTITY，或重新选择开发证书。'
    available="$(development_ids)"
    grep -Fxq "$chosen" <<<"$available" || fail '固定的开发证书已失效或钥匙串不可用，已停止构建。请在证书续期后重新运行 bash mac/signing.sh --configure。'
    printf '%s\n' "$chosen"
else
    # Preserve the original build workflow on unconfigured development Macs.
    printf '%s\n' "${TOUCHLAB_SIGN_IDENTITY:--}"
fi
