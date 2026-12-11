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

ffbuild_enabled() {
    return 0
}

ffbuild_dockerstage() {
    to_df "RUN --mount=src=${SELF},dst=/stage.sh --mount=src=${SELFCACHE},dst=/cache.tar.xz --mount=src=patches/vmaf,dst=/patches run_stage /stage.sh"
}

ffbuild_dockerdl() {
    default_dl .
    echo "git-mini-clone \"$SCRIPT_REPO2\" \"$SCRIPT_COMMIT2\" ffnvcodec"
    # Anything that should invalidate the cached tarball (e.g. a CUDA bump) must change this string.
    echo "vmaf_dl_nvcc \"$CUDA_PKG\" \"$CUDA_KEYRING_SHA256_X86_64\""
}

# Download stage (non-root, x86_64 base image, runs once per dl-string change):
# fetch nvcc and its dependencies into ./nvcc-debs. apt verifies the .debs against the
# signed index; the keyring behind that signature is pinned by sha256.
vmaf_dl_nvcc() {
    local t repo
    t="$(mktemp -d)" || return 1
    repo="https://developer.download.nvidia.com/compute/cuda/repos/$(. /etc/os-release; echo "ubuntu${VERSION_ID//./}")/x86_64"

    curl -fsSL -o "$t/keyring.deb" "$repo/cuda-keyring_1.1-1_all.deb" || return 1
    echo "$2  $t/keyring.deb" | sha256sum -c - || { sha256sum "$t/keyring.deb"; return 1; }
    dpkg-deb -x "$t/keyring.deb" "$t/kr" || return 1
    echo "deb [signed-by=$t/kr/usr/share/keyrings/cuda-archive-keyring.gpg] $repo/ /" > "$t/src.list"

    # Private apt dirs so this works without root and installs nothing.
    mkdir -p "$t/state/lists/partial" "$t/cache/archives/partial" nvcc-debs || return 1
    local apt=(apt-get -qq -o Dir::State="$t/state" -o Dir::Cache="$t/cache" -o Dir::Etc::SourceList="$t/src.list" -o Dir::Etc::SourceParts=- -o Debug::NoLocking=1)
    "${apt[@]}" update && "${apt[@]}" install --download-only --no-install-recommends "$1" || return 1
    mv "$t"/cache/archives/*.deb nvcc-debs/ && rm -rf "$t"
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
    # The cached nvcc debs are x86_64, so only x86_64 hosts build the CUDA path.
    local cuda=0
    local cuda_pkgs=()
    [[ $(uname -m) == x86_64 ]] && cuda=1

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

    if (( cuda )); then
        # nv-codec-headers: needed at build time for VMAF's CUDA headers.
        make -C ffnvcodec PREFIX="$FFBUILD_PREFIX" install || return 1
        export CPATH="$FFBUILD_PREFIX/include${CPATH:+:$CPATH}"

        # nvcc comes from the download cache (see vmaf_dl_nvcc); it is purged again at the end.
        dpkg -i nvcc-debs/*.deb || return 1
        mapfile -t cuda_pkgs < <(for d in nvcc-debs/*.deb; do dpkg-deb -f "$d" Package; done)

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
        dpkg --purge --force-depends "${cuda_pkgs[@]}" || return 1
        rm -rf /usr/local/cuda*
        if dpkg-query -W -f='${Package}\n' | grep -E '^(cuda-|libnvvm|libnvptxcompiler|libnvjitlink)'; then echo "ERROR: CUDA packages still registered"; return 1; fi
    fi
}

ffbuild_configure() {
    (( $(ffbuild_ffver) >= 501 )) || return 0
    echo --enable-libvmaf
}

ffbuild_unconfigure() {
    echo --disable-libvmaf
}