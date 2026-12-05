#!/bin/zsh
# Fetches the sample libraries the intro soundtrack is rendered from, and builds sfizz.
# usage: scripts/soundtrack-samples.sh DIR
# About 2.5 GB. Render tools only: nothing here ships or is committed; delete DIR afterwards.
# Licenses: docs/research/intro-sound.md §9. Needs git, curl, cmake (brew install cmake).
set -euo pipefail
dir=${1:?usage: soundtrack-samples.sh DIR}
mkdir -p "$dir" && cd "$dir"
fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }

# Nylon guitar: FreePats, Spanish classical guitar (CC0).
if [[ ! -d guitar-freepats ]]; then
  mkdir guitar-freepats
  fetch https://freepats.zenvoid.org/Guitar/SpanishClassicalGuitar/SpanishClassicalGuitar-SFZ+FLAC-20190618.7z guitar.7z
  tar -xf guitar.7z -C guitar-freepats && rm guitar.7z
fi
# The guitarist's hand noises: Karoryfer Shinyguitar (CC0), its release and mute samples only.
if [[ ! -d shinyguitar ]]; then
  mkdir -p shinyguitar/acoustic
  repo=sfzinstruments/karoryfer.shinyguitar
  fetch https://raw.githubusercontent.com/$repo/HEAD/LICENSE shinyguitar/LICENSE
  curl -fsSL "https://api.github.com/repos/$repo/git/trees/HEAD?recursive=1" \
    | grep -o '"path": "Samples/acoustic/[^"]*"' | sed 's/"path": "Samples\/acoustic\///; s/"//' | grep -v '_vl[0-9]' \
    | while read -r name; do fetch "https://raw.githubusercontent.com/$repo/HEAD/Samples/acoustic/$name" "shinyguitar/acoustic/$name"; done
fi
# Upright bass: Karoryfer Sneakybass (CC0).
if [[ ! -d sneakybass ]]; then
  fetch https://github.com/sfzinstruments/karoryfer.sneakybass/releases/download/v1.000/Sneakybass_v1.000.zip bass.zip
  mkdir sneakybass && unzip -qo bass.zip -d sneakybass && rm bass.zip
fi
# Brushes: Karoryfer Swirly Drums (CC0).
if [[ ! -d swirly ]]; then
  fetch https://github.com/sfzinstruments/karoryfer.swirly-drums/releases/download/v1.104/Swirly.Drums_1104.zip drums.zip
  mkdir swirly && unzip -qo drums.zip -d swirly && rm drums.zip
fi
# Shaker and vibraphone: Versilian VCSL (CC0), two folders only.
if [[ ! -d vcsl ]]; then
  git clone -q --filter=blob:none --no-checkout --depth 1 https://github.com/sgossner/VCSL vcsl
  git -C vcsl sparse-checkout init --no-cone
  git -C vcsl sparse-checkout set '/LICENSE' '/Idiophones/Struck Idiophones/Shaker, Small/' '/Idiophones/Struck Idiophones/Vibraphone/Soft Mallets/'
  git -C vcsl checkout -q
fi
# Rhodes: jRhodes3d (samples CC BY; music made with it CC0).
[[ -d jrhodes ]] || git clone -q --depth 1 https://github.com/sfzinstruments/jlearman.jRhodes3d jrhodes
# The room: Voxengo IM Reverbs (free for any use; not redistributed).
if [[ ! -d imreverbs ]]; then
  fetch https://www.voxengo.com/files/impulses/IMreverbs.zip room.zip
  mkdir imreverbs && unzip -qo room.zip -d imreverbs && rm room.zip
fi
# The sampler: sfizz (BSD-2-Clause), its offline renderer.
if [[ ! -x sfizz/build/library/bin/sfizz_render ]]; then
  [[ -d sfizz ]] || git clone -q --recursive --depth 1 --shallow-submodules https://github.com/sfztools/sfizz sfizz
  cmake -S sfizz -B sfizz/build -DCMAKE_BUILD_TYPE=Release -DSFIZZ_RENDER=ON -DSFIZZ_JACK=OFF -DSFIZZ_TESTS=OFF \
    -DCMAKE_CXX_FLAGS=-Wno-missing-template-arg-list-after-template-kw
  cmake --build sfizz/build --target sfizz_render -j 8
fi
echo "Samples and sfizz are in $dir. Render with: scripts/make-soundtrack.sh --samples $dir"
