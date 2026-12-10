#!/usr/bin/env bash
# Boot a built kernel under cloud-hypervisor the way ownlab does (same
# command line and devices) with test/init.c as init, and check that it
# reports what ownlab needs and powers off.
#
#   ./smoke-test.sh [x86_64|aarch64]   (default: this machine's)
#
# Needs /dev/kvm, a C compiler that can link statically, and
# cloud-hypervisor on PATH (or in $CLOUD_HYPERVISOR).
set -euo pipefail

root=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=kernel.conf
source "$root/kernel.conf"

arch=${1:-$(uname -m)}
case "$arch" in
x86_64)
	kernel="$root/out/vmlinux-x86_64"
	cmdline="console=ttyS0 reboot=k panic=-1 rootfstype=ramfs cma=0 memhp_default_state=online"
	;;
aarch64 | arm64)
	arch=aarch64
	kernel="$root/out/Image-aarch64"
	cmdline="console=ttyAMA0 panic=-1 rootfstype=ramfs cma=0"
	;;
*)
	echo "unsupported architecture: $arch" >&2
	exit 2
	;;
esac
ch=${CLOUD_HYPERVISOR:-cloud-hypervisor}

# The test's network device is a tap, which needs CAP_NET_ADMIN: without
# root, run in a user and network namespace of our own.
if [ "$(id -u)" -ne 0 ] && [ -z "${SMOKE_IN_NAMESPACE:-}" ]; then
	SMOKE_IN_NAMESPACE=1 exec unshare --user --map-root-user --net "$0" "$arch"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# An initramfs with the test init and a console node, built without root by
# the kernel's own gen_init_cpio.
${CC:-cc} -static -Os -o "$work/init" "$root/test/init.c"
${HOSTCC:-cc} -o "$work/gen_init_cpio" "$root/build/linux-$KERNEL_VERSION/usr/gen_init_cpio.c"
cat >"$work/initramfs.list" <<LIST
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
file /init $work/init 0755 0 0
LIST
"$work/gen_init_cpio" "$work/initramfs.list" >"$work/initramfs.cpio"
truncate -s 64M "$work/disk.img"

timeout 120 "$ch" \
	--kernel "$kernel" \
	--initramfs "$work/initramfs.cpio" \
	--cmdline "$cmdline" \
	--cpus boot=2 \
	--memory size=512M,hotplug_method=virtio-mem,hotplug_size=512M \
	--disk path="$work/disk.img",image_type=raw \
	--net tap=,mac=12:34:56:78:9a:bc \
	--vsock cid=3,socket="$work/vsock.sock" \
	--balloon size=0,free_page_reporting=on \
	--rng src=/dev/urandom \
	--pvpanic \
	--serial file="$work/serial.log" \
	--console file="$work/console.log" ||
	{
		status=$?
		cat "$work/serial.log" 2>/dev/null || true
		echo "cloud-hypervisor exited with $status" >&2
		exit 1
	}

cat "$work/serial.log"
grep -q "^SMOKE: PASS" "$work/serial.log"
