SIGNING_IDENTITY='Muse Clicker Local Signing'
SIGNING_BUNDLE_ID='local.david.museclicker'

login_keychain() {
    local keychain
    keychain="$(security login-keychain -d user 2>/dev/null)" || keychain=''
    keychain="$(printf '%s\n' "$keychain" | sed -n 's/^[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p')"
    if [[ -z "$keychain" ]]; then
        keychain="$(security list-keychains -d user |
            sed -nE 's/^[[:space:]]*"(.*\/login\.keychain(-db)?)"[[:space:]]*$/\1/p')" || return 1
    fi
    if [[ -z "$keychain" || ! -f "$keychain" ]]; then
        echo '找不到当前用户的登录钥匙串。请在已登录的 Mac 用户会话下运行。' >&2
        return 1
    fi
    printf '%s\n' "$keychain"
}

matching_identities() {
    security find-identity "$@" -p codesigning "$LOGIN_KEYCHAIN" |
        awk -v name="$SIGNING_IDENTITY" '$1 ~ /^[0-9]+\)$/ {
            split($0, parts, "\"")
            if (parts[2] == name && length($2) == 40 && $2 ~ /^[0-9a-fA-F]+$/) print $2
        }' | sort -u
}

find_signing_identity() {
    local found
    found="$(matching_identities -v)" || return 1
    if [[ -z "$found" || "$found" == *$'\n'* ]]; then
        printf '需要一个可用且唯一的登录钥匙串身份「%s」。请运行 bash signing/setup-signing.sh。\n' "$SIGNING_IDENTITY" >&2
        return 1
    fi
    printf '%s\n' "$found"
}

load_signing_identity() {
    LOGIN_KEYCHAIN="$(login_keychain)" || return 1
    SIGNING_HASH="$(find_signing_identity)" || return 1
    SIGNING_REQUIREMENT="identifier \"$SIGNING_BUNDLE_ID\" and certificate leaf = H\"$SIGNING_HASH\""
}

verify_app_signature() {
    local app="$1" details
    codesign --verify --deep --strict --all-architectures "$app" || return 1
    codesign --verify --all-architectures -R="$SIGNING_REQUIREMENT" "$app" || return 1
    details="$(codesign -dvvv -r- "$app" 2>&1)" || return 1
    if ! printf '%s\n' "$details" | grep -Fxq "Authority=$SIGNING_IDENTITY" ||
       ! printf '%s\n' "$details" | grep -Fxiq "designated => $SIGNING_REQUIREMENT"; then
        printf '安装包未使用所需的长期签名身份或指定要求。\n%s\n' "$details" >&2
        return 1
    fi
    printf '%s\n' "$details" | grep -E '^(Identifier|Authority|Signature|TeamIdentifier|CDHash)=|^designated =>'
}
