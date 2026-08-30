#!/bin/bash
# Builds an optimised binary for the current platform and writes its checksums
# next to it, named so the release assets say what they run on.
set -euo pipefail

OS_NAME=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m | tr '[:upper:]' '[:lower:]')
FILE_NAME="drc-${OS_NAME}-${ARCH}"
BIN_FOLDER="bin"

echo "Building drc for ${OS_NAME}/${ARCH} as ${FILE_NAME}..."
mkdir -p "${BIN_FOLDER}"
v -prod . -o "${BIN_FOLDER}/${FILE_NAME}"

cd "${BIN_FOLDER}"
for algorithm in 256 512; do
  if command -v shasum >/dev/null 2>&1; then
    shasum -a "${algorithm}" "${FILE_NAME}" > "${FILE_NAME}.sha${algorithm}"
  else
    "sha${algorithm}sum" "${FILE_NAME}" > "${FILE_NAME}.sha${algorithm}"
  fi
done

echo "Built:"
ls -l "${FILE_NAME}"*
