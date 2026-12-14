# mooncake-conductor-openeuler-build

Builds the Mooncake Conductor C++ sidecar (`mooncake_conductor`) for
OpenEuler 22.03 LTS SP4 inside the official `openeuler/openeuler:22.03-lts-sp4`
container, for `x86_64` and `aarch64`.

The artifact is a tarball containing the binary, the bundled `libmooncake_conductor_client`
shared library, and every non-glibc runtime `.so` it needs. All ELF files are
patched to search `$ORIGIN`, so the folder can be copied as a unit and run
without setting `LD_LIBRARY_PATH`.
