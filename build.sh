#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
repo="$PWD"
mkdir -p .build
cd .build
model=DinoGlobal.mlmodelc
if [[ ! -d "$model" || ../tools/convert.py -nt "$model" || ../tools/encode.py -nt "$model" ]]; then
    command -v uv >/dev/null || { echo 'Install uv first (brew install uv).' >&2; exit 1; }
    if [[ ! -f small.pth ]]; then
        curl --fail --location --retry 3 --output checkpoint.part \
            https://dl.fbaipublicfiles.com/dinov2/dinov2_vits14/dinov2_vits14_pretrain.pth
        mv checkpoint.part small.pth
    fi
    echo 'b938bf1bc15cd2ec0feacfe3a1bb553fe8ea9ca46a7e1d8d00217f29aef60cd9  small.pth' | shasum -a 256 -c -
    rm -rf DinoGlobal.mlpackage
    uv run --no-project --python 3.12 --with torch==2.6.0 --with numpy==1.26.4 --with coremltools==9.0 \
        "$repo/tools/convert.py"
    rm -rf "$model"
    swift "$repo/tools/compile.swift"
fi
app=Lighttable.app/Contents
mkdir -p "$app/MacOS" "$app/Resources"
cp ../Resources/Info.plist "$app/"
cp ../Resources/*.txt "$app/Resources/"
rm -rf "$app/Resources/$model"
cp -R "$model" "$app/Resources/"
swiftc -O ../Sources/*.swift -o "$app/MacOS/Lighttable"
codesign --force --sign - Lighttable.app
codesign --verify Lighttable.app
echo "Built $PWD/Lighttable.app"
