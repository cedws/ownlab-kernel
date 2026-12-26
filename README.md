# ownlab-kernel

A minimal Linux kernel for [ownlab](https://github.com/cedws/ownlab)'s
container microVMs, built for `x86_64` and `aarch64`.

ownlab boots every container in a `cloud-hypervisor` microVM and needs a guest
kernel to do it (full VMs boot their own image's kernel and don't use this).
This kernel has exactly what ownlab's guest init and nested container engines
use, all built in, and nothing else:

- cloud-hypervisor's virtio-pci machine: block, network, console, vsock, RNG,
  balloon (free page reporting), virtio-mem (live memory resize), pvpanic, and
  the serial console and RTC (8250 and CMOS on `x86_64`, PL011 and PL031 on
  `aarch64`). On `x86_64` it boots through the PVH entry point, with ACPI for
  CPU hotplug and power off.
- The root filesystem: erofs, ext4, overlayfs, tmpfs, and FUSE.
- Landlock, for programs that sandbox themselves.
- Namespaces, cgroup v2 controllers, seccomp, and BPF, for workloads and for
  container engines inside a guest (`nested_containers`).
- For those engines: bridges, veth, macvlan, ipvlan, tun, and netfilter
  (nftables, plus iptables over nftables and legacy iptables, NAT, conntrack,
  ipset).

There is no module support, so ownlab's `kernel_modules` setting is not needed.

## Using it

Download the kernel for your architecture from the
[latest release](https://github.com/cedws/ownlab-kernel/releases/latest),
check it against `SHA256SUMS`, and point ownlab's `config.toml` at it:

```toml
kernel = "/path/to/vmlinux-x86_64"   # or Image-aarch64
```

cloud-hypervisor boots uncompressed kernels: an ELF `vmlinux` on `x86_64` and
an `Image` on `aarch64`. Neither is a compressed `vmlinuz`/`bzImage`.

## Building

```sh
./build.sh            # this machine's architecture
./build.sh aarch64    # or name one; set CROSS_COMPILE to cross-compile
./smoke-test.sh       # boot it under cloud-hypervisor (needs /dev/kvm)
```

Build dependencies: `make`, a C compiler, `flex`, `bison`, `bc`, `perl`, and
`libelf` (for `x86_64`). `build.sh` downloads the kernel release pinned in
`kernel.conf`, checks its SHA-256, and configures it from `allnoconfig` plus
`config/common.config` and `config/<arch>.config`. Then it **checks that every
requested option took effect**: Kconfig silently drops an option whose
dependencies aren't met or that a new release renamed, and the build fails
instead. Results land in `out/`, with the full `.config` next to the kernel.

`smoke-test.sh` boots the kernel with ownlab's kernel command line and devices,
using `test/init.c` as init. The init checks that the filesystems, virtio
drivers, vsock, netfilter, namespaces and RTC are there, then powers off.

## Changing the configuration

Add options to `config/common.config`, or to the architecture's file when only
one architecture needs them, and say why in a comment. If an option doesn't
take effect, `build.sh` prints what it got instead. The fix is usually to
enable the menu or option it depends on (see its `Kconfig`).

To move to a new kernel release, update `KERNEL_VERSION` and `KERNEL_SHA256` in
`kernel.conf` (from `sha256sums.asc` on kernel.org) and run both scripts.

## Releases

CI builds both architectures natively and boots each one under
cloud-hypervisor on every push and pull request. When the runner has no
`/dev/kvm`, CI says so in a warning and only builds that architecture. Pushing a
tag `v<KERNEL_VERSION>` (or `v<KERNEL_VERSION>-<N>` for a rebuild of the same
kernel with a different configuration) publishes a release with the kernels,
their configurations, and `SHA256SUMS`:

```sh
git tag v6.18.71 && git push origin v6.18.71
```

Every action in the workflows is pinned to a full commit SHA, and Dependabot
proposes updates.

## License

The scripts and configuration in this repository are available under the MIT
or Apache-2.0 license, at your option. The kernels built from them are Linux,
under GPL-2.0; their source is the kernel.org release named in `kernel.conf`,
unmodified.
