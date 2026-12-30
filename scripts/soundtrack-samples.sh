#!/bin/zsh
# Fetches the sample libraries the intro soundtrack is rendered from, and builds sfizz.
# usage: scripts/soundtrack-samples.sh DIR
# About 2.5 GB. Render tools only: nothing here ships or is committed; delete DIR afterwards.
# Licenses: docs/decisions.md, "Intro soundtrack". Needs git, curl, cmake (brew install cmake).
set -euo pipefail
dir=${1:?usage: soundtrack-samples.sh DIR}
mkdir -p "$dir" && cd "$dir"
fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }
# Each library is made in NAME.part and renamed when it is whole, so a run that was cut short
# is done again. Git sources are pinned to the commits the shipped clips were rendered from.
begin() { rm -rf "$1.part"; mkdir -p "$1.part"; }
finish() { mv "$1.part" "$1"; }
checkout() { # url commit dir
  git init -q "$3" && git -C "$3" remote add origin "$1" && git -C "$3" fetch -q --depth 1 --filter=blob:none origin "$2"
}

# Nylon guitar: FreePats, Spanish classical guitar (CC0).
if [[ ! -d guitar-freepats ]]; then
  begin guitar-freepats
  fetch https://freepats.zenvoid.org/Guitar/SpanishClassicalGuitar/SpanishClassicalGuitar-SFZ+FLAC-20190618.7z guitar.7z
  tar -xf guitar.7z -C guitar-freepats.part && rm guitar.7z
  finish guitar-freepats
fi
# The guitarist's hand noises: Karoryfer Shinyguitar (CC0), its release and mute samples only.
if [[ ! -d shinyguitar ]]; then
  begin shinyguitar && mkdir shinyguitar.part/acoustic
  repo=sfzinstruments/karoryfer.shinyguitar commit=57243cca85277dbcc120ce17c6178032f93c80f3
  fetch https://raw.githubusercontent.com/$repo/$commit/LICENSE shinyguitar.part/LICENSE
  curl -fsSL "https://api.github.com/repos/$repo/git/trees/$commit?recursive=1" \
    | grep -o '"path": "Samples/acoustic/[^"]*"' | sed 's/"path": "Samples\/acoustic\///; s/"//' | grep -v '_vl[0-9]' \
    | while read -r name; do fetch "https://raw.githubusercontent.com/$repo/$commit/Samples/acoustic/$name" "shinyguitar.part/acoustic/$name"; done
  [[ $(ls shinyguitar.part/acoustic | wc -l) -eq 151 ]] || { echo "shinyguitar: not all 151 samples came" >&2; exit 1; }
  finish shinyguitar
fi
# Upright bass: Karoryfer Sneakybass (CC0).
if [[ ! -d sneakybass ]]; then
  begin sneakybass
  fetch https://github.com/sfzinstruments/karoryfer.sneakybass/releases/download/v1.000/Sneakybass_v1.000.zip bass.zip
  unzip -qo bass.zip -d sneakybass.part && rm bass.zip
  finish sneakybass
fi
# Brushes: Karoryfer Swirly Drums (CC0).
if [[ ! -d swirly ]]; then
  begin swirly
  fetch https://github.com/sfzinstruments/karoryfer.swirly-drums/releases/download/v1.104/Swirly.Drums_1104.zip drums.zip
  unzip -qo drums.zip -d swirly.part && rm drums.zip
  finish swirly
fi
# Shaker and vibraphone: Versilian VCSL (CC0), two folders only.
if [[ ! -d vcsl ]]; then
  rm -rf vcsl.part
  checkout https://github.com/sgossner/VCSL c1ea7bcc3c7309650ab0da9d15c9cd1fbc4a4c7e vcsl.part
  git -C vcsl.part sparse-checkout init --no-cone
  git -C vcsl.part sparse-checkout set '/LICENSE' '/Idiophones/Struck Idiophones/Shaker, Small/' '/Idiophones/Struck Idiophones/Vibraphone/Soft Mallets/'
  git -C vcsl.part checkout -q FETCH_HEAD
  finish vcsl
fi
# Rhodes: jRhodes3d (samples CC BY; music made with it CC0).
if [[ ! -d jrhodes ]]; then
  rm -rf jrhodes.part
  checkout https://github.com/sfzinstruments/jlearman.jRhodes3d 4508215a0ec6613a2af19d6f4dc7b329e0e7bba0 jrhodes.part
  git -C jrhodes.part checkout -q FETCH_HEAD
  finish jrhodes
fi
# The room: Voxengo IM Reverbs (free for any use; not redistributed).
if [[ ! -d imreverbs ]]; then
  begin imreverbs
  fetch https://www.voxengo.com/files/impulses/IMreverbs.zip room.zip
  unzip -qo room.zip -d imreverbs.part && rm room.zip
  finish imreverbs
fi
# The sampler: sfizz (BSD-2-Clause), its offline renderer.
if [[ ! -x sfizz/build/library/bin/sfizz_render ]]; then
  if [[ ! -d sfizz ]]; then
    rm -rf sfizz.part
    checkout https://github.com/sfztools/sfizz f5c6e29f23b8057867c08e88f5f6ac6738baa30b sfizz.part
    git -C sfizz.part checkout -q FETCH_HEAD && git -C sfizz.part submodule update -q --init --recursive --depth 1
    finish sfizz
  fi
  cmake -S sfizz -B sfizz/build -DCMAKE_BUILD_TYPE=Release -DSFIZZ_RENDER=ON -DSFIZZ_JACK=OFF -DSFIZZ_TESTS=OFF \
    -DCMAKE_CXX_FLAGS=-Wno-missing-template-arg-list-after-template-kw
  cmake --build sfizz/build --target sfizz_render -j 8
fi
echo "Samples and sfizz are in $dir. Render with: scripts/make-soundtrack.sh --samples $dir"
