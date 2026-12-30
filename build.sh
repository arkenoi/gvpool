#!/bin/bash
# Builds gvpool into $GVP_BUILD and packs dist/gvpool-backend.tar.gz (for the
# template) and dist/gvpool-dom0.tar.gz.
#   sudo ./build.sh [STEP...]      backend proxy kernel gvisor root dist   [all]
#   ./build.sh lock                newer libraries for the proxy: first put new
#                                  commits into OPAM_REPO and OVERLAYS below
#
# Needs a built qtb image, whose Tor Browser runs in the sessions:
#   QTB_IMAGE   qtb-root.img      [$HOME/.cache/qtb-build/dist/qtb-root.img]
# With TOR_KERNEL=FILE, qubes-mirage-tor's qubes-tor.xen (it must have
# qtb.SocksMux), the bundle for dom0 can bring a tor qube of its own.
#
# URGENT=1 marks a release that closes a hole which is in use already: dom0
# then takes the old one out of use after three days. RELEASE_KEY=FILE signs it
# (openssl genpkey -algorithm ed25519); see dom0/gvpool-update.
#
# GVISOR=release takes gVisor's own programs as they are, without the patch.
#
# It also needs Debian or Ubuntu with: rustup, opam >= 2.3, build-essential, erofs-utils,
# zstd (for gVisor's archive), clang, lld, llvm, flex, bison, bc, lz4, libelf-dev (kernel), go >= 1.21 (gVisor), xvfb, x11-xkb-utils, xkb-data. Root is for mounting the image.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
B=${GVP_BUILD:-$HOME/.cache/gvpool-build}
QTB_IMAGE=${QTB_IMAGE:-$HOME/.cache/qtb-build/dist/qtb-root.img}
mkdir -p "$B"

GVISOR_URL=https://storage.googleapis.com/gvisor/releases/release/20261226.0/x86_64/gvisor.tar.zstd
GVISOR_SHA512=e6dac9fa577727c787cdbc8bfa720e186acd1e2a3f5c7772bacff555d5b92c1ebda102de45f68f252341e80b04f6086ae5a8ec2a8d5da84763628f833738850c

# The same gVisor, some days newer, from its Go module, for the two programs
# that gvpool builds itself with backend/gvisor/*.patch. Go checks its libraries.
GVISOR_GO=v0.0.0-20261230075105-b7ef2534a0ae
GVISOR_GO_SUM=h1:pbLan5+uNkJHhQzLWM8v84uG2ciE4DOvZE6Hur2NcLA=
GO_VERSION=go1.27.5

OPAM_REPO=git+https://github.com/ocaml/opam-repository.git#f948af8079f381218a75ceaafcf9dc62dbd87889
OVERLAYS=https://github.com/dune-universe/opam-overlays.git#393c219a4234da1b575581baf8bfa7b87869086a
OCAML=5.5.2

LINUX=6.18.71
LINUX_SHA256=d11c81147c62c5e79497a5b21c53e157cc76ffca768b677f52d8433664896536

step_backend() {
    local target=x86_64-unknown-linux-musl
    rustup target add "$target" > /dev/null 2>&1
    (cd "$HERE/backend" && CARGO_TARGET_DIR=$B/cargo cargo build --locked --release --target "$target")
}

# loader_clears_bss KERNEL: Xen's loader skips a segment without flags. Then the
# unikernel's variables start with what another qube left in that memory.
loader_clears_bss() {
    readelf -lW "$1" | awk '$1 == "LOAD" && $7 !~ /^[RWE]/ { bad = 1 } END { exit bad }' ||
        { echo "$1: nobody clears its .bss (linker script of solo5 before 0.13.1)" >&2; return 1; }
}

