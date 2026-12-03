#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source ./identity.sh

LOGIN_KEYCHAIN="$(login_keychain)"
existing="$(matching_identities)"
if [[ "$existing" == *$'\n'* ]]; then
    echo "登录钥匙串中有多个「$SIGNING_IDENTITY」，请先确认要保留哪个身份。" >&2
    exit 1
fi
valid="$(matching_identities -v)"
if [[ -n "$valid" ]]; then
    printf '已存在有效签名身份，继续使用 %s (%s)。\n' "$SIGNING_IDENTITY" "$valid"
    exit 0
fi

umask 077
tmp="$(mktemp -d "${TMPDIR:-/tmp}/muse-signing.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
if [[ -z "$existing" ]]; then
    if security find-certificate -c "$SIGNING_IDENTITY" "$LOGIN_KEYCHAIN" >/dev/null 2>&1; then
        echo "已找到同名证书，但没有可配对的签名身份。请在钥匙串访问中确认私钥，避免更换证书后丢失签名连续性。" >&2
        exit 1
    fi
    cat > "$tmp/openssl.cnf" <<EOF
[req]
distinguished_name = subject
x509_extensions = signing
prompt = no
[subject]
CN = $SIGNING_IDENTITY
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
EOF
    /usr/bin/openssl req -new -newkey rsa:3072 -nodes -x509 -sha256 -days 3650 \
        -config "$tmp/openssl.cnf" -keyout "$tmp/private.pem" -out "$tmp/cert.pem"
    /usr/bin/openssl rand -hex 32 > "$tmp/passphrase"
    /usr/bin/openssl pkcs12 -export -name "$SIGNING_IDENTITY" -inkey "$tmp/private.pem" -in "$tmp/cert.pem" \
        -passout "file:$tmp/passphrase" -out "$tmp/signing.p12"
    printf '正在将 %s 导入登录钥匙串。如出现钥匙串确认框，请在本机确认。\n' "$SIGNING_IDENTITY"
    if ! security import "$tmp/signing.p12" -f pkcs12 -k "$LOGIN_KEYCHAIN" \
         -P "$(cat "$tmp/passphrase")" -T /usr/bin/codesign; then
        echo '签名身份导入未完成。确认登录钥匙串已解锁后重新运行此脚本。' >&2
        exit 1
    fi
else
    security find-certificate -c "$SIGNING_IDENTITY" -p "$LOGIN_KEYCHAIN" > "$tmp/cert.pem"
    cert_hash="$(/usr/bin/openssl x509 -in "$tmp/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)"
    if [[ "$cert_hash" != "$existing" ]]; then
        echo '同名证书与现有私钥身份无法唯一对应，未更改证书信任。' >&2
        exit 1
    fi
fi

if [[ -z "$(matching_identities -v)" ]]; then
    echo '正在为该证书设置当前用户的代码签名信任。如出现系统确认框，请在本机确认。'
    if ! security add-trusted-cert -r trustRoot -p codeSign -k "$LOGIN_KEYCHAIN" "$tmp/cert.pem"; then
        echo '代码签名信任尚未生效。请确认系统钥匙串提示，再重新运行此脚本。' >&2
        exit 1
    fi
fi
identity="$(find_signing_identity)"
printf '登录钥匙串签名身份已验证：%s (%s)。\n' "$SIGNING_IDENTITY" "$identity"
