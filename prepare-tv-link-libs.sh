#!/usr/bin/env bash
# Prepare the six shared libraries needed by the Tizen 5.0 engine linker.
# Usage: DEPS=/opt/tizen-deps BPD=/opt/backport-deps ./prepare-tv-link-libs.sh [output-directory]
# Run on Linux after fetch-tizen-sources.sh and fetch-backport-deps.sh, with network access.
# The output is a build-only tv-libs directory to mount read-only for offline builds.
set -euo pipefail

DEPS=$(realpath "${DEPS:-./tizen-deps}")
BPD=$(realpath "${BPD:-./backport-deps}")
OUT=$(realpath -ms "${1:-./tv-libs}")
CROSS=$DEPS/toolchain/data/tools/arm-linux-gnueabi-gcc-6.2/bin/arm-linux-gnueabi-
SYSROOT=$DEPS/sysroot
GCC=${CROSS}gcc
READELF=${CROSS}readelf
ARCH=(-mcpu=cortex-a53 -mfpu=neon-vfpv4 -mfloat-abi=softfp)
JOBS=${JOBS:-4}

if [[ -e $OUT || -L $OUT ]]; then
  echo "Output already exists: $OUT. Choose a new directory." >&2
  exit 1
fi
[[ -x $GCC && -d $SYSROOT/usr/include && -f $BPD/openssl102/Configure ]] || {
  echo "Run fetch-tizen-sources.sh and fetch-backport-deps.sh first." >&2
  exit 1
}
grep -q 'OpenSSL 1\.0\.2o ' "$BPD/openssl102/crypto/opensslv.h" || {
  echo "Expected OpenSSL 1.0.2o sources in $BPD/openssl102" >&2
  exit 1
}

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
TVL=$WORK/tv-libs/usr/lib
mkdir -p "$TVL" "$WORK/rpm"

# These are the public Tizen 5.0 ARM runtime packages, with the SONAME
# files copied out of the extracted RPM rather than symlinks into the sysroot.
RPM_URL=https://download.tizen.org/snapshots/TIZEN/Tizen-5.0/Tizen-5.0-Unified/latest/repos/standard/packages/armv7l
echo "== Ecore (Tizen 5.0 public RPMs)"
for rpm in ecore-core-1.21.0-0.armv7l.rpm ecore-wl2-1.21.0-0.armv7l.rpm; do
  curl -fsSL --retry 3 "$RPM_URL/$rpm" -o "$WORK/$rpm"
  bsdtar -xf "$WORK/$rpm" -C "$WORK/rpm"
done
cp -L "$WORK/rpm/usr/lib/libecore.so.1" "$WORK/rpm/usr/lib/libecore_wl2.so.1" "$TVL/"

# A link-only ESPlusPlayer ELF with the SONAME provided by the TV OS.
# Its symbols are the calls used by the engine. A trap instruction ensures
# accidental runtime use cannot appear to succeed. Never package this file.
echo "== ESPlusPlayer (link-only)"
cat > "$WORK/esplus.s" <<'EOF'
.syntax unified
.arm
.text
.macro exported name
.global \name
.type \name,%function
\name:
  udf #0
.size \name, .-\name
.endm
exported esplusplayer_add_video_stream_info
exported esplusplayer_add_audio_stream_info
exported esplusplayer_close
exported esplusplayer_create
exported esplusplayer_get_playing_time
exported esplusplayer_get_state
exported esplusplayer_open
exported esplusplayer_prepare_async
exported esplusplayer_seek
exported esplusplayer_set_buffer_status_cb
exported esplusplayer_set_display_mode
exported esplusplayer_set_ecore_display
exported esplusplayer_set_error_cb
exported esplusplayer_set_prepare_async_done_cb
exported esplusplayer_set_ready_to_prepare_cb
exported esplusplayer_set_resource_conflicted_cb
exported esplusplayer_set_seek_done_cb
exported esplusplayer_start
exported esplusplayer_stop
exported esplusplayer_submit_packet
.section .note.GNU-stack,"",%progbits
EOF
"$GCC" --sysroot="$SYSROOT" "${ARCH[@]}" -nostdlib -shared \
  -Wl,-soname,libesplusplayer.so "$WORK/esplus.s" -o "$TVL/libesplusplayer.so"

# The public OpenSSL RPM requires OPENSSL_* symbol versions that the
# Samsung TV library does not provide. Match the versioning of the TV's
# OpenSSL 1.0.2o and build curl 7.59.0 against that OpenSSL.
echo "== OpenSSL 1.0.2o"
cp -a "$BPD/openssl102" "$WORK/openssl"
(
  cd "$WORK/openssl"
  ./Configure linux-generic32 shared no-asm no-krb5 no-zlib \
    --cross-compile-prefix="$CROSS" --sysroot="$SYSROOT" "${ARCH[@]}"
  # The old OpenSSL makefiles can race when linking libcrypto in parallel.
  make -j1 build_libs
)
cp -L "$WORK/openssl/libcrypto.so.1.0.0" "$WORK/openssl/libssl.so.1.0.0" "$TVL/"

echo "== curl 7.59.0"
# The release archive includes configure, unlike the git checkout used for headers.
curl -fsSL --retry 3 https://curl.se/download/curl-7.59.0.tar.xz -o "$WORK/curl.tar.xz"
echo "e44eaabdf916407585bf5c7939ff1161e6242b6b015d3f2f5b758b2a330461fc  $WORK/curl.tar.xz" | sha256sum -c -
tar -xJf "$WORK/curl.tar.xz" -C "$WORK"
mkdir -p "$WORK/ossl-prefix/lib"
ln -s "$WORK/openssl/include" "$WORK/ossl-prefix/include"
for library in libcrypto.so libcrypto.so.1.0.0 libssl.so libssl.so.1.0.0; do
  ln -s "$WORK/openssl/$library" "$WORK/ossl-prefix/lib/$library"
done
(
  cd "$WORK/curl-7.59.0"
  CC="$GCC" CPP="$GCC --sysroot=$SYSROOT ${ARCH[*]} -E" \
    AR="${CROSS}ar" RANLIB="${CROSS}ranlib" NM="${CROSS}nm" STRIP="${CROSS}strip" \
    CFLAGS="--sysroot=$SYSROOT ${ARCH[*]} -O2" \
    CPPFLAGS="-I$WORK/openssl/include" LDFLAGS="--sysroot=$SYSROOT -L$WORK/openssl" \
    ./configure --host=arm-linux-gnueabi --enable-shared --disable-static \
      --enable-versioned-symbols --with-ssl="$WORK/ossl-prefix" \
      --disable-threaded-resolver --without-libidn2 --without-libpsl \
      --without-zlib --without-nghttp2 --without-librtmp --without-libssh2
  make -C lib -j"$JOBS"
)
cp -L "$WORK/curl-7.59.0/lib/.libs/libcurl.so.4" "$TVL/"

echo "== Verify link libraries"
for library in libesplusplayer.so libecore_wl2.so.1 libecore.so.1 \
               libssl.so.1.0.0 libcrypto.so.1.0.0 libcurl.so.4; do
  "$READELF" -h "$TVL/$library" | grep -q 'Machine:.*ARM'
  "$READELF" -d "$TVL/$library" | grep 'SONAME' | grep -F "[$library]" >/dev/null
done
for library in libssl.so.1.0.0 libcrypto.so.1.0.0 libcurl.so.4; do
  versions=$("$READELF" -V "$TVL/$library")
  if [[ $versions == *OPENSSL_1.0.* ]]; then
    echo "Unexpected versioned OpenSSL symbols in $library" >&2
    exit 1
  fi
done
versions=$("$READELF" -V "$TVL/libcurl.so.4")
[[ $versions == *CURL_OPENSSL_4* ]] || { echo "Missing CURL_OPENSSL_4" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"
mv -T "$WORK/tv-libs" "$OUT"
echo "Build-only link libraries ready: $OUT (mount at /opt/tizen-deps/tv-libs:ro)."
