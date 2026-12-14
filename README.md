# mooncake-conductor-openeuler-build

Builds the Mooncake Conductor C++ sidecar (`mooncake_conductor`) for OpenEuler 22.03 LTS SP4 targets from GitHub's Ubuntu x86_64 and ARM64 runners.

The artifact is a `.tar.zst` containing the binary, `libmooncake_conductor_client.so`, headers, config examples, the systemd unit, the deployment guide, and every non-glibc runtime `.so` the binary needs. All ELF files are patched to search `$ORIGIN`, so the folder can be copied as a unit and run without setting `LD_LIBRARY_PATH`.

Deployment guide: [docs/systemd-deployment.md](docs/systemd-deployment.md).
