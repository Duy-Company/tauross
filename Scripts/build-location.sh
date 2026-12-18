#!/bin/bash
# Build-only dependencies live in the ignored workspace cache.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD/build/location-tools"
mkdir -p "$root"
case "$(uname -m)" in
  arm64) arch=arm64; digest=fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0 ;;
  x86_64) arch=amd64; digest=830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597 ;;
  *) exit 1 ;;
esac
export GOPATH="$root/gopath" GOCACHE="$root/cache" GOTOOLCHAIN=local CGO_ENABLED=0
export PATH="$root/go/bin:$PATH"
if [[ ! -x "$root/go/bin/go" || "$(go env GOVERSION)" != go1.27.5 ]]; then
  tmp=$(mktemp -d "$root/toolchain.XXXXXX")
  curl -fsSL --retry 2 "https://go.dev/dl/go1.27.5.darwin-$arch.tar.gz" -o "$tmp/go.tar.gz"
  echo "$digest  $tmp/go.tar.gz" | shasum -a 256 -c -
  tar -xzf "$tmp/go.tar.gz" -C "$tmp"
  if [[ -d "$root/go" ]]; then mv "$root/go" "$tmp/previous"; fi
  mv "$tmp/go" "$root/go"
  rm -rf "$tmp"
fi
cd Helpers/Location
if [[ "${1:-}" == --test ]]; then
  go test -mod=readonly ./...
  exit
fi
output="$1/Helpers/TaurossLocation"
licenses="$1/Resources/TaurossLocation-LICENSES.txt"
mkdir -p "$(dirname "$output")" "$(dirname "$licenses")"
for cpu in arm64 amd64; do
  GOARCH="$cpu" go build -mod=readonly -trimpath -ldflags='-s -w' -o "$root/Location-$cpu" .
done
lipo -create "$root/Location-arm64" "$root/Location-amd64" -output "$output"
codesign --force --sign - --timestamp=none "$output"
go list -mod=readonly -deps -f '{{if .Module}}{{if not .Module.Main}}{{.Module.Dir}}{{end}}{{end}}' . | sort -u > "$root/modules.txt"
{
  echo "Go $(go env GOVERSION)"
  cat "$root/go/LICENSE"
  while IFS= read -r dep; do
    [[ -n "$dep" ]] || continue
    printf '\n\n%s\n' "${dep#"$GOPATH/pkg/mod/"}"
    if [[ -f "$dep/COPYRIGHT" ]]; then cat "$dep/COPYRIGHT"; fi
    if [[ -f "$dep/LICENSE.txt" ]]; then cat "$dep/LICENSE.txt"; else cat "$dep/LICENSE"; fi
  done < "$root/modules.txt"
} > "$licenses"
