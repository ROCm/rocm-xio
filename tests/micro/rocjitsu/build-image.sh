#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Build the rocjitsu image the micro tests run: the CI's rocjitsu image with
# its `rocjitsu` binary rebuilt from the source with the patches in this
# directory, and the pc-coverage plugin added beside the plugins it ships.
#
#   tests/micro/rocjitsu/build-image.sh -s ROCM_SYSTEMS -c TOOLCHAIN \
#     [-b BASE_IMAGE] [-t TAG] [-w DIR] [-r ROCM]
#
#   -s  a rocm-systems checkout that has the commit the patches apply to
#   -c  Docker image to compile in: a ROCm with amdclang, and cmake, ninja,
#       ccache and patch. The micro tests' guest image is one.
#   -b  the rocjitsu image to derive from (default: the one xio-micro names
#       as rocjitsu-base)
#   -t  tag of the image to build (default: the one xio-micro is pinned to,
#       ready for `docker push`)
#   -w  where the source is exported and built (about 1.5 GB, kept between
#       runs so that a second build compiles only what changed)
#   -r  the ROCm tree in the toolchain image (default: /opt/rocm)
#
# The source is exported from the checkout with `git archive`, so the
# checkout itself is neither modified nor required to be clean. Nothing is
# installed on the host, which needs Docker and git. The first build fetches
# rocjitsu's own dependencies and so needs the network.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
COMMIT=c1beef0
# The image to derive from and the name the result is pinned by.
IMAGES=$("$HERE/../xio-micro" images)
BASE=$(sed -n 's/^rocjitsu-base=//p' <<<"$IMAGES")
TAG=$(sed -n 's/^rocjitsu=//p' <<<"$IMAGES")
if [ -z "$BASE" ] || [ -z "$TAG" ]; then
  echo "build-image: xio-micro images names no rocjitsu image" >&2
  exit 1
fi
WORK=${TMPDIR:-/tmp}/xio-micro-rocjitsu
ROCM=/opt/rocm
SRC=
TOOLCHAIN=

usage() {
  sed -n '6,27p' "$0"
}

while getopts "s:c:b:t:w:r:h" opt; do
  case $opt in
    s) SRC=$OPTARG ;;
    c) TOOLCHAIN=$OPTARG ;;
    b) BASE=$OPTARG ;;
    t) TAG=$OPTARG ;;
    w) WORK=$OPTARG ;;
    r) ROCM=$OPTARG ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if [ -z "$SRC" ] || [ -z "$TOOLCHAIN" ]; then
  usage >&2
  exit 2
fi
if ! git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
  echo "build-image: $SRC has no commit $COMMIT" >&2
  exit 1
fi

# A fresh export every time: a patch must never meet a tree it was already
# applied to. The build tree is kept, and ccache makes up for the new time
# stamps.
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
if [ -d "$WORK/src" ]; then
  rm -r "$WORK/src"
fi
mkdir -p "$WORK/src" "$WORK/build" "$WORK/deps" "$WORK/ccache" "$WORK/image"
git -C "$SRC" archive "$COMMIT" emulation/rocjitsu runtimes/api-headers |
  tar -x -C "$WORK/src"

echo "build-image: building rocjitsu $COMMIT with the patches in $TOOLCHAIN"
docker run --rm -u "$(id -u):$(id -g)" \
  -e HOME=/tmp -e CCACHE_DIR=/ccache -e "ROCM=$ROCM" \
  -v "$HERE:/patches:ro" -v "$WORK/src:/src" -v "$WORK/build:/build" \
  -v "$WORK/deps:/deps" -v "$WORK/ccache:/ccache" \
  --entrypoint bash "$TOOLCHAIN" -euc '
for p in /patches/*.patch; do
  patch -d /src -p1 -s < "$p"
done
llvm=$ROCM/lib/llvm/bin
# The flags the pinned image is built with (batesste-ci-images,
# ubuntu-rocm-rocjitsu/Dockerfile). libstdc++ is linked in, so the binary
# does not depend on the one the toolchain image has.
[ -f /build/build.ninja ] || cmake -S /src/emulation/rocjitsu -B /build \
  -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=$llvm/amdclang -DCMAKE_CXX_COMPILER=$llvm/amdclang++ \
  -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
  -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
  "-DCMAKE_CXX_FLAGS=-D_Static_assert=static_assert \
-Wno-error=unknown-warning-option -Wno-error=nested-anon-types" \
  -DCMAKE_EXE_LINKER_FLAGS=-static-libstdc++ \
  -DCMAKE_SHARED_LINKER_FLAGS=-static-libstdc++ \
  -DCMAKE_INSTALL_PREFIX=/usr/local -DFETCHCONTENT_BASE_DIR=/deps \
  -DROCJITSU_ENABLE_VFIO=ON -DRJ_LOG_GROUPS=OFF -DBUILD_TESTING=OFF \
  > /build/configure.log
cmake --build /build --parallel "$(nproc)" \
  --target rocjitsu_bin rocjitsu_plugin_pc-coverage_so
'

cp "$WORK/build/tools/rocjitsu/rocjitsu" \
  "$WORK/build/librocjitsu_plugin_pc-coverage.so" "$WORK/image/"
# ldconfig, as the base image's own build runs after it installs: whatever
# resolves a plugin by its soname finds it in the dynamic linker's cache,
# which was filled before this plugin existed.
cat > "$WORK/image/Dockerfile" <<EOF
FROM $BASE
COPY rocjitsu /usr/local/bin/rocjitsu
COPY librocjitsu_plugin_pc-coverage.so /usr/local/lib/
RUN ldconfig
EOF
docker build -q -t "$TAG" "$WORK/image" > /dev/null

# The rebuilt binary has to start in the image it was put in.
if ! docker run --rm --network none --entrypoint rocjitsu "$TAG" --version \
  > "$WORK/image/version.txt"; then
  echo "build-image: rocjitsu does not run in $TAG" >&2
  exit 1
fi
echo "build-image: $TAG: $(head -n 1 "$WORK/image/version.txt")"
