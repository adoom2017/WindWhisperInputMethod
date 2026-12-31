#!/bin/bash

set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
model_dir="$project_root/Resources/ContextModel"
ort_dir="$project_root/Vendor/onnxruntime"
ort_version="1.23.2"
ort_archive_name="onnxruntime-osx-universal2-${ort_version}.tgz"
ort_archive_sha256="49ae8e3a66ccb18d98ad3fe7f5906b6d7887df8a5edd40f49eb2b14e20885809"
ort_url="https://github.com/microsoft/onnxruntime/releases/download/v${ort_version}/${ort_archive_name}"
model_base_url="https://huggingface.co/zhiyi-ime/zhiyi-zhen-mini-E15M/resolve/main/onnx/slim"

mkdir -p "$model_dir" "$ort_dir/include" "$ort_dir/lib"

verify_file_sha256() {
    local file="$1"
    local expected="$2"
    local actual
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        echo "Checksum mismatch for $file (expected $expected, got $actual)" >&2
        return 1
    fi
}

model_specs=(
    "laya.mini.w4.onnx:8242b56db9e6544c50084b0c88c90baef62777a89fcf7438fc430f1ef352d305"
    "tokenizer.json:c15b29233af2d53707b61d999037bef16433b48a652651521f038220eb4cf814"
    "tokenizer.candidates.json:97c631b7faf0b3f4c8da62de17aa339fe7d26440182e490130a8e2108ee232fc"
    "unified_vocab.json:196812c096c7d2a54e5d1be020ca0850601ad21dca849f92dc53a766643cfb53"
    "next_rows.json:bb0bd3c29fb60d7306e2a93e4583764e9ce5fc3385f869b9d49b80d66a450416"
    "LICENSE:c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4"
)

for spec in "${model_specs[@]}"; do
    file="${spec%%:*}"
    expected_sha="${spec#*:}"
    dest="$model_dir/$file"
    if [[ ! -s "$dest" ]] || ! verify_file_sha256 "$dest" "$expected_sha" 2>/dev/null; then
        echo "Downloading $file..."
        curl -fSL "$model_base_url/$file" -o "$dest.tmp"
        verify_file_sha256 "$dest.tmp" "$expected_sha"
        mv "$dest.tmp" "$dest"
    fi
done

need_ort=0
if [[ ! -s "$ort_dir/include/onnxruntime_c_api.h" || ! -s "$ort_dir/lib/libonnxruntime.dylib" ]]; then
    need_ort=1
else
    arches="$(lipo -archs "$ort_dir/lib/libonnxruntime.dylib" 2>/dev/null || true)"
    if [[ "$arches" != *arm64* || "$arches" != *x86_64* ]]; then
        echo "Existing libonnxruntime.dylib lacks universal architectures ($arches); re-fetching universal2..."
        need_ort=1
    fi
fi

if [[ "$need_ort" == "1" ]]; then
    tmp_dir="$(mktemp -d /private/tmp/windwhisper-ort.XXXXXX)"
    trap 'rm -rf "$tmp_dir"' EXIT
    echo "Downloading $ort_archive_name..."
    curl -fSL "$ort_url" -o "$tmp_dir/$ort_archive_name"
    verify_file_sha256 "$tmp_dir/$ort_archive_name" "$ort_archive_sha256"
    tar -xzf "$tmp_dir/$ort_archive_name" -C "$tmp_dir"
    extracted_dir="$tmp_dir/onnxruntime-osx-universal2-${ort_version}"
    cp -f "$extracted_dir/include/"*.h "$ort_dir/include/"
    cp -f "$extracted_dir/lib/libonnxruntime.${ort_version}.dylib" "$ort_dir/lib/libonnxruntime.dylib"
    if [[ -f "$extracted_dir/LICENSE" ]]; then
        cp -f "$extracted_dir/LICENSE" "$ort_dir/LICENSE"
    fi
    chmod 755 "$ort_dir/lib/libonnxruntime.dylib"
    install_name_tool -id "@rpath/libonnxruntime.dylib" "$ort_dir/lib/libonnxruntime.dylib"
fi

echo "=== Model Assets ==="
ls -lh "$model_dir"
shasum -a 256 "$model_dir"/*
echo "=== ONNX Runtime ==="
ls -lh "$ort_dir/lib/libonnxruntime.dylib" "$ort_dir/include/onnxruntime_c_api.h"
lipo -archs "$ort_dir/lib/libonnxruntime.dylib"
otool -L "$ort_dir/lib/libonnxruntime.dylib"
