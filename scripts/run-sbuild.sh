#!/usr/bin/env bash
set -euo pipefail
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

dsc=""
artifact_dir=""
host_arch=native
while (($#)); do
	case "$1" in
		--dsc) dsc="$2"; shift 2 ;;
		--artifact-dir) artifact_dir="$2"; shift 2 ;;
		--host-arch) host_arch="$2"; shift 2 ;;
		*) die "unknown argument: $1" ;;
	esac
done
[[ -f "$dsc" && -n "$artifact_dir" ]] || die "--dsc and --artifact-dir are required"
dsc=$(realpath -e "$dsc")
artifact_dir=$(realpath -m "$artifact_dir")
source_dir=$(dirname -- "$dsc")
build_dir="$source_dir/sbuild-out"
suite=${SBUILD_SUITE:-trixie}
[[ "$suite" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || die "invalid suite"
arch=$(dpkg --print-architecture)
[[ "$host_arch" != native ]] || host_arch="$arch"
[[ "$host_arch" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid host architecture"
chroot="$HOME/.cache/sbuild/$suite-$arch.tar"
mkdir -p "$build_dir" "$artifact_dir" "$(dirname -- "$chroot")"

# Always retain source files and logs, including failed sbuild runs. dpkg's
# filenames already omit epochs; never use the changelog version as a filename.
collect_artifacts() {
	local file name
	shopt -s nullglob globstar
	for file in "$source_dir"/*.dsc "$source_dir"/*.tar.* \
		"$build_dir"/**/*.deb "$build_dir"/**/*.udeb \
		"$build_dir"/**/*.changes "$build_dir"/**/*.buildinfo "$build_dir"/**/*.build; do
		[[ -f "$file" ]] || continue
		name=${file##*/}
		# sbuild timestamped logs contain colons, rejected by upload-artifact.
		cp -L --preserve=mode,timestamps "$file" "$artifact_dir/${name//:/-}"
	done
}
trap collect_artifacts EXIT

getsubids "$(id -un)" >/dev/null
getsubids -g "$(id -un)" >/dev/null
# Ubuntu's archive keyring can predate the target Debian release. Fetch the
# current Debian keyring over HTTPS rather than disabling signature validation.
keyring_dir=$(mktemp -d)
index=https://deb.debian.org/debian/pool/main/d/debian-archive-keyring/
package=$(curl -fsSL "$index" | grep -oE 'debian-archive-keyring_[^"<>]+_all\.deb' | sort -uV | tail -n 1)
[[ -n "$package" ]] || die "cannot locate Debian archive keyring"
curl -fsSL "$index$package" -o "$keyring_dir/keyring.deb"
dpkg-deb -x "$keyring_dir/keyring.deb" "$keyring_dir"
# sbuild's apt resolver cannot map Architecture:all build dependencies
# (e.g. rust-src) to the cross-build target arch. The chroot's apt sources
# only fetch riscv64+amd64 Packages, never all. Fix: download rust-src.deb
# pinned to the dist rustc version, copy it into the chroot via a setup
# hook, and install it with chroot dpkg -i in a customize hook.
rustc_ver=$(curl -fsSL "http://deb.debian.org/debian/dists/$suite/main/binary-amd64/Packages.gz" \
	| gunzip | grep -A2 "^Package: rustc$" | grep "^Version:" | awk '{print $2}')
[[ -n "$rustc_ver" ]] || die "cannot locate rustc version in $suite"
rust_src_deb="rust-src_${rustc_ver}_all.deb"
curl -fsSL "http://deb.debian.org/debian/pool/main/r/rustc/$rust_src_deb" \
	-o "$keyring_dir/rust-src.deb"

# Create a local apt repo on the host with rust-src.deb so sbuild's apt
# resolver can find rust-src:riscv64 in the package lists.
local_repo="$keyring_dir/local-repo"
mkdir -p "$local_repo"
cp "$keyring_dir/rust-src.deb" "$local_repo/"
# Generate Packages file using dpkg-scanpackages (available on host)
( cd "$local_repo" && dpkg-scanpackages . > Packages )
[[ -s "$local_repo/Packages" ]] || die "dpkg-scanpackages failed to create Packages file"
gzip -kf "$local_repo/Packages"

hook_dir=$(mktemp -d)
chmod 755 "$hook_dir"
# Setup hook: copy rust-src.deb + local repo into the chroot.
cat > "$hook_dir/setup10.sh" << HOOK
#!/bin/sh
set -e
chroot_dir="\$1"
echo "setup10: chroot_dir=\$chroot_dir" >&2
echo "setup10: local_repo=$local_repo" >&2
ls -la "$local_repo/" >&2
# Copy the .deb into the chroot
cp "$keyring_dir/rust-src.deb" "\$chroot_dir/rust-src.deb"
# Copy the local apt repo into the chroot
mkdir -p "\$chroot_dir/local-repo"
cp "$local_repo"/* "\$chroot_dir/local-repo/"
echo "setup10: copied files:" >&2
ls -la "\$chroot_dir/local-repo/" >&2
# Add the local repo to apt sources
mkdir -p "\$chroot_dir/etc/apt/sources.list.d"
echo "deb [trusted=yes] file:///local-repo ./" > "\$chroot_dir/etc/apt/sources.list.d/local.list"
HOOK
chmod 755 "$hook_dir/setup10.sh"
# Customize hook: install rust-src inside the chroot (runs on host, after apt).
cat > "$hook_dir/customize10.sh" << HOOK
#!/bin/sh
set -e
chroot_dir="\$1"
if [ -f "\$chroot_dir/rust-src.deb" ]; then
	chroot "\$chroot_dir" dpkg -i /rust-src.deb
	rm -f "\$chroot_dir/rust-src.deb"
fi
HOOK
chmod 755 "$hook_dir/customize10.sh"

mmdebstrap --variant=buildd --keyring "$keyring_dir/usr/share/keyrings/debian-archive-keyring.gpg" \
	--hook-dir="$hook_dir" \
	"$suite" "$chroot" http://deb.debian.org/debian

# Keep the chroot native; --arch would set BOTH build and host architectures.
# Cross builds default to arch-any only in sbuild. Explicit --arch-all also
# produces the kernel's linux-source package in this same invocation (-b),
# retaining separate -arch/-indep debhelper targets and their build dependencies.
# A PTY avoids sbuild/unshare terminal issues on hosted Ubuntu and under act.
printf -v command '%q ' sbuild --batch --chroot-mode=unshare --chroot "$chroot" \
	--dist "$suite" --build "$arch" --host "$host_arch" --arch-all --build-dir "$build_dir" \
	--no-run-lintian --no-run-autopkgtest --no-run-piuparts "$dsc"
script -qefc "$command" /dev/null
shopt -s nullglob globstar
binaries=("$build_dir"/**/*.deb)
((${#binaries[@]})) || die "sbuild produced no .deb files"
