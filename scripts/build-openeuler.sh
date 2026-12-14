#!/usr/bin/env bash
set -euo pipefail

MOONCAKE_COMMIT="${MOONCAKE_COMMIT:?MOONCAKE_COMMIT is required}"
TARGET_ARCH="${TARGET_ARCH:?TARGET_ARCH is required}"
YLT_COMMIT="de066540b0089818045c5434de9dfd2cef921196"
MSGPACK_VERSION="6.1.1"
GTEST_VERSION="1.15.2"
JOBS="$(nproc)"

echo "=== OS ==="
cat /etc/os-release
uname -m
echo "building target arch: ${TARGET_ARCH}"

echo "=== dnf repos ==="
rm -f /etc/yum.repos.d/*.repo
cat >/etc/yum.repos.d/openeuler-local.repo <<'EOF'
[os]
name=OpenEuler 22.03 LTS SP4 OS
baseurl=https://repo.openeuler.org/openEuler-22.03-LTS-SP4/OS/$basearch/
enabled=1
gpgcheck=0

[everything]
name=OpenEuler 22.03 LTS SP4 everything
baseurl=https://repo.openeuler.org/openEuler-22.03-LTS-SP4/everything/$basearch/
enabled=1
gpgcheck=0

[epol]
name=OpenEuler 22.03 LTS SP4 EPOL main
baseurl=https://repo.openeuler.org/openEuler-22.03-LTS-SP4/EPOL/main/$basearch/
enabled=1
gpgcheck=0

[update]
name=OpenEuler 22.03 LTS SP4 update
baseurl=https://repo.openeuler.org/openEuler-22.03-LTS-SP4/update/$basearch/
enabled=1
gpgcheck=0
EOF

dnf clean all
dnf makecache

echo "=== install build dependencies ==="
dnf install -y --nogpgcheck \
  cmake make binutils tar xz gzip curl git file which findutils \
  gcc-toolset-12-gcc gcc-toolset-12-gcc-c++ \
  libcurl-devel openssl-devel zeromq-devel yaml-cpp-devel jsoncpp-devel \
  glog-devel gflags-devel patchelf

export CC=/opt/openEuler/gcc-toolset-12/root/usr/bin/gcc
export CXX=/opt/openEuler/gcc-toolset-12/root/usr/bin/g++
"$CC" --version
"$CXX" --version
cmake --version

echo "=== install msgpack-cxx ${MSGPACK_VERSION} headers ==="
mkdir -p /tmp/msgpack-src
curl -fsSL --retry 3 -o /tmp/msgpack.tar.gz \
  "https://github.com/msgpack/msgpack-c/releases/download/cpp-${MSGPACK_VERSION}/msgpack-cxx-${MSGPACK_VERSION}.tar.gz"
tar -xzf /tmp/msgpack.tar.gz -C /tmp/msgpack-src --strip-components=1
mkdir -p /usr/local/include
cp -a /tmp/msgpack-src/include/msgpack /usr/local/include/
cp -a /tmp/msgpack-src/include/msgpack.hpp /usr/local/include/

echo "=== install yalantinglibs ${YLT_COMMIT} ==="
mkdir -p /tmp/ylt-src /tmp/ylt-build
curl -fsSL --retry 3 -o /tmp/ylt.tar.gz \
  "https://github.com/alibaba/yalantinglibs/archive/${YLT_COMMIT}.tar.gz"
tar -xzf /tmp/ylt.tar.gz -C /tmp/ylt-src --strip-components=1
cmake -S /tmp/ylt-src -B /tmp/ylt-build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX=/usr/local \
  -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_C_COMPILER="$CC"
cmake --build /tmp/ylt-build --target install -j"$JOBS"

echo "=== install googletest ${GTEST_VERSION} ==="
mkdir -p /tmp/gtest-src /tmp/gtest-build
curl -fsSL --retry 3 -o /tmp/gtest.tar.gz \
  "https://github.com/google/googletest/archive/refs/tags/v${GTEST_VERSION}.tar.gz"
tar -xzf /tmp/gtest.tar.gz -C /tmp/gtest-src --strip-components=1
cmake -S /tmp/gtest-src -B /tmp/gtest-build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX=/usr/local \
  -DBUILD_GMOCK=OFF \
  -DINSTALL_GTEST=ON \
  -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_C_COMPILER="$CC"
cmake --build /tmp/gtest-build -j"$JOBS"
cmake --install /tmp/gtest-build

echo "=== fetch Mooncake ${MOONCAKE_COMMIT} ==="
mkdir -p /src/Mooncake
curl -fsSL --retry 3 -o /tmp/mooncake.tar.gz \
  "https://codeload.github.com/kvcache-ai/Mooncake/tar.gz/${MOONCAKE_COMMIT}"
tar -xzf /tmp/mooncake.tar.gz -C /src/Mooncake --strip-components=1

echo "=== configure standalone Conductor ==="
cmake -S /src/Mooncake/mooncake-conductor -B /build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH=/usr/local \
  -DCMAKE_C_COMPILER="$CC" \
  -DCMAKE_CXX_COMPILER="$CXX" \
  -DBUILD_UNIT_TESTS=ON \
  -DWITH_CONDUCTOR_C_SHARED=ON

echo "=== build ==="
cmake --build /build -j"$JOBS"

# gcc-toolset libstdc++ is not in the default loader path; point tests at it.
TOOLSET_LIBDIR="$(dirname "$(find /opt/openEuler/gcc-toolset-12 -name 'libstdc++.so.6' | head -n1)")"
if [ -n "${TOOLSET_LIBDIR}" ] && [ -d "${TOOLSET_LIBDIR}" ]; then
  export LD_LIBRARY_PATH="${TOOLSET_LIBDIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
fi

echo "=== run unit tests ==="
ctest --test-dir /build --output-on-failure --timeout 300

echo "=== package ==="
OUT_NAME="mooncake-conductor-openeuler-22.03-sp4-${TARGET_ARCH}"
OUT="/dist/${OUT_NAME}"
rm -rf "${OUT}" "/dist/${OUT_NAME}.tar.gz"
mkdir -p "${OUT}/include" "${OUT}/conf"

cp /build/mooncake_conductor "${OUT}/mooncake_conductor"
if [ -e /build/libmooncake_conductor_client.so ]; then
  cp -a /build/libmooncake_conductor_client.so* "${OUT}/"
fi
cp -a /src/Mooncake/mooncake-conductor/include/conductor "${OUT}/include/"
cp -a /src/Mooncake/mooncake-conductor/conf/. "${OUT}/conf/"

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

# Bundle the newer gcc-toolset C++ runtime so the binary works with the
# distro's older system libstdc++/libgcc_s.
for libname in libstdc++.so.6 libgcc_s.so.1; do
  found="$(find /opt/openEuler/gcc-toolset-12 -name "${libname}" | head -n1 || true)"
  if [ -n "${found}" ] && [ -f "${found}" ]; then
    cp -L "${found}" "${OUT}/${libname}"
  fi
done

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
tar -C /dist -czf "/dist/${OUT_NAME}.tar.gz" "${OUT_NAME}"
ls -lh "/dist/${OUT_NAME}.tar.gz"
