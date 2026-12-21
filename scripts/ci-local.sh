#!/usr/bin/env bash
# The fast CI path, run by the "local" job of .github/workflows/ci.yml on the developer's Mac.
#
# The GitHub-hosted jobs of that workflow start from nothing every time and pass toolchains around through the cache.
# Here everything stays on disk in $CI_CACHE (default ~/.cache/loomstone-ci): Wine, llvm-mingw and LLVM are made once,
# and the build directory is reused, so a run only compiles what a change touched.
#
#   scripts/ci-local.sh all         toolchains, then the build into dist/ (what the job runs)
#   scripts/ci-local.sh toolchains  only the toolchains
#   scripts/ci-local.sh build       only the build
#   scripts/ci-local.sh clean       forget the build directory (toolchains stay)
#
# What is built is the one thing the app ships, as scripts/build-dxmt.sh of ferrum_app builds it: Windows x86_64, from
# the clang of llvm-mingw, with the device gate required. The versions come from the env block of the workflow
# (LLVM_VERSION, WINE_URL, ...); the flags mirror the build job of the workflow: change one, change the other.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${LLVM_VERSION:?}" "${WINE_URL:?}" "${LLVM_MINGW_VERSION:?}" "${LLVM_MINGW_DIR:?}"
CACHE=${CI_CACHE:-$HOME/.cache/loomstone-ci}
TOOLS=$CACHE/toolchains
MESON_VERSION=1.10.0

# A directory is current when its .stamp holds $2; otherwise it is emptied for the caller to fill.
stale() {
  [ "$(cat "$1/.stamp" 2>/dev/null)" != "$2" ] || return 1
  rm -rf "$1"
  mkdir -p "$1"
}
stamp() { printf '%s\n' "$2" > "$1/.stamp"; }

# Downloads $1 into $CACHE/downloads and prints the path. A dropped connection is retried and goes on where it stopped,
# also on the next run: a file of hundreds of megabytes over a slow line is not fetched twice. The caller deletes it
# once it is unpacked.
download() {
  local file=$CACHE/downloads/${1##*/}
  mkdir -p "$CACHE/downloads"
  curl -fsSL --retry 50 --retry-delay 5 --retry-all-errors -C - -o "$file" "$1"
  printf '%s\n' "$file"
}

fetch_wine() {
  local dir=$TOOLS/wine
  if stale "$dir" "$WINE_URL"; then
    local file
    file=$(download "$WINE_URL")
    tar -zxf "$file" -C "$dir"
    rm -f "$file"
    stamp "$dir" "$WINE_URL"
  fi
}

llvm_mingw() {
  local dir=$TOOLS/$LLVM_MINGW_DIR
  if stale "$dir" "$LLVM_MINGW_VERSION"; then
    local file
    file=$(download "https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_VERSION/$LLVM_MINGW_DIR.tar.xz")
    tar -xJf "$file" --strip-components 1 -C "$dir"
    rm -f "$file"
    stamp "$dir" "$LLVM_MINGW_VERSION"
  fi
}

# The LLVM the shader compiler (airconv) is built against: x86_64 macOS, because the app and its Wine run under Rosetta.
# The build tree is kept next to it, so a build interrupted by a reboot goes on where it stopped.
llvm_darwin() {
  local dir=$TOOLS/llvm-darwin src=$TOOLS/llvm-project version=${LLVM_VERSION#llvmorg-} file
  if stale "$src" "$LLVM_VERSION"; then
    file=$(download "https://github.com/llvm/llvm-project/releases/download/$LLVM_VERSION/llvm-project-$version.src.tar.xz")
    tar -xJf "$file" --strip-components 1 -C "$src"
    rm -f "$file"
    stamp "$src" "$LLVM_VERSION"
  fi
  if stale "$dir" "$LLVM_VERSION"; then
    cmake -B "$CACHE/llvm-build" -S "$src/llvm" -DCMAKE_INSTALL_PREFIX="$dir" \
      -DCMAKE_OSX_ARCHITECTURES=x86_64 -DLLVM_HOST_TRIPLE=x86_64-apple-darwin -DLLVM_ENABLE_ASSERTIONS=On \
      -DLLVM_ENABLE_ZSTD=Off -DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD="" -DLLVM_BUILD_TOOLS=Off \
      -DBUG_REPORT_URL="https://github.com/3Shain/dxmt" -DPACKAGE_VENDOR="DXMT" \
      -DLLVM_VERSION_PRINTER_SHOW_HOST_TARGET_INFO=Off -G Ninja
    cmake --build "$CACHE/llvm-build"
    cmake --install "$CACHE/llvm-build"
    stamp "$dir" "$LLVM_VERSION"
  fi
}

toolchains() {
  mkdir -p "$TOOLS"
  fetch_wine
  llvm_mingw
  llvm_darwin
  # The meson options below name the toolchains relative to the source root, as the hosted job has them.
  ln -sfn "$TOOLS" toolchains
}

# meson comes from a virtual environment of its own, at the version the hosted job installs: nothing else on the Mac changes.
ensure_meson() {
  local venv=$CACHE/venv
  [ -x "$venv/bin/meson" ] && [ "$("$venv/bin/meson" --version)" = "$MESON_VERSION" ] && return 0
  rm -rf "$venv"
  python3 -m venv "$venv"
  "$venv/bin/pip" install -q "meson==$MESON_VERSION"
}

build() {
  local dir=$CACHE/build again=()
  export PATH="$CACHE/venv/bin:$PATH:$TOOLS/$LLVM_MINGW_DIR/bin"
  [ ! -f "$dir/meson-private/coredata.dat" ] || again=(--reconfigure)
  rm -rf dist
  # ${again[@]+...}: an empty array is an error under set -u in the bash 3.2 that macOS ships.
  meson setup ${again[@]+"${again[@]}"} --cross-file build-win64.txt -Dnative_llvm_path=toolchains/llvm-darwin \
    -Dwine_install_path=toolchains/wine -Ddevice_gate=required "$dir" --buildtype release --prefix "$PWD/dist" --strip
  meson compile -C "$dir"
  meson install -C "$dir"
}

case "${1:-}" in
  all) toolchains; ensure_meson; build ;;
  toolchains) toolchains ;;
  build) toolchains; ensure_meson; build ;;
  clean) rm -rf "$CACHE/build" "$CACHE/llvm-build" ;;
  *) sed -n '2,13p' "$0" >&2; exit 2 ;;
esac
