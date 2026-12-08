#!/usr/bin/env bash
set -euo pipefail
umask 077

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=
if (( $# == 2 )) && [[ $1 == --build ]]; then
  mkdir -p -- "$2"
  output=$(CDPATH= cd -- "$2" && pwd)
elif (( $# != 0 )); then
  echo 'Usage: check-core-revocation.sh [--build OUTPUT_DIR]' >&2
  exit 2
fi
go_bin=${VSM_TEST_GO:-go}
command -v "$go_bin" >/dev/null || {
  echo 'Go is required. Set VSM_TEST_GO to the Go executable if it is outside PATH.' >&2
  exit 1
}
work=$(mktemp -d "${TMPDIR:-/tmp}/vsm-core-revocation.XXXXXXXX")
echo "Core test workspace: $work"

checkout() {
  local name=$1 url=$2 commit=$3
  git init --quiet "$work/$name"
  git -C "$work/$name" fetch --quiet --depth 1 "$url" "$commit"
  git -C "$work/$name" checkout --quiet --detach FETCH_HEAD
  test "$(git -C "$work/$name" rev-parse HEAD)" = "$commit"
}

checkout xray https://github.com/XTLS/Xray-core.git 676eaf66f8f05d4d558ee7a74b4736623d3feeb9
checkout sing-anytls https://github.com/anytls/sing-anytls.git 130d2e61b8895727bfed4942c535e91b246a9603
checkout sing-quic https://github.com/SagerNet/sing-quic.git 9b628e33ef1bf1ad053671768aaddd599e8f619b
checkout sing-box https://github.com/SagerNet/sing-box.git b5576563db0e9cd475f2140d40c269e99dab0085

for source in xray sing-anytls sing-quic sing-box; do
  git -C "$work/$source" apply --check "$repo/cores/revocation/$source.patch"
  git -C "$work/$source" apply "$repo/cores/revocation/$source.patch"
done

"$go_bin" -C "$work/sing-box" mod edit \
  "-replace=github.com/anytls/sing-anytls=$work/sing-anytls" \
  "-replace=github.com/sagernet/sing-quic=$work/sing-quic"

if [[ -n $output ]]; then
  export CGO_ENABLED=0
  "$go_bin" -C "$work/xray" build -trimpath -buildvcs=false -ldflags='-s -w' -o "$output/xray" ./main
  "$go_bin" -C "$work/sing-box" build -trimpath -buildvcs=false -tags 'with_quic,with_utls' -ldflags='-s -w' -o "$output/sing-box" ./cmd/sing-box
  exit
fi

"$go_bin" -C "$work/xray" test ./proxy/vless/inbound ./app/proxyman/command ./transport/internet/splithttp
"$go_bin" -C "$work/sing-anytls" test -race -count=3 ./...
"$go_bin" -C "$work/sing-quic" test -race -count=3 ./internal/credential
"$go_bin" -C "$work/sing-box" test -tags with_quic ./cmd/sing-box ./protocol/anytls ./protocol/hysteria2 ./protocol/tuic
