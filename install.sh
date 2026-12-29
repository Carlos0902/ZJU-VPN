#!/bin/bash
set -euo pipefail

[[ $(uname -s) == Darwin ]] || { echo "This installer requires macOS." >&2; exit 1; }
case $(uname -m) in
  arm64) arch=arm64; digest=1003088f144a178c3fe0b8ebb4e00ee93f2aa8a53876db97b521e5afc82cdba2 ;;
  x86_64) arch=amd64; digest=50e181be23af47b0dc73d838b6a121639ddd615a4cb908f9d518dbe270a6991f ;;
  *) echo "Unsupported architecture." >&2; exit 1 ;;
esac

src=$(cd "$(dirname "$0")" && pwd)
app="$HOME/Library/Application Support/ZJU-VPN"
bin="$HOME/.local/bin"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
url="https://github.com/Mythologyli/zju-connect/releases/download/v1.3.1/zju-connect-darwin-${arch}.zip"
curl -fLsS --retry 3 -o "$tmp/client.zip" "$url"
(cd "$tmp" && printf '%s  client.zip\n' "$digest" | shasum -a 256 -c -)
unzip -q "$tmp/client.zip" zju-connect -d "$tmp"
chmod 755 "$tmp/zju-connect"
"$tmp/zju-connect" -version

helper=zju-credential-keychain
helper_src="$src/$helper.c"
helper_built=false
if [[ -f $helper_src ]]; then
  compiler=""
  # Probe xcode-select first so a missing Command Line Tools installation is
  # never triggered just to build the optional helper.
  if /usr/bin/xcode-select -p >/dev/null 2>&1; then
    if command -v clang >/dev/null 2>&1; then
      compiler=clang
    elif command -v cc >/dev/null 2>&1; then
      compiler=cc
    fi
  fi
  if [[ -n $compiler ]] &&
     "$compiler" -O2 -Wall -Wextra -o "$tmp/$helper" "$helper_src" \
       -framework Security -framework CoreFoundation 2>"$tmp/helper-build.log"; then
    helper_built=true
  else
    echo "Warning: could not build the macOS Keychain helper; saved credentials will fall back to manual login." >&2
  fi
else
  echo "Warning: Keychain helper source is missing; saved credentials will fall back to manual login." >&2
fi

mkdir -p "$app" "$bin"
# Replace the executable by rename so a running client keeps its original inode.
for file in zju-connect start-atrust.sh reconnect.sh; do
  staged=$(mktemp "$app/.install.XXXXXX")
  if [[ $file == zju-connect ]]; then source_file="$tmp/$file"; else source_file="$src/$file"; fi
  install -m 755 "$source_file" "$staged"
  mv -f "$staged" "$app/$file"
done
if [[ -f $helper_src ]]; then
  staged=$(mktemp "$app/.install.XXXXXX")
  install -m 644 "$helper_src" "$staged"
  mv -f "$staged" "$app/$helper.c"
fi
if [[ $helper_built == true ]]; then
  staged=$(mktemp "$app/.install.XXXXXX")
  install -m 755 "$tmp/$helper" "$staged"
  mv -f "$staged" "$app/$helper"
fi
cat >"$bin/zju-vpn" <<'LAUNCHER'
#!/bin/bash
exec /bin/bash "$HOME/Library/Application Support/ZJU-VPN/start-atrust.sh" "$@"
LAUNCHER
chmod 755 "$bin/zju-vpn"

case ":${PATH}:" in
  *":$bin:"*) ;;
  *)
    case ${SHELL##*/} in
      bash) profile="$HOME/.bash_profile" ;;
      zsh) profile="${ZDOTDIR:-$HOME}/.zshrc" ;;
      *) profile="" ;;
    esac
    if [[ -n $profile ]]; then
      line='export PATH="$HOME/.local/bin:$PATH"'
      if ! grep -Fqx "$line" "$profile" 2>/dev/null; then printf '\n%s\n' "$line" >> "$profile"; fi
    else
      echo "Add $bin to your shell PATH."
    fi
    echo 'For this terminal, run: export PATH="$HOME/.local/bin:$PATH"'
    ;;
esac
"$bin/zju-vpn" --version
echo 'Installed. Run zju-vpn to connect.'
