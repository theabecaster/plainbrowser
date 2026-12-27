#!/bin/zsh
# Draws the notice sticker's stills and film into build/stills/out, without a simulator.
set -e
cd "${0:A:h}/../.."
S=Packages/PlainKit/Sources/FeatureUI
rm -rf build/stills
mkdir -p build/stills
swiftc -O -suppress-warnings $S/Splash/PaperMetal.swift $S/Messages/InApp/NoticeSticker{Shader,Motion,Paper,Grain}.swift \
  tools/sticker-stills/main.swift -o build/stills/draw
build/stills/draw build/stills/out $@
echo "stills ok"