# proxy_tree DIR: OCaml, the mirage tool, and the proxy's sources in DIR
proxy_tree() {
    export OPAMROOT=${OPAMROOT:-$B/opam} OPAMYES=1 OPAMROOTISOK=1 OPAMSWITCH=${OPAMSWITCH:-gvpool}
    if [ ! -d "$OPAMROOT" ]; then
        opam init --disable-sandboxing --no-setup --bare "$OPAM_REPO"
        # some archives are no longer where their packages say
        opam option --global 'archive-mirrors=["https://opam.ocaml.org/cache"]'
    fi
    opam repository set-url default "$OPAM_REPO"
    if ! opam switch list -s | grep -x "$OPAMSWITCH" > /dev/null; then
        opam switch create "$OPAMSWITCH" "$OCAML"
        # mirage 4.11.2 takes solo5 below 0.13
        opam install mirage.4.11.2 opam-monorepo ocaml-solo5 solo5.0.12.1
    fi
    # solo5 0.13.1 has this change; see loader_clears_bss
    sed -i 's/^\( *bss PT_LOAD\) FLAGS(0);/\1 FLAGS(6);/' "$(opam var --switch="$OPAMSWITCH" lib)/x86_64-solo5-none-static/solo5_xen.lds"
    rm -rf "${1:?}"
    mkdir -p "$1"
    cp "$HERE"/proxy/*.ml "$1/"
    (cd "$1" && opam exec -- mirage configure -t xen --extra-repos="opam-overlays:$OVERLAYS")
}

step_lock() {
    local w=$B/lock
    proxy_tree "$w"
    (cd "$w" && opam exec -- make lock)
    cp "$w/mirage/gvp-proxy-xen.opam.locked" "$HERE/proxy/"
}

step_proxy() {
    local w=$B/proxy p
    proxy_tree "$w"
    (
        cd "$w"
        # exact versions and checksums of all libraries
        cp "$HERE/proxy/gvp-proxy-xen.opam.locked" mirage/
        opam exec -- env OPAMVAR_monorepo=opam-monorepo opam monorepo pull -l mirage/gvp-proxy-xen.opam.locked -r "$w"
        for p in "$HERE"/proxy/patches/*.patch; do patch -p1 -d duniverse < "$p"; done
        # dune's cache does not notice the changed linker script
        opam exec -- env DUNE_CACHE=disabled make build
    )
    loader_clears_bss "$w/dist/gvp-proxy.xen"
    cp "$w/dist/gvp-proxy.xen" "$B/gvp-proxy.xen"
}

# The backend's own kernel, with its first program in it; for clang, lld and
# llvm (or CLANG=-19 and the like), and what else a kernel needs.
step_kernel() {
    local o=$B/kernel src=$B/linux-$LINUX f=${LINUX_TARBALL:-$B/linux-$LINUX.tar.xz} line sym make
    [ -e "$f" ] || curl -fsS -o "$f" "https://cdn.kernel.org/pub/linux/kernel/v${LINUX%%.*}.x/linux-$LINUX.tar.xz"
    echo "$LINUX_SHA256  $f" | sha256sum -c --quiet
    [ -e "$src/Makefile" ] || { mkdir -p "$src"; tar -C "$src" --strip-components=1 -xf "$f"; }
    mkdir -p "$o"
    make=(make -C "$src" O="$o" ARCH=x86_64 LLVM="${CLANG:-1}" RUSTC=unused BINDGEN=unused PAHOLE=unused
        KBUILD_BUILD_USER=gvpool KBUILD_BUILD_HOST=gvpool KBUILD_BUILD_TIMESTAMP=2026-01-01)
    install -m 0755 "$B/cargo/x86_64-unknown-linux-musl/release/gvp-boot" "$o/first"
    printf '%s\n' "dir /dev 0755 0 0" "nod /dev/console 0600 0 0 c 5 1" "file /init $o/first 0755 0 0" > "$o/first.list"
    { grep -v '^##' "$HERE/kernel/config"; echo "CONFIG_INITRAMFS_SOURCE=\"$o/first.list\""; } > "$o/wanted"
    "${make[@]}" -s KCONFIG_ALLCONFIG="$o/wanted" allnoconfig
    # what does not hold: a name that is gone, or something else that is missing
    line=$(grep -E '^(CONFIG_|# CONFIG_.* is not set)' "$o/wanted" | while read -r line; do
        sym=$(grep -o 'CONFIG_[A-Z0-9_a-z]*' <<< "$line" | head -n 1)
        case $line in
            '#'*) ! grep -q "^$sym=" "$o/.config" || echo "$sym is on" ;;
            *) grep -qxF -- "$line" "$o/.config" || echo "$line is not" ;;
        esac
    done)
    [ -z "$line" ] || { echo "kernel/config: $line" >&2; return 1; }
    [ -z "${CONFIG_ONLY:-}" ] || return 0
    "${make[@]}" -s -j"$(nproc)" vmlinux
    "llvm-objcopy${CLANG:-}" --strip-all "$o/vmlinux" "$B/vmlinuz"
    readelf -nW "$B/vmlinuz" | grep -q Xen || { echo "the kernel lacks the entry that Xen starts" >&2; return 1; }
}

step_gvisor() {
    [ -e "$B/gvisor.tar.zstd" ] || curl -fsS -o "$B/gvisor.tar.zstd" "$GVISOR_URL"
    echo "$GVISOR_SHA512  $B/gvisor.tar.zstd" | sha512sum -c --quiet
    rm -rf "$B/gvisor"
    mkdir "$B/gvisor"
    tar --zstd -C "$B/gvisor" -xf "$B/gvisor.tar.zstd"
    # for checkpoints, networks and statistics, which gvpool has not
    rm "$B"/gvisor/gvisor-bin/{checkpointgofer,runsc-netgofer,runsc-metric-server}
    [ "${GVISOR:-own}" = own ] || return 0
    local m src=$B/gvisor-src v=gvisor.dev/gvisor/runsc/version.version p
    export GOTOOLCHAIN=$GO_VERSION GOFLAGS=-trimpath CGO_ENABLED=0 GOOS=linux GOARCH=amd64
    m=$(cd / && go mod download -json "gvisor.dev/gvisor@$GVISOR_GO")
    grep -qF "\"Sum\": \"$GVISOR_GO_SUM\"" <<< "$m" || { echo "gVisor's module is not the one that is meant" >&2; return 1; }
    [ ! -e "$src" ] || rm -rf "$src"
    cp -r --no-preserve=mode "$(sed -n 's/.*"Dir": "\(.*\)".*/\1/p' <<< "$m")" "$src"
    for p in "$HERE"/backend/gvisor/*.patch; do patch -s -p1 -d "$src" < "$p"; done
    (
        cd "$src"
        go build -ldflags "-s -w -X $v=$GVISOR_GO-gvpool" -o "$B/gvisor/runsc" ./runsc
        go build -ldflags "-s -w -X $v=$GVISOR_GO-gvpool" -o "$B/gvisor/gvisor-bin/gvisor_sentry" ./runsc/cmd/sentry
    )
}

# What a session has besides the browser: an X server with its libraries, in
# a directory of its own, gvp-inner, and templates of the directories that the
# browser writes to. See PRIVATE in backend/daemon/src/session.rs.
step_root() {
    local l=$B/layer m=$B/image f lib
    rm -rf "${l:?}"
    mkdir -p "$l"/gvp/{bin,lib} "$l/run"
    for f in Xvfb xkbcomp setxkbmap; do
        install -m 0755 "$(command -v "$f")" "$l/gvp/bin/"
        ldd "$l/gvp/bin/$f" | grep -o '/[^ ]*' | while read -r lib; do cp -L "$lib" "$l/gvp/lib/"; done
    done
    cp -rL /usr/share/X11/xkb "$l/gvp/xkb"
    install -m 0755 "$B/cargo/x86_64-unknown-linux-musl/release/gvp-inner" "$l/gvp/bin/"
    mkdir -p "$m" "$l/gvp/private"
    mount -o loop,ro "$QTB_IMAGE" "$m"
    trap 'umount "$B/image"' EXIT
    cp -a "$m/home/user" "$l/gvp/private/home"
    cp -a "$m/opt/tor-browser/Browser/TorBrowser/Data" "$l/gvp/private/data"
    sed -n 's/^.*"version" *: *"\([0-9][0-9a-z.]*\)".*$/\1/p' "$m/opt/tor-browser/Browser/tbb_version.json" > "$B/browser-version"
    umount "$m"
    trap - EXIT
    [ -s "$B/browser-version" ] || { echo "$QTB_IMAGE: the browser does not tell its version" >&2; return 1; }
    # The home page searches through the search engine's .onion site, which
    # its button Onionize changes; and no compiler for scripts in the process
    # that has the browser's own rights.
    f=$l/gvp/private/data/Browser/profile.default/prefs.js
    [ -s "$f" ] || { echo "$QTB_IMAGE: the browser has no profile at the place for its settings" >&2; return 1; }
    printf 'user_pref("%s", true);\n' torbrowser.homepage.search.onionize javascript.options.main_process_disable_jit >> "$f"
    chown -R 0:0 "$l/gvp/private"
    chmod -R u=rwX,go=rX "$l/gvp/private"
    # one file, which gVisor reads itself; it cannot read a compressed one
    mkdir -p "$B/root"
    mount -o loop,ro "$QTB_IMAGE" "$m"
    trap 'umount "$B/root" "$B/image" 2>/dev/null || true' EXIT
    mount -t overlay overlay -o "ro,lowerdir=$l:$m" "$B/root"
    rm -f "$B/root.erofs"
    mkfs.erofs --quiet "$B/root.erofs" "$B/root"
    umount "$B/root" "$m"
    trap - EXIT
}

step_dist() {
    local d=$B/dist w=$B/bundle n=gvpool-backend
    rm -rf "${w:?}"
    mkdir -p "$d" "$w/$n/lib" "$w/dom0/vm-kernels/gvp-proxy"

    install -m 0755 "$HERE/backend/install.sh" "$w/$n/"
    install -m 0644 "$HERE/backend/qubes/gvpool.service" "$HERE/backend/qubes/gvpool-clock.timer" "$HERE/backend/qubes/"tor-browser{,-safer}.desktop "$HERE/backend/qubes/fata-morgana.svg" "$w/$n/"
    cp -r "$HERE/backend/qubes/rpc-config" "$w/$n/"
    install -m 0755 "$HERE/backend/qubes/gvpool-start" "$B/cargo/x86_64-unknown-linux-musl/release/gvpoold" "$B/gvisor/runsc" "$w/$n/lib/"
    cp -r "$B/gvisor/gvisor-bin" "$w/$n/lib/"
    install -m 0644 "$B/root.erofs" "$w/$n/lib/"
    tar -C "$w" --numeric-owner -cf - "$n" | gzip > "$d/gvpool-backend.tar.gz"

    install -m 0644 "$B/gvp-proxy.xen" "$w/dom0/vm-kernels/gvp-proxy/vmlinuz"
    if [ -n "${TOR_KERNEL:-}" ]; then
        loader_clears_bss "$TOR_KERNEL"
        # a string of its handshake with onion services
        grep -q tor-hs-ntor-curve25519-sha3-256-1 "$TOR_KERNEL" ||
            { echo "$TOR_KERNEL: this image cannot open onion sites; build it from main of qubes-mirage-tor" >&2; return 1; }
        install -D -m 0644 "$TOR_KERNEL" "$w/dom0/vm-kernels/gvp-tor/vmlinuz"
    fi
    if [ -e "$B/vmlinuz" ]; then
        install -D -m 0644 "$B/vmlinuz" "$w/dom0/vm-kernels/gvp-backend/vmlinuz"
        echo "$LINUX" > "$w/dom0/vm-kernels/gvp-backend/version"
        # Qubes puts the qube's own options right behind the first ones
        echo "root=/dev/mapper/dmroot ro console=hvc0 quiet clocksource=tsc swiotlb=noforce xen_privcmd.unrestricted xen_gntalloc.limit=1073741824 page_alloc.shuffle=1 " > "$w/dom0/vm-kernels/gvp-backend/default-kernelopts-common.txt"
        echo > "$w/dom0/vm-kernels/gvp-backend/default-kernelopts-nopci.txt"
    fi
    cp "$HERE"/dom0/* "$w/dom0/"
    printf 'fata-morgana 1\nnumber %s\nbrowser %s\nbuilt %s\nurgent %s\n' "$(date -u +%Y%m%d%H)" "$(cat "$B/browser-version")" "$(date -u +%F)" "${URGENT:-0}" > "$w/dom0/RELEASE"
    # shellcheck disable=SC2094
    (cd "$w/dom0" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
    tar -C "$w" --owner=0 --group=0 --transform 's,^dom0,gvpool-dom0,' -czf "$d/gvpool-dom0.tar.gz" dom0
    (cd "$d" && sha256sum gvpool-*.tar.* | tee SHA256SUMS)
    # what dom0's gvpool-update reads
    {
        cat "$w/dom0/RELEASE"
        for n in dom0 backend; do echo "$n $(sha256sum < "$d/gvpool-$n.tar.gz" | cut -d' ' -f1) $(stat -c %s "$d/gvpool-$n.tar.gz")"; done
    } > "$d/release.txt"
    rm -f "$d/release.txt.sig"
    [ -z "${RELEASE_KEY:-}" ] || openssl pkeyutl -sign -rawin -inkey "$RELEASE_KEY" -in "$d/release.txt" -out "$d/release.txt.sig"
}

ALL=(backend proxy kernel gvisor root dist)
[ $# -gt 0 ] || set -- "${ALL[@]}"
for s in "$@"; do
    [[ " ${ALL[*]} lock " == *" $s "* ]] || { sed -n '2,12s/^# \{0,1\}//p' "$0" >&2; exit 2; }
done
for s in "$@"; do
    echo "== $s"
    "step_$s"
done
