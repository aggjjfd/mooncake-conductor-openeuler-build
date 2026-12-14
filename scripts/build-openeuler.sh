#!/usr/bin/env bash
set -euo pipefail

MOONCAKE_COMMIT="${MOONCAKE_COMMIT:?MOONCAKE_COMMIT is required}"
TARGET_ARCH="${TARGET_ARCH:?TARGET_ARCH is required}"
YLT_COMMIT="de066540b0089818045c5434de9dfd2cef921196"
MSGPACK_VERSION="6.1.1"
GLOG_VERSION="0.7.1"
JOBS="$(nproc)"
PKG_VERSION="${PKG_VERSION:-0.1.0-${MOONCAKE_COMMIT:0:7}}"
WORK="$(pwd)/work"
OUT_ROOT="$(pwd)/dist"

echo "=== runner ==="
uname -a
cat /etc/os-release | head -4
echo "building target arch: ${TARGET_ARCH}"

echo "=== apt dependencies ==="
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  zstd build-essential cmake binutils curl ca-certificates git file findutils \
  patchelf pkg-config libarchive-tools \
  libcurl4-openssl-dev libssl-dev libzmq3-dev libyaml-cpp-dev \
  libjsoncpp-dev

gcc --version | head -1
g++ --version | head -1
cmake --version | head -1

mkdir -p "${WORK}"
PREFIX="${WORK}/prefix"

echo "=== install msgpack-cxx ${MSGPACK_VERSION} headers ==="
mkdir -p "${WORK}/msgpack-src"
curl -fsSL --retry 3 -o "${WORK}/msgpack.tar.gz" \
  "https://github.com/msgpack/msgpack-c/releases/download/cpp-${MSGPACK_VERSION}/msgpack-cxx-${MSGPACK_VERSION}.tar.gz"
tar -xzf "${WORK}/msgpack.tar.gz" -C "${WORK}/msgpack-src" --strip-components=1
mkdir -p "${PREFIX}/include"
cp -a "${WORK}/msgpack-src/include/msgpack" "${PREFIX}/include/"
cp -a "${WORK}/msgpack-src/include/msgpack.hpp" "${PREFIX}/include/"

echo "=== install yalantinglibs ${YLT_COMMIT} ==="
mkdir -p "${WORK}/ylt-src" "${WORK}/ylt-build"
curl -fsSL --retry 3 -o "${WORK}/ylt.tar.gz" \
  "https://github.com/alibaba/yalantinglibs/archive/${YLT_COMMIT}.tar.gz"
tar -xzf "${WORK}/ylt.tar.gz" -C "${WORK}/ylt-src" --strip-components=1
cmake -S "${WORK}/ylt-src" -B "${WORK}/ylt-build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="${PREFIX}"
cmake --install "${WORK}/ylt-build"

echo "=== install glog ${GLOG_VERSION} ==="
mkdir -p "${WORK}/glog-src" "${WORK}/glog-build"
curl -fsSL --retry 3 -o "${WORK}/glog.tar.gz" \
  "https://github.com/google/glog/archive/refs/tags/v${GLOG_VERSION}.tar.gz"
tar -xzf "${WORK}/glog.tar.gz" -C "${WORK}/glog-src" --strip-components=1
cmake -S "${WORK}/glog-src" -B "${WORK}/glog-build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
  -DCMAKE_PREFIX_PATH="${PREFIX}" \
  -DBUILD_TESTING=OFF \
  -DWITH_GFLAGS=OFF \
  -DWITH_UNWIND=OFF
cmake --build "${WORK}/glog-build" -j"${JOBS}"
cmake --install "${WORK}/glog-build"

echo "=== fetch Mooncake ${MOONCAKE_COMMIT} ==="
mkdir -p "${WORK}/Mooncake"
curl -fsSL --retry 3 -o "${WORK}/mooncake.tar.gz" \
  "https://codeload.github.com/kvcache-ai/Mooncake/tar.gz/${MOONCAKE_COMMIT}"
tar -xzf "${WORK}/mooncake.tar.gz" -C "${WORK}/Mooncake" --strip-components=1

echo "=== configure standalone Conductor ==="
BUILD="${WORK}/build"
cmake -S "${WORK}/Mooncake/mooncake-conductor" -B "${BUILD}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="${PREFIX}" \
  -DCMAKE_CXX_FLAGS="-DMSGPACK_NO_BOOST=1" \
  -DBUILD_UNIT_TESTS=OFF \
  -DWITH_CONDUCTOR_C_SHARED=ON

echo "=== build ==="
cmake --build "${BUILD}" -j"${JOBS}"

echo "=== package ==="
OUT_NAME="mooncake-conductor-${PKG_VERSION}-openeuler-22.03-sp4-${TARGET_ARCH}"
OUT="${OUT_ROOT}/${OUT_NAME}"
rm -rf "${OUT}" "${OUT_ROOT}/${OUT_NAME}.tar.zst"
mkdir -p "${OUT}/include" "${OUT}/conf"

cp "${BUILD}/mooncake_conductor" "${OUT}/mooncake_conductor"
if [ -e "${BUILD}/libmooncake_conductor_client.so" ]; then
  cp -a "${BUILD}"/libmooncake_conductor_client.so* "${OUT}/"
fi
cp -a "${WORK}/Mooncake/mooncake-conductor/include/conductor" "${OUT}/include/"
cp -a packaging/conf/. "${OUT}/conf/"
cp packaging/mooncake-conductor.service "${OUT}/"
cp packaging/conductor.env.example "${OUT}/"
cp docs/systemd-deployment.md "${OUT}/部署说明-${PKG_VERSION}.md"

