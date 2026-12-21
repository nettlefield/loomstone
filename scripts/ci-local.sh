#!/usr/bin/env bash
# The fast CI path, run by the "local" job of .github/workflows/ci.yml on the developer's Mac.
#
# The GitHub-hosted jobs of that workflow start from nothing every time and pass toolchains around through the cache.
# Here everything stays on disk in $CI_CACHE (default ~/.cache/loomstone-ci): Wine, llvm-mingw and the three LLVM builds
# are made once, and each build directory is reused, so a run only compiles what a change touched.
#
#   scripts/ci-local.sh all             toolchains, every build, then the package (what the job runs)
#   scripts/ci-local.sh toolchains      only the toolchains
#   scripts/ci-local.sh build <name>    one build, see CONFIGS below
#   scripts/ci-local.sh package         tarball of the three builds the release package is made of
#   scripts/ci-local.sh clean           forget the build directories (toolchains stay)
#
# The versions come from the env block of the workflow (LLVM_VERSION, WINE_URL, ...). The build flags below mirror
# the build-* jobs of the workflow: change one, change the other.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${LLVM_VERSION:?}" "${WINE_URL:?}" "${WINE_ARM64EC_URL:?}" "${LLVM_MINGW_VERSION:?}" "${LLVM_MINGW_DIR:?}"
CACHE=${CI_CACHE:-$HOME/.cache/loomstone-ci}
TOOLS=$CACHE/toolchains
MESON_VERSION=1.10.0
# The three builds the release package is made of, as in the package job of the workflow.
PACKAGE_CONFIGS=(gcc-release-x86_64 gcc-release-x86 clang-release-arm64ec)
CONFIGS=("${PACKAGE_CONFIGS[@]}" clang-release-x86_64 clang-release-x86 clang-debugoptimized-x86_64
  clang-debugoptimized-arm64ec clang-release-arm64-macos)

# A directory is current when its .stamp holds $2; otherwise it is emptied for the caller to fill.
stale() {
  [ "$(cat "$1/.stamp" 2>/dev/null)" != "$2" ] || return 1
  rm -rf "$1"
  mkdir -p "$1"
}
stamp() { printf '%s\n' "$2" > "$1/.stamp"; }
hash_of() { printf '%s' "$*" | shasum | cut -c1-8; }

fetch_wine() { # fetch_wine <dir> <url> [tar option]
  local dir=$TOOLS/$1
  if stale "$dir" "$2"; then
    curl -fsSL "$2" | tar -zx ${3:+"$3"} -C "$dir"
    stamp "$dir" "$2"
  fi
}

llvm_mingw() {
  local dir=$TOOLS/$LLVM_MINGW_DIR
  if stale "$dir" "$LLVM_MINGW_VERSION"; then
    curl -fsSL "https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_VERSION/$LLVM_MINGW_DIR.tar.xz" \
      | tar -xJ --strip-components 1 -C "$dir"
    stamp "$dir" "$LLVM_MINGW_VERSION"
  fi
}

llvm_project() {
  local dir=$TOOLS/llvm-project
  if stale "$dir" "$LLVM_VERSION"; then
    git clone -q --depth 1 --branch "$LLVM_VERSION" https://github.com/llvm/llvm-project.git "$dir"
    stamp "$dir" "$LLVM_VERSION"
  fi
}

# llvm_build <name> <cmake options>: LLVM from the cloned sources into $TOOLS/<name>, built again only when the
# version or the options change. The build tree is kept next to it, so a rebuild after an interruption goes on.
llvm_build() {
  local name=$1 dir=$TOOLS/$1; shift
  local options=(
    -DCMAKE_INSTALL_PREFIX="$dir" -DLLVM_ENABLE_ASSERTIONS=On -DLLVM_ENABLE_ZSTD=Off -DCMAKE_BUILD_TYPE=Release
    -DLLVM_TARGETS_TO_BUILD="" -DLLVM_BUILD_TOOLS=Off -DBUG_REPORT_URL="https://github.com/3Shain/dxmt"
    -DPACKAGE_VENDOR="DXMT" -DLLVM_VERSION_PRINTER_SHOW_HOST_TARGET_INFO=Off
    -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -G Ninja "$@")
  local want
  want="$LLVM_VERSION $(hash_of "${options[@]}")"
  if stale "$dir" "$want"; then
    cmake -B "$CACHE/llvm-build/$name" -S "$TOOLS/llvm-project/llvm" "${options[@]}"
    cmake --build "$CACHE/llvm-build/$name"
    cmake --install "$CACHE/llvm-build/$name"
    stamp "$dir" "$want"
  fi
}

# LLVM 15 uses std::is_pod, which the libc++ of the current llvm-mingw no longer has: a trivial type with standard
# layout is the same thing. The header that holds the check also needs <type_traits> now. Safe to run twice.
patch_llvm_for_mingw() {
  local header=$TOOLS/llvm-project/llvm/include/llvm/Demangle/ItaniumDemangle.h
  { grep -rl 'std::is_pod' "$TOOLS/llvm-project/llvm" || true; } | xargs -I{} sed -i '' \
    's/std::is_pod<\([A-Za-z_]*\)>::value/(std::is_trivial<\1>::value \&\& std::is_standard_layout<\1>::value)/g' {}
  grep -q '<type_traits>' "$header" || perl -0pi -e 's/#include <limits>\n/#include <limits>\n#include <type_traits>\n/' "$header"
}

