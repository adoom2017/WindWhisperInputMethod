#!/bin/bash

set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
model_dir="$project_root/Resources/ContextModel"
ort_dir="$project_root/Vendor/onnxruntime"
ort_version="1.32.0"
ort_archive_name="onnxruntime-osx-arm64-${ort_version}.tgz"
ort_url="https://github.com/microsoft/onnxruntime/releases/download/v${ort_version}/${ort_archive_name}"
model_base_url="https://huggingface.co/zhiyi-ime/zhiyi-zhen-mini-E15M/resolve/main/onnx/slim"

mkdir -p "$model_dir" "$ort_dir/include" "$ort_dir/lib"

for file in \
    "laya.mini.w4.onnx" \
    "tokenizer.json" \
    "tokenizer.candidates.json" \
    "unified_vocab.json" \
    "next_rows.json" \
    "LICENSE"; do
    dest="$model_dir/$file"
    if [[ ! -s "$dest" ]]; then
        echo "Downloading $file..."
        curl -fSL "$model_base_url/$file" -o "$dest.tmp"
        mv "$dest.tmp" "$dest"
    fi
done

if [[ ! -s "$ort_dir/include/onnxruntime_c_api.h" || ! -s "$ort_dir/lib/libonnxruntime.dylib" ]]; then
    tmp_dir="$(mktemp -d /private/tmp/windwhisper-ort.XXXXXX)"
    trap 'rm -rf "$tmp_dir"' EXIT
    echo "Downloading $ort_archive_name..."
    curl -fSL "$ort_url" -o "$tmp_dir/$ort_archive_name"
    tar -xzf "$tmp_dir/$ort_archive_name" -C "$tmp_dir"
    extracted_dir="$tmp_dir/onnxruntime-osx-arm64-${ort_version}"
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
otool -L "$ort_dir/lib/libonnxruntime.dylib"
