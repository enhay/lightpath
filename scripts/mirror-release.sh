#!/bin/bash
# Mirror only the three verified GitHub release assets. OSS credentials come from ossutil.
set -euo pipefail
if [[ $# != 1 || ! ${1##*/} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "用法：$0 /path/to/build/releases/0.1.9" >&2
    exit 1
fi
: "${OSS_BUCKET:?请设置 OSS_BUCKET}"
ossutil="${OSSUTIL:-ossutil}"
version="${1##*/}"
prefix="public/lessfinder/v$version"
base="https://assets.yunyazu.com/$prefix"
cd "$1"
files=("LessFinder-$version-arm64.dmg" "LessFinder-$version-arm64.zip" SHA256SUMS.txt)
release="$(curl -q -fsS --retry 3 --max-time 30 "https://api.github.com/repos/enhay/lightpath/releases/tags/v$version")"
for name in "${files[@]}"; do
    [[ -f "$name" && ! -L "$name" ]] || { echo "缺少本地附件：$name" >&2; exit 1; }
    digest="$(shasum -a 256 "$name" | cut -d' ' -f1)"
    jq -e --arg tag "v$version" --arg name "$name" --arg hash "sha256:$digest" \
        '.tag_name == $tag and .draft == false and any(.assets[]; .name == $name and .state == "uploaded" and .digest == $hash)' \
        <<<"$release" >/dev/null || { echo "附件与公开 Release 不一致：$name" >&2; exit 1; }
done
shasum -a 256 "${files[1]}" "${files[0]}" | cmp SHA256SUMS.txt -

for name in "${files[@]}"; do
    case "$name" in
        *.dmg) type=application/x-apple-diskimage ;;
        *.zip) type=application/zip ;;
        *.txt) type=text/plain ;;
    esac
    # Never replace a published version. An interrupted upload may be resumed.
    if ! "$ossutil" api put-object --bucket "$OSS_BUCKET" --key "$prefix/$name" \
        --body "file://$name" --forbid-overwrite --content-type "$type" \
        --content-disposition "attachment; filename=\"$name\"" --cache-control "public, max-age=86400, immutable"; then
        echo "未写入 $name，核对 CDN 上的现有文件。" >&2
    fi
    curl -q -fsS --connect-timeout 12 --max-time 180 "$base/$name" | cmp "$name" -
    echo "已核对 $base/$name"
done
