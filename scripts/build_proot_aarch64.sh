#!/usr/bin/env bash
# build_proot_aarch64.sh — bangun proot untuk Android aarch64 (dijalankan CI).
# Sumber: proot-me/proot (master) sesuai env/env.lock PROOT_BUILD_REF.
# Hasil: android/app/libs/arm64-v8a/libproot.so (dibaca RuntimePlugin dari
#        applicationInfo.nativeLibraryDir).
set -euo pipefail

PROOT_REPO_URL="https://github.com/proot-me/proot.git"
PROOT_REF="master"
OUT_DIR="android/app/libs/arm64-v8a"
WORK_DIR="${WORK_DIR:-$(pwd)/.ci-build/proot}"

# Deps build (Debian/Ubuntu runner): clang + gcc + make + git.
# talloc TIDAK dari paket — dibangun statis dari sumber samba (libtalloc.so.2
# tidak ada di Android; proot di-link -static, tanpa DT_NEEDED). libc6-dev
# disyaratkan eksplisit — menyediakan libc.a untuk -static (glibc).
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    git build-essential clang pkg-config make libc6-dev

# Klon sumber proot ( shallow, ref terkunci ).
if [ ! -d "${WORK_DIR}/.git" ]; then
    git clone --depth 1 --branch "${PROOT_REF}" "${PROOT_REPO_URL}" "${WORK_DIR}"
else
    git -C "${WORK_DIR}" fetch origin "${PROOT_REF}"
    git -C "${WORK_DIR}" checkout --force "${PROOT_REF}"
fi

# Bangun talloc statis dari sumber samba (lib/talloc + lib/replace).
SAMBA_DIR="${SAMBA_DIR:-$(pwd)/.ci-build/samba}"
if [ ! -d "${SAMBA_DIR}/lib/talloc" ]; then
    git clone --depth 1 https://github.com/samba-team/samba.git "${SAMBA_DIR}"
fi
( cd "${SAMBA_DIR}/lib/talloc" && ./configure --bundled-libraries=NONE >/dev/null )
gcc -c -O2 -D__STDC_WANT_LIB_EXT1__=1 -D_GNU_SOURCE \
    -I"${SAMBA_DIR}/lib/talloc" -I"${SAMBA_DIR}/lib" \
    -I"${SAMBA_DIR}/lib/replace" -I"${SAMBA_DIR}/lib/talloc/bin/default" \
    "${SAMBA_DIR}/lib/talloc/talloc.c" -o /tmp/talloc.o
gcc -c -O2 -D__STDC_WANT_LIB_EXT1__=1 -D_GNU_SOURCE \
    -I"${SAMBA_DIR}/lib/replace" -I"${SAMBA_DIR}/lib" \
    -I"${SAMBA_DIR}/lib/talloc/bin/default" \
    "${SAMBA_DIR}/lib/replace/replace.c" -o /tmp/replace.o
ar rcs /tmp/libtallocfull.a /tmp/talloc.o /tmp/replace.o
mkdir -p /tmp/fakepc
printf 'Name: talloc\nDescription: static\nVersion: 2.4.3\nLibs:\n' > /tmp/fakepc/talloc.pc

# Bangun hanya biner proot (bukan proot - care) dengan clang.
# WITHOUT_PYTHON=1: extension python mati (libpython tak ada di Android).
# talloc statis via LDFLAGS + "-static": biner proot STATIS penuh —
# libproot.so tidak boleh dinamis glibc (PT_INTERP /lib/ld-linux-aarch64.so.1
# tidak ada di Android → execve ENOENT); tanpa PT_INTERP & tanpa DT_NEEDED.
make -C "${WORK_DIR}/src" clean >/dev/null 2>&1 || true
PKG_CONFIG_PATH=/tmp/fakepc LDFLAGS="/tmp/libtallocfull.a -static" \
    WITHOUT_PYTHON=1 CARE=false CC=clang make -C "${WORK_DIR}/src" proot

# Verifikasi NEEDED: biner statis seharusnya tak punya section .dynamic —
# bila masih dinamis, libtalloc/libpython wajib absen (guard ELF penuh
# (machine 183 + PT_INTERP/DT_NEEDED) ada di workflow build-proot.yml).
if readelf -d "${WORK_DIR}/src/proot" | grep -E 'libtalloc|libpython'; then
    echo "ERROR: proot masih butuh library non-Android" >&2
    exit 1
fi

# Verifikasi hasil: biner proot ada dan ELF aarch64.
BIN="${WORK_DIR}/src/proot"
test -f "${BIN}"
file "${BIN}" | grep -E 'ELF.*(aarch64|ARM aarch64)'

# Salin sebagai libproot.so — Android membundel semua .so di jniLibs dir.
mkdir -p "${OUT_DIR}"
cp "${BIN}" "${OUT_DIR}/libproot.so"
chmod +x "${OUT_DIR}/libproot.so"

echo "OK: $(ls -la "${OUT_DIR}/libproot.so")"
