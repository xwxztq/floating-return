#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p build
destination="$PWD/build/浮动回车.app"
identity_file="$PWD/.signing-identity"
lock="$PWD/build/.build.lock"
if ! /usr/bin/shlock -p "$$" -f "$lock"; then
    printf '%s\n' '已有浮动回车构建在运行。' >&2
    exit 1
fi

stage=
cleanup() {
    if [[ -n "$stage" ]]; then
        if [[ -e "$stage/previous.app" && ! -e "$destination" ]]; then
            if ! mv "$stage/previous.app" "$destination"; then
                printf '上一次构建保存在 %s\n' "$stage/previous.app" >&2
                rm -f "$lock"
                return
            fi
        fi
        rm -rf "$stage"
    fi
    rm -f "$lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
stage=$(mktemp -d "$PWD/build/.stage.XXXXXX")

designated_requirement() {
    /usr/bin/codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'
}

signer_fingerprint() {
    /usr/bin/codesign -d --extract-certificates="$2" "$1" >/dev/null 2>&1 || return 1
    [[ -s "${2}0" ]] || return 1
    /usr/bin/shasum -a 1 "${2}0" | awk '{print toupper($1)}'
}

previous_requirement=
if [[ -d "$destination" ]]; then
    previous_requirement=$(designated_requirement "$destination" || true)
fi

override=${FLOATING_RETURN_CODESIGN_IDENTITY:-}
identity="$override"
if [[ -z "$identity" && -s "$identity_file" ]]; then
    identity=$(<"$identity_file")
    if [[ ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        printf '%s\n' '本地签名配置无效。请用 FLOATING_RETURN_CODESIGN_IDENTITY 指定证书。' >&2
        exit 1
    fi
elif [[ -z "$identity" && -n "$previous_requirement" ]]; then
    if ! identity=$(signer_fingerprint "$destination" "$stage/previous-signer"); then
        printf '%s\n' '无法读取上一版的签名证书。请在可以访问登录钥匙串的环境中构建。' >&2
        exit 1
    fi
fi

if [[ -z "$identity" ]]; then
    identity=$(/usr/bin/security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2}')
    if [[ "$identity" == *$'\n'* ]]; then
        printf '%s\n' '找到多个 Apple Development 证书。请用 FLOATING_RETURN_CODESIGN_IDENTITY 选定一个。' >&2
        exit 1
    fi
    if [[ -z "$identity" ]]; then
        identity=-
        printf '%s\n' '没有 Apple Development 证书。本次使用临时签名，macOS 授权可能随重编译失效。' >&2
    fi
fi

app="$stage/浮动回车.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"

sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
    xcrun swiftc -sdk "$sdk" -target "$arch-apple-macosx14.2" -swift-version 6 -O \
        -module-cache-path "$stage/module-cache" \
        -framework AppKit -framework ApplicationServices -framework Carbon -framework CoreAudio -framework CoreGraphics \
        Sources/*.swift -o "$stage/FloatingReturn-$arch"
done
xcrun lipo -create "$stage/FloatingReturn-arm64" "$stage/FloatingReturn-x86_64" \
    -output "$app/Contents/MacOS/FloatingReturn"
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$app"
/usr/bin/codesign --verify --strict --all-architectures "$app"

if [[ -z "$override" && -n "$previous_requirement" && "$(designated_requirement "$app")" != "$previous_requirement" ]]; then
    printf '%s\n' '新版本的签名身份发生变化，已保留上一版。若确定要更换证书，请显式指定 FLOATING_RETURN_CODESIGN_IDENTITY。' >&2
    exit 1
fi
if [[ "$identity" != '-' ]]; then
    signer_fingerprint "$app" "$stage/new-signer" > "$stage/signing-identity"
    chmod 600 "$stage/signing-identity"
fi

if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
mv "$app" "$destination"
if [[ -s "$stage/signing-identity" ]]; then
    if ! mv -f "$stage/signing-identity" "$identity_file"; then
        mv "$destination" "$stage/unpublished.app"
        exit 1
    fi
fi
printf '%s\n' "$destination"
