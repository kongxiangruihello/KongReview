#!/bin/bash
# Reuse only the official arm64 build for this version and source tree.
set -euo pipefail
cd "$(dirname "$0")/.."

repository="kongxiangruihello/KongReview"
asset="KongReview-macOS-arm64.zip"
manifest="KongReview-macOS-arm64.sha256"

fingerprint() {
    git ls-tree HEAD -- KongReview KongReviewTests Packages Package.swift Package.resolved Tools Web project.yml |
        shasum -a 256 | cut -d ' ' -f 1
}

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"
}

check_app() {
    local app="$1" version="$2" commit="$3"
    [[ -x "$app/Contents/MacOS/KongReview" ]]
    [[ "$(plist_value "$app" CFBundleIdentifier)" == "com.kongxiangrui.KongReview" ]]
    [[ "$(plist_value "$app" CFBundleShortVersionString)" == "$version" ]]
    [[ "$(plist_value "$app" KRSourceCommit)" == "$commit" ]]
    /usr/bin/codesign --verify --deep --strict "$app"
}

read_manifest() {
    local source extra
    read -r source checksum commit extra < "$1"
    if [[ -n "$extra" || ! "$checksum" =~ ^[0-9a-f]{64}$ || ! "$commit" =~ ^[0-9a-f]{40}$ ||
          "$source" != "$(fingerprint)" ]] || ! git merge-base --is-ancestor "$commit" HEAD; then
        echo "预编译清单与当前源码不匹配。" >&2
        return 1
    fi
}

check_archive() {
    local version="$1" assets="$2" destination="$3"
    local checksum commit actual
    read_manifest "$assets/$manifest"
    actual="$(shasum -a 256 "$assets/$asset" | cut -d ' ' -f 1)"
    if [[ "$actual" != "$checksum" ]]; then
        echo "预编译包校验和不匹配。" >&2
        return 1
    fi
    /usr/bin/ditto -x -k "$assets/$asset" "$destination"
    check_app "$destination/KongReview.app" "$version" "$commit"
}

download() {
    local url="$1" file="$2" seconds="$3" max_bytes="$4"
    /usr/bin/curl -q --fail --silent --show-error --location --max-redirs 5 \
        --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time "$seconds" \
        --max-filesize "$max_bytes" --output "$file" "$url"
}

mode="${1:?fetch, check or pack}"
version="${2:?version}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]

case "$mode" in
    fetch)
        destination="${3:?destination}"
        assets="$(mktemp -d "$destination/prebuilt.XXXXXX")"
        trap 'rm -rf "$assets"' EXIT
        base="https://github.com/$repository/releases/download/v$version"
        download "$base/$manifest" "$assets/$manifest" 12 4096
        read_manifest "$assets/$manifest"
        download "$base/$asset" "$assets/$asset" 90 104857600
        check_archive "$version" "$assets" "$destination"
        ;;
    pack)
        assets="${3:?output directory}"
        [[ -z "$(git status --porcelain)" ]]
        commit="$(git rev-parse HEAD)"
        check_app build/KongReview.app "$version" "$commit"
        mkdir -p "$assets"
        /usr/bin/ditto -c -k --norsrc --keepParent build/KongReview.app "$assets/$asset"
        checksum="$(shasum -a 256 "$assets/$asset" | cut -d ' ' -f 1)"
        printf '%s %s %s\n' "$(fingerprint)" "$checksum" "$commit" > "$assets/$manifest"
        ;;
    check)
        check_archive "$version" "${3:?asset directory}" "${4:?destination}"
        ;;
    *)
        exit 2
        ;;
esac