mkdir -p "${OUT}/src"
cp -a "${WORK}/Mooncake/mooncake-conductor" "${OUT}/src/"
cp -a "${WORK}/Mooncake/mooncake-common" "${OUT}/src/"
cp -a "${WORK}/Mooncake/cmake" "${OUT}/src/"
cp -a "${WORK}/Mooncake/LICENSE-APACHE" "${OUT}/src/" 2>/dev/null || true
echo "${MOONCAKE_COMMIT}" > "${OUT}/src/MOONCAKE_COMMIT"

declare -A copied=()
is_system_lib() {
  case "$(basename "$1")" in
    libc.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|libresolv.so.*|libutil.so.*|libnss_*.so.*|ld-linux*.so.*|linux-vdso.so.*)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

copy_deps() {
  local f="$1"
  while IFS= read -r line; do
    local dep=""
    if [[ "$line" == *"=>"* ]]; then
      dep="${line#*=> }"
    else
      dep="${line}"
    fi
    dep="${dep%% (*}"
    dep="${dep%% *}"
    [[ "${dep}" == /* ]] || continue
    [[ -f "${dep}" ]] || continue
    if is_system_lib "${dep}"; then
      continue
    fi
    local base
    base="$(basename "${dep}")"
    if [[ -n "${copied[${base}]:-}" ]]; then
      continue
    fi
    copied["${base}"]=1
    cp -L "${dep}" "${OUT}/${base}"
    copy_deps "${dep}"
  done < <(ldd "${f}" 2>/dev/null || true)
}

copy_deps "${OUT}/mooncake_conductor"
for so in "${OUT}"/libmooncake_conductor_client.so*; do
  [ -f "${so}" ] && copy_deps "${so}"
done

echo "=== swap in OpenEuler 22.03 SP4 gcc-toolset-12 C++ runtime ==="
OE_LIB_ROOT="${WORK}/oe-libs"
mkdir -p "${OE_LIB_ROOT}/extract"
for pkg in gcc-toolset-12-libstdc++-12.3.1-18.oe2203sp4 gcc-toolset-12-libgcc-12.3.1-18.oe2203sp4; do
  curl -fsSL --retry 3 -o "${OE_LIB_ROOT}/${pkg}.${TARGET_ARCH}.rpm" \
    "https://repo.openeuler.org/openEuler-22.03-LTS-SP4/EPOL/main/${TARGET_ARCH}/Packages/${pkg}.${TARGET_ARCH}.rpm"
done
(
  cd "${OE_LIB_ROOT}/extract"
  bsdtar -xf "../gcc-toolset-12-libstdc++-12.3.1-18.oe2203sp4.${TARGET_ARCH}.rpm"
  bsdtar -xf "../gcc-toolset-12-libgcc-12.3.1-18.oe2203sp4.${TARGET_ARCH}.rpm"
)
OE_LIBDIR="${OE_LIB_ROOT}/extract/opt/openEuler/gcc-toolset-12/root/usr/lib64"
cp -L "${OE_LIBDIR}/libstdc++.so.6" "${OUT}/libstdc++.so.6"
cp -L "${OE_LIBDIR}/libgcc_s.so.1" "${OUT}/libgcc_s.so.1"

echo "=== patch rpath to \$ORIGIN ==="
while IFS= read -r f; do
  if file -b "${f}" | grep -q '^ELF'; then
    patchelf --set-rpath '$ORIGIN' --force-rpath "${f}"
  fi
done < <(find "${OUT}" -maxdepth 1 -type f)

echo "=== verify runtime linkage ==="
ldd "${OUT}/mooncake_conductor"
if ldd "${OUT}/mooncake_conductor" | grep -q 'not found'; then
  echo "unresolved shared library dependency" >&2
  exit 1
fi
readelf -d "${OUT}/mooncake_conductor" | grep -E 'RPATH|RUNPATH' || true

echo "=== glibc symbol versions in bundle ==="
for f in "${OUT}/mooncake_conductor" "${OUT}"/*.so*; do
  [ -f "${f}" ] || continue
  case "$(basename "${f}")" in
    libc.so.*|libm.so.*|ld-linux*) continue ;;
  esac
  maxver="$(objdump -T "${f}" 2>/dev/null | grep -o 'GLIBC_[0-9][0-9.]*' | sort -Vu | tail -n1 || true)"
  printf '%-55s %s\n' "$(basename "${f}")" "${maxver:-none}"
  if [ -n "${maxver}" ] && [ "$(printf '%s\n' GLIBC_2.34 "${maxver}" | sort -V | tail -n1)" != "GLIBC_2.34" ]; then
    echo "ERROR: $(basename "${f}") requires ${maxver} > OpenEuler 22.03 SP4 glibc 2.34" >&2
    exit 1
  fi
done

echo "=== smoke run ==="
set +e
(
  cd "${OUT}"
  env -u LD_LIBRARY_PATH CONDUCTOR_CONFIG_PATH=/nonexistent \
    timeout 5s ./mooncake_conductor >/tmp/smoke.log 2>&1
)
smoke_rc=$?
set -e
cat /tmp/smoke.log || true
if ! grep -q "Manager is running" /tmp/smoke.log; then
  echo "smoke run did not reach running state (rc=${smoke_rc})" >&2
  exit 1
fi

echo "=== archive ==="
tar -C "${OUT_ROOT}" -cf - "${OUT_NAME}" | zstd -T0 -o "${OUT_ROOT}/${OUT_NAME}.tar.zst"
ls -lh "${OUT_ROOT}/${OUT_NAME}.tar.zst"
