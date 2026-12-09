#!/bin/bash

SCRIPT_REPO="https://github.com/Netflix/vmaf.git"
SCRIPT_COMMIT="cf677baaa039723876fff8c2677164f25102e684"

# nv-codec-headers (needed at build time for libvmaf's CUDA headers).
SCRIPT_REPO2="https://github.com/FFmpeg/nv-codec-headers.git"
SCRIPT_COMMIT2="eddcea9e27f6b772057c9b3f87de2cc1737faffc"

CUDA_VERSION="13.4"
CUDA_PKG="cuda-nvcc-${CUDA_VERSION//./-}"
CUDA_PATH="/usr/local/cuda-${CUDA_VERSION}"
CUDA_KEYRING_SHA256_X86_64="f7f474b5f6a4adf987aa587920df00e713285958ef6a913dda1945a544a3099e"
# Part of the dl string, so bumping it forces a fresh nvcc download even if nothing else changed.
CUDA_DL_REV=1

ffbuild_enabled() {
    return 0
}

ffbuild_dockerstage() {
    to_df "RUN --mount=src=${SELF},dst=/stage.sh --mount=src=${SELFCACHE},dst=/cache.tar.xz --mount=src=patches/vmaf,dst=/patches run_stage /stage.sh"
}

ffbuild_dockerdl() {
    default_dl .
    echo "git-mini-clone \"$SCRIPT_REPO2\" \"$SCRIPT_COMMIT2\" ffnvcodec"
    # Everything that should invalidate the cached tarball must appear in this string.
    echo "vmaf_dl_nvcc \"$CUDA_PKG\" \"$CUDA_DL_REV\" \"$CUDA_KEYRING_SHA256_X86_64\""
}

# ---- Download side: runs once per dl-string change, via download.sh, as non-root. ----
# Resolves <pkg> and its dependencies from <sources.list> with apt's state kept in a
# temp dir (no root, nothing installed), then downloads each .deb into <dest> and
# verifies it against the SHA256 in the signed package index.
vmaf_apt_fetch() {
    local list="$1" dest="$2" pkg="$3"
    local st uris url fn size hash name sha
    st="$(mktemp -d)" || return 1
    mkdir -p "$st/state/lists/partial" "$st/cache/archives/partial" "$dest" || return 1
    local apt_opts=(
        -o Dir::State="$st/state" -o Dir::Cache="$st/cache"
        -o Dir::Etc::SourceList="$list" -o Dir::Etc::SourceParts=-
        -o Debug::NoLocking=1
    )

    apt-get "${apt_opts[@]}" -qq update || return 1
    uris="$(apt-get "${apt_opts[@]}" -qq --print-uris install --no-install-recommends "$pkg" | tr -d "'")" || return 1
    [[ -n $uris ]] || { echo "ERROR: apt resolved nothing for $pkg"; return 1; }

    while read -r url fn size hash; do
        name="${fn%%_*}"
        # --print-uris only shows MD5; take SHA256 from the (signature-checked) index instead.
        sha="$(apt-cache "${apt_opts[@]}" show --no-all-versions "$name" | awk '/^SHA256:/{print $2; exit}')"
        [[ -n $sha ]] || { echo "ERROR: no SHA256 in index for $name"; return 1; }
        curl -fsSL --retry 3 -o "$dest/$fn" "$url" || return 1
        echo "${sha}  $dest/$fn" | sha256sum -c - || return 1
    done <<<"$uris"

    rm -rf "$st"
}

# $1 = nvcc package, $2 = CUDA_DL_REV (only there to change the dl hash), $3 = pinned keyring sha256
vmaf_dl_nvcc() {
    local pkg="$1" keyring_sha256="$3" distro tmp
    distro="$(. /etc/os-release && [[ $ID == ubuntu ]] && echo "ubuntu${VERSION_ID//./}")"
    [[ -n $distro ]] || { echo "ERROR: base image is not Ubuntu"; return 1; }
    local repo="https://developer.download.nvidia.com/compute/cuda/repos/${distro}/x86_64"

    tmp="$(mktemp -d)" || return 1
    curl -fsSL -o "$tmp/cuda-keyring.deb" "${repo}/cuda-keyring_1.1-1_all.deb" || return 1
    echo "${keyring_sha256}  $tmp/cuda-keyring.deb" | sha256sum -c - || {
        echo "ERROR: CUDA keyring hash mismatch; actual:"
        sha256sum "$tmp/cuda-keyring.deb"
        return 1
    }
    dpkg-deb -x "$tmp/cuda-keyring.deb" "$tmp/kr" || return 1
    echo "deb [signed-by=$tmp/kr/usr/share/keyrings/cuda-archive-keyring.gpg] ${repo}/ /" > "$tmp/sources.list"

    vmaf_apt_fetch "$tmp/sources.list" nvcc-debs "$pkg" || return 1
    rm -rf "$tmp"
}

# Static libvmaf contains C++ (svm.cpp). AOM's CMake and FFmpeg's configure read
# the public Libs: line, so the C++ runtime goes there and in Libs.private:.
# -ldl is Linux-only and must never reach a MinGW target.
vmaf_fix_pc() {
    local pc="$FFBUILD_DESTPREFIX/lib/pkgconfig/libvmaf.pc"
    local extra="-lstdc++"
    if (( $1 )) && [[ $TARGET == linux* ]]; then
        extra+=" -ldl"
    fi

    sed -i "/^Libs:/ s/\$/ $extra/" "$pc" || return 1
    grep -q "^Libs:.* ${extra}\$" "$pc" || { echo "ERROR: failed to patch $pc"; return 1; }

    echo "---- Final libvmaf.pc for TARGET=$TARGET ----"
    cat "$pc"
}

ffbuild_dockerbuild() {
    # CUDA needs the x86_64 nvcc debs from the download cache, so arm hosts build without it.
    local cuda=0
    if [[ $(dpkg --print-architecture) == amd64 ]]; then
        cuda=1
    else
        echo "Non-x86_64 build host: building libvmaf without CUDA"
    fi

    for patch in /patches/*.patch; do
        echo "Applying $patch"
        git am < "$patch" || return 1
    done
    
    # Kill build of unused and broken tools.
    echo > libvmaf/tools/meson.build

    local myconf=(
        --prefix="$FFBUILD_PREFIX"
        --buildtype=release
        --default-library=static
        -Dbuilt_in_models=true
        -Denable_tests=false
        -Denable_docs=false
        -Denable_float=true
    )

    if [[ $TARGET == *32 ]]; then
        myconf+=(
            -Denable_avx512=false
            -Denable_asm=false
        )
    else
        myconf+=(
            -Denable_avx512=true
            -Denable_asm=true
        )
    fi

    if [[ $TARGET == win* || $TARGET == linux* ]]; then
        myconf+=(
            --cross-file=/cross.meson
        )
    else
        echo "Unknown target: $TARGET"
        return -1
    fi

    local cuda_pkgs=()
    if (( cuda )); then
        # nv-codec-headers: needed at build time for VMAF's CUDA headers.
        local ffnv="ffnvcodec"
        make -C "$ffnv" PREFIX="$FFBUILD_PREFIX" install || return 1
        export CPATH="$FFBUILD_PREFIX/include${CPATH:+:$CPATH}"

        # Install nvcc from the debs the download stage cached (mounted via /cache.tar.xz).
        # No network, no apt repo, nothing written outside this RUN's throwaway layer.
        shopt -s nullglob
        local debs=(nvcc-debs/*.deb)
        shopt -u nullglob
        (( ${#debs[@]} )) || { echo "ERROR: no nvcc debs in the download cache"; return 1; }
        for d in "${debs[@]}"; do cuda_pkgs+=("$(dpkg-deb -f "$d" Package)"); done
        dpkg -i "${debs[@]}" || return 1
        command -v g++ >/dev/null || { echo "ERROR: g++ missing from base image"; return 1; }
        export PATH="${CUDA_PATH}/bin:$PATH"

        # NVCC only generates device fatbins; use the build machine's compiler,
        # never the MinGW cross compiler.
        export NVCC_PREPEND_FLAGS="-ccbin /usr/bin/g++"


        "${CUDA_PATH}/bin/nvcc" --version || return 1
        command -v bin2c || return 1

        myconf+=(-Denable_cuda=true -Denable_nvcc=true)
    fi

    # Build dir must live inside libvmaf/: the CUDA kernel rules use relative
    # ../src include paths.
    cd libvmaf || return 1
    mkdir build || return 1
    cd build || return 1

    # BtbN's LDFLAGS (-static-libgcc, -Wl,...) are rejected by NVCC; Meson
    # records env linker flags at setup, so unset them for setup only.
    if ! env -u LDFLAGS meson setup "${myconf[@]}" . ..; then
        echo "ERROR: Meson configuration failed."
        echo "---- Meson log ----"
        cat meson-logs/meson-log.txt
        return 1
    fi

    ninja -j"$(nproc)" || return 1
    DESTDIR="$FFBUILD_DESTDIR" ninja install || return 1

    vmaf_fix_pc "$cuda" || return 1

    if (( cuda )); then
        # Keep the SDK out of this stage's cached layer (only DESTPREFIX is used).
        dpkg --purge --force-depends "${cuda_pkgs[@]}" || true
        rm -rf /usr/local/cuda*
    fi
}

ffbuild_configure() {
    (( $(ffbuild_ffver) >= 501 )) || return 0
    echo --enable-libvmaf
}

ffbuild_unconfigure() {
    echo --disable-libvmaf
}