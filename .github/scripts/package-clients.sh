#!/bin/sh
# Packages qwdtt-client for every architecture in one x86_64 SDK, run inside its container with
# the repository at /feed. The package is a prebuilt static binary, so between architectures
# only the binary and the Architecture label differ, and a per-arch SDK would add nothing.
#
# usage: package-clients.sh <bins> <out>
#   <bins>/<pkgarch>             the client binary for each architecture
#   <out>/<pkgarch>/qwdtt/       where each package lands, the layout release.yml expects

set -eu

bins=$1
out=$2

# No setup.sh, unlike gh-action-sdk: a release image already holds its SDK, and setup.sh would
# download it again from the OpenWrt mirror, which is slow and uneven under load.

# base only: the dependencies have to resolve for the package to be selectable, but NO_DEPS
# below means none of them is built.
sed -n '/ base /s,https://git.openwrt.org/openwrt/,https://github.com/openwrt/,p' feeds.conf.default > feeds.conf
echo "src-link qwdtt /feed/" >> feeds.conf
./scripts/feeds update -a
./scripts/feeds install -p qwdtt qwdtt-client
make defconfig

for bin in "$bins"/*; do
	arch=$(basename "$bin")
	cp "$bin" /feed/qwdtt-client/files/qwdtt-client
	make package/qwdtt-client/clean
	make package/qwdtt-client/compile NO_DEPS=1 PKGARCH="$arch" V=s
	mkdir -p "$out/$arch/qwdtt"
	mv bin/packages/*/qwdtt/qwdtt-client[-_]* "$out/$arch/qwdtt/"
done

find "$out" -type f | sort
