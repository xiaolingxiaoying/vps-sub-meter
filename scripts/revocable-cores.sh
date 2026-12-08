#!/usr/bin/env bash
set -euo pipefail
umask 077

VSM_PUBLIC_KEY_PEM='@VSM_RELEASE_PUBLIC_KEY_PEM@'
# @VSM_RELEASE_CHECKS@

if (( EUID != 0 )) || [[ $VSM_PUBLIC_KEY_PEM == @* ]]; then
  echo '请以 root 运行安装包中的已签名内核安装脚本。' >&2
  exit 2
fi

arch=$(dpkg --print-architecture)
case $arch in amd64|arm64) ;; *) echo '仅支持 amd64 和 arm64。' >&2; exit 2 ;; esac
version=$(vsm --version)
version=${version#vps-sub-meter }
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]] || { echo '无法确认已安装版本。' >&2; exit 2; }

base="https://github.com/xiaolingxiaoying/vps-sub-meter/releases/download/v$version"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
curl --fail --location --silent --show-error "$base/manifest-$arch.json" > "$work/manifest.json"
jq -S -c 'del(.signature)' "$work/manifest.json" | tr -d '\r\n' > "$work/canonical.json"
jq -er '.signature' "$work/manifest.json" | base64 -d > "$work/signature.bin"
printf '%s\n' "$VSM_PUBLIC_KEY_PEM" > "$work/public.pem"
if ! openssl pkeyutl -verify -pubin -inkey "$work/public.pem" -rawin \
  -in "$work/canonical.json" -sigfile "$work/signature.bin" >/dev/null 2>&1; then
  echo '内核发布清单签名校验失败。' >&2
  exit 2
fi
jq -e --arg version "$version" '.schema == 1 and .vps_sub_meter.version == $version' "$work/manifest.json" >/dev/null
asset="revocable-cores-linux-$arch.tar.gz"
url=$(jq -er '.revocable_cores.url | strings' "$work/manifest.json")
sha=$(jq -er '.revocable_cores.sha256 | strings' "$work/manifest.json")
[[ $url == "$base/$asset" && $sha =~ ^[a-f0-9]{64}$ ]] || { echo '可吊销内核工件资料无效。' >&2; exit 2; }
curl --fail --location --silent --show-error "$url" > "$work/$asset"
printf '%s  %s\n' "$sha" "$work/$asset" | sha256sum --check --status
[[ $(tar -tzf "$work/$asset" | LC_ALL=C sort) == $'sing-box\nxray' ]] || exit 2

for core in xray sing-box; do
  tar -xOzf "$work/$asset" -- "$core" > "$work/$core"
  check_release_binary_arch "$work/$core" "$arch"
done

. /usr/local/lib/vps-sub-meter/operation-lock.sh
vsm_lock_operation /
if [[ $(vsm --version) != "vps-sub-meter $version" ]]; then
  echo 'vps-sub-meter 已升级，请重新运行内核安装。' >&2
  exit 2
fi
destination=/usr/local/lib/vps-sub-meter/revocable
install -d -o root -g root -m 0755 -- "$destination"
for core in xray sing-box; do
  install -o root -g root -m 0755 -- "$work/$core" "$destination/.$core.new"
done
for core in xray sing-box; do
  mv -fT -- "$destination/.$core.new" "$destination/$core"
done
echo '已安装可吊销内核。启用独立节点凭据后将使用这些内核。'
if [[ $(vsm token status 2>/dev/null | jq -r '.isolated // false' 2>/dev/null || printf 'false') == true ]]; then
  echo '检测到已启用独立节点凭据，请执行 vsm apply 切换到新内核。'
fi
