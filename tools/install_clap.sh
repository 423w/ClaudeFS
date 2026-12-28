#!/bin/sh
# Copy the Release CFS.clap into a folder CLAP hosts scan (the macOS counterpart of install_clap.ps1).
#
#   tools/install_clap.sh                 # ~/Library/Audio/Plug-Ins/CLAP: just for you, no admin rights needed
#   tools/install_clap.sh /some/folder    # any other folder your DAW scans (/Library/Audio/Plug-Ins/CLAP needs sudo)
#
# Quit the DAW (or at least close projects that use CFS) first: a running host keeps the old build loaded.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
build="$root/build/release/hosts/clap/CFS.clap"
dest=${1:-"$HOME/Library/Audio/Plug-Ins/CLAP"}

if [ ! -d "$build" ]; then
    echo "Not found: $build" >&2
    echo "Build first: cmake --workflow --preset release" >&2
    exit 1
fi
mkdir -p "$dest"
# Copy next to the old one, then swap. Never write into the installed binary itself: macOS caches a binary's
# signature per file, and a running DAW that touches a half-replaced plugin gets killed ("Code Signature Invalid").
rm -rf "$dest/.CFS.clap.new"
ditto "$build" "$dest/.CFS.clap.new"
rm -rf "$dest/CFS.clap"
mv "$dest/.CFS.clap.new" "$dest/CFS.clap"
codesign --verify --strict "$dest/CFS.clap"
hash=$(shasum -a 256 "$dest/CFS.clap/Contents/MacOS/CFS" | cut -c1-12)
echo "Installed $dest/CFS.clap (SHA-256 $hash...). In FL Studio: Options > Manage plugins > Find installed plugins."
