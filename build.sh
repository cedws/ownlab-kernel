#!/usr/bin/env bash
# Build the ownlab guest kernel for one architecture.
#
#   ./build.sh [x86_64|aarch64]     (default: this machine's)
#
# Downloads and verifies the kernel release pinned in kernel.conf, configures
# it from allnoconfig plus config/common.config and config/<arch>.config,
# checks that every requested option took effect, and builds. Results go to
# out/: vmlinux-x86_64 or Image-aarch64 (what cloud-hypervisor boots), and
# config-<arch>.
#
# Cross-compiling works by setting CROSS_COMPILE, e.g.
# CROSS_COMPILE=x86_64-linux-gnu- ./build.sh x86_64
set -euo pipefail

root=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=kernel.conf
source "$root/kernel.conf"

arch=${1:-$(uname -m)}
case "$arch" in
x86_64) karch=x86_64 target=vmlinux image=vmlinux out_name=vmlinux-x86_64 ;;
aarch64 | arm64) arch=aarch64 karch=arm64 target=Image image=arch/arm64/boot/Image out_name=Image-aarch64 ;;
*)
	echo "unsupported architecture: $arch (want x86_64 or aarch64)" >&2
	exit 2
	;;
esac

build="$root/build"
src="$build/linux-$KERNEL_VERSION"
obj="$build/obj-$arch"
out="$root/out"
mkdir -p "$build" "$obj" "$out"

# --- Source ----------------------------------------------------------------
tarball="$build/linux-$KERNEL_VERSION.tar.xz"
if ! echo "$KERNEL_SHA256  $tarball" | sha256sum --check --status 2>/dev/null; then
	major=${KERNEL_VERSION%%.*}
	curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$tarball.part" \
		"https://cdn.kernel.org/pub/linux/kernel/v$major.x/linux-$KERNEL_VERSION.tar.xz"
	mv "$tarball.part" "$tarball"
	echo "$KERNEL_SHA256  $tarball" | sha256sum --check
fi
if [ ! -f "$src/Makefile" ]; then
	rm -rf "$src.part"
	mkdir -p "$src.part"
	tar -xJf "$tarball" -C "$src.part" --strip-components=1
	mv "$src.part" "$src"
fi

# --- Reproducibility -------------------------------------------------------
export KBUILD_BUILD_TIMESTAMP="1970-01-01 00:00:00 UTC"
export KBUILD_BUILD_USER=ownlab
export KBUILD_BUILD_HOST=ownlab-kernel
export KBUILD_BUILD_VERSION=1

make_args=(-C "$src" O="$obj" ARCH="$karch")
if [ -n "${CROSS_COMPILE:-}" ]; then
	make_args+=(CROSS_COMPILE="$CROSS_COMPILE")
fi

# --- Configure -------------------------------------------------------------
fragment="$obj/fragment.config"
cat "$root/config/common.config" "$root/config/$arch.config" >"$fragment"
make "${make_args[@]}" KCONFIG_ALLCONFIG="$fragment" allnoconfig >/dev/null

# Every option the fragments ask for must be in the result: Kconfig drops
# options whose dependencies aren't met, or that no longer exist, silently.
missing=0
while IFS= read -r line; do
	case "$line" in
	CONFIG_*=*)
		if ! grep -qxF -- "$line" "$obj/.config"; then
			got=$(grep -E "^(# )?${line%%=*}[= ]" "$obj/.config" || echo "absent")
			echo "config: wanted $line, got: $got" >&2
			missing=1
		fi
		;;
	"# CONFIG_"*" is not set")
		opt=${line#\# }
		opt=${opt%% *}
		if grep -qE "^$opt=" "$obj/.config"; then
			echo "config: wanted $opt unset, got: $(grep -E "^$opt=" "$obj/.config")" >&2
			missing=1
		fi
		;;
	esac
done <"$fragment"
# allnoconfig also turns off each CPU mitigation, whatever CPU_MITIGATIONS says.
# (SLS is off by default.)
if off=$(grep -E '^# CONFIG_MITIGATION_.* is not set' "$obj/.config" | grep -v MITIGATION_SLS); then
	echo "config: mitigations that are off: $off" >&2
	missing=1
fi
if [ "$missing" -ne 0 ]; then
	echo "config: the options above did not take effect; fix config/*.config" >&2
	exit 1
fi

# --- Build -----------------------------------------------------------------
make "${make_args[@]}" -j"$(nproc)" "$target"

cp "$obj/$image" "$out/$out_name"
if [ "$arch" = x86_64 ]; then
	# Symbols only; the PVH note and loadable segments stay.
	"${CROSS_COMPILE:-}strip" --strip-all "$out/$out_name"
fi
cp "$obj/.config" "$out/config-$arch"
echo "built $out/$out_name ($(du -h "$out/$out_name" | cut -f1))"
