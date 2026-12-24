#!/bin/bash
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
#
# Build the rocjitsu image the micro tests and the VM tests run: the CI's
# rocjitsu image with its `rocjitsu` binary rebuilt from the source with the
# patches in this directory, the pc-coverage plugin added beside the plugins
# it ships, a config that turns the plugin on for a rocjitsu that something
# other than xio-micro starts, and the posted-write shim (../shim/posted.c)
# preloaded into what the image runs.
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
# installed on the host, which needs Docker, git and Python. The first build
# fetches
# rocjitsu's own dependencies and so needs the network.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
COMMIT=c1beef0
# The image's gfx1250 config, and the one made from it here: the same GPU
# with the pc-coverage plugin on and its records in a file. xio-micro
# writes a config of its own for each run; this one is for qemu-tool, which
# starts the rocjitsu that serves a VM test's guest and takes a config by
# its name (scripts/test/qemu-tool-coverage.xml). The name has to start
# with the generation and an underscore, which is where qemu-tool-action
# reads the generation of the firmware to make.
CONFIG_DIR=/usr/local/share/rocjitsu/configs
CONFIG=gfx1250_mi455x.json
COVERAGE_CONFIG=gfx1250_mi455x_pc_coverage.json
COVERAGE_DIR=/var/lib/rocjitsu/pc-coverage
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
  -v "$HERE:/patches:ro" -v "$HERE/../shim:/shim:ro" \
  -v "$WORK/src:/src" -v "$WORK/build:/build" \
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
# The shim, as xio-micro builds the one it mounts into the servers of a
# micro VM.
$llvm/clang -O2 -Wall -Wextra -fPIC -shared \
  -o /build/xio-posted.so /shim/posted.c -ldl
'

cp "$WORK/build/tools/rocjitsu/rocjitsu" \
  "$WORK/build/librocjitsu_plugin_pc-coverage.so" \
  "$WORK/build/xio-posted.so" "$WORK/image/"
docker run --rm --network none --entrypoint cat "$BASE" \
  "$CONFIG_DIR/$CONFIG" > "$WORK/image/$CONFIG"
python3 - "$WORK/image/$CONFIG" "$WORK/image/$COVERAGE_CONFIG" \
  "$COVERAGE_DIR" <<'EOF'
import json
import sys

config = json.load(open(sys.argv[1]))
config["plugins"] = {"pc-coverage": {}}
config["sinks"] = {"types": ["file"], "dir": sys.argv[3]}
with open(sys.argv[2], "w") as out:
    json.dump(config, out, indent=2)
    out.write("\n")
EOF
# ldconfig, as the base image's own build runs after it installs: whatever
# resolves a plugin by its soname finds it in the dynamic linker's cache,
# which was filled before this plugin existed. The directory the records
# go to is for anyone to write, because qemu-tool runs the container as the
# user who started the stack.
#
# LD_PRELOAD is how the shim reaches a rocjitsu that qemu-tool starts, which
# takes an image and a config and nothing else. A store to another device's
# BAR then leaves as a posted message, so it cannot cross a command from
# QEMU on the one socket and end the GPU's session. xio-micro sets the
# variable itself for the servers it starts, to its own copy or to nothing.
cat > "$WORK/image/Dockerfile" <<EOF
FROM $BASE
COPY rocjitsu /usr/local/bin/rocjitsu
COPY librocjitsu_plugin_pc-coverage.so xio-posted.so /usr/local/lib/
COPY $COVERAGE_CONFIG $CONFIG_DIR/
RUN ldconfig && mkdir -p $COVERAGE_DIR && chmod 1777 $COVERAGE_DIR
ENV LD_PRELOAD=/usr/local/lib/xio-posted.so
EOF
docker build -q -t "$TAG" "$WORK/image" > /dev/null

# The rebuilt binary has to start in the image it was put in.
if ! docker run --rm --network none --entrypoint rocjitsu "$TAG" --version \
  > "$WORK/image/version.txt"; then
  echo "build-image: rocjitsu does not run in $TAG" >&2
  exit 1
fi
echo "build-image: $TAG: $(head -n 1 "$WORK/image/version.txt")"