toolchains() {
  mkdir -p "$TOOLS"
  fetch_wine wine "$WINE_URL"
  fetch_wine wine-arm64ec "$WINE_ARM64EC_URL" --strip-components=2
  llvm_mingw
  llvm_project
  llvm_build llvm-darwin -DCMAKE_OSX_ARCHITECTURES=x86_64 -DLLVM_HOST_TRIPLE=x86_64-apple-darwin
  llvm_build llvm-darwin-arm64 -DCMAKE_OSX_ARCHITECTURES=arm64 -DLLVM_HOST_TRIPLE=arm64-apple-darwin
  patch_llvm_for_mingw
  llvm_build llvm -DCMAKE_SYSTEM_NAME=Windows -DLLVM_HOST_TRIPLE=x86_64-w64-mingw32 \
    -DCMAKE_SYSROOT="$TOOLS/$LLVM_MINGW_DIR" -DCMAKE_C_COMPILER=x86_64-w64-mingw32-gcc
  # The meson options below name the toolchains relative to the source root, as the hosted jobs have them.
  ln -sfn "$TOOLS" toolchains
}

# meson comes from a virtual environment of its own, at the version the hosted jobs install: nothing else on the Mac changes.
ensure_meson() {
  local venv=$CACHE/venv
  [ -x "$venv/bin/meson" ] && [ "$("$venv/bin/meson" --version)" = "$MESON_VERSION" ] && return 0
  rm -rf "$venv"
  python3 -m venv "$venv"
  "$venv/bin/pip" install -q "meson==$MESON_VERSION"
}

build() {
  local name=$1 cross="" type=release wine_dir=toolchains/wine mingw=1
  local strip=(--strip) options=()
  case "$name" in
    gcc-release-x86_64)
      cross=build-win64.txt; mingw=0
      options=(-Denable_nvapi=true -Denable_nvngx=true -Dnative_llvm_path=toolchains/llvm-darwin) ;;
    gcc-release-x86)
      cross=build-win32.txt; mingw=0 ;;
    clang-release-x86_64)
      cross=build-win64.txt
      options=(-Denable_nvapi=true -Denable_nvngx=true -Denable_d3d12=true -Dnative_llvm_path=toolchains/llvm-darwin) ;;
    clang-release-x86)
      cross=build-win32.txt ;;
    clang-debugoptimized-x86_64)
      cross=build-win64.txt; type=debugoptimized; strip=()
      options=(-Dnative_llvm_path=toolchains/llvm-darwin -Dbuild_airconv_for_windows=true -Denable_nvapi=true
        -Denable_nvngx=true -Denable_d3d12=true) ;;
    clang-release-arm64ec)
      cross=build-arm64ec.txt; wine_dir=toolchains/wine-arm64ec
      options=(-Denable_nvapi=true -Denable_nvngx=true -Dnative_llvm_path=toolchains/llvm-darwin-arm64) ;;
    clang-debugoptimized-arm64ec)
      cross=build-arm64ec.txt; type=debugoptimized; strip=(); wine_dir=toolchains/wine-arm64ec
      options=(-Dnative_llvm_path=toolchains/llvm-darwin-arm64) ;;
    clang-release-arm64-macos)
      mingw=0; wine_dir=""
      options=(-Dnative_llvm_path=toolchains/llvm-darwin-arm64) ;;
    *) echo "unknown build: $name" >&2; exit 2 ;;
  esac
  [ -z "$cross" ] || options+=(--cross-file "$cross")
  [ -z "$wine_dir" ] || options+=(-Dwine_install_path="$wine_dir")

  local dir=$CACHE/build/$name dest=$PWD/dist/$name
  [ "$mingw" = 0 ] || export PATH="$PATH:$TOOLS/$LLVM_MINGW_DIR/bin"
  export PATH="$CACHE/venv/bin:$PATH"
  local again=()
  [ ! -f "$dir/meson-private/coredata.dat" ] || again=(--reconfigure)
  # ${x[@]+...}: an empty array is an error under set -u in the bash 3.2 that macOS ships.
  meson setup ${again[@]+"${again[@]}"} "${options[@]}" "$dir" --buildtype "$type" --prefix "$dest" ${strip[@]+"${strip[@]}"}
  meson compile -C "$dir"
  meson install -C "$dir"
}

package() {
  local tag=${PACKAGE_TAG:-$(git rev-parse HEAD)} name
  rm -rf combined && mkdir -p "combined/$tag"
  for name in "${PACKAGE_CONFIGS[@]}"; do
    [ -d "dist/$name" ] || { echo "no build for the package: $name" >&2; return 1; }
    cp -R "dist/$name/." "combined/$tag/"
  done
  tar -czf "dxmt-$tag.tar.gz" -C combined --exclude='*.a' "$tag"
  echo "dxmt-$tag.tar.gz"
}

all() {
  local failed=() name
  toolchains
  ensure_meson
  rm -rf dist
  for name in "${CONFIGS[@]}"; do
    echo "::group::build $name"
    # A process of its own: inside `if`, a function would run without `set -e`.
    "$0" build "$name" || failed+=("$name")
    echo "::endgroup::"
  done
  package || failed+=(package)
  [ "${#failed[@]}" = 0 ] || { echo "::error::failed: ${failed[*]}"; return 1; }
}

case "${1:-}" in
  all) all ;;
  toolchains) toolchains ;;
  build) toolchains; ensure_meson; build "${2:?build needs a name}" ;;
  package) package ;;
  clean) rm -rf "$CACHE/build" "$CACHE/llvm-build" ;;
  *) sed -n '2,13p' "$0" >&2; exit 2 ;;
esac
