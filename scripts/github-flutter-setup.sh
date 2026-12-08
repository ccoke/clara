#!/usr/bin/env bash
set -euo pipefail

archive="$RUNNER_TEMP/flutter-linux.tar.xz"
curl --fail --silent --show-error --location --retry 3 \
  'https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_3.47.0-stable.tar.xz' \
  --output "$archive"
printf '%s  %s\n' '26cd99d3d94b1367e6b50535a18aeef0282c10a535bbe3ec493534dcdab75296' "$archive" |
  sha256sum --check
tar -xJf "$archive" -C "$RUNNER_TEMP"
printf '%s\n' "$RUNNER_TEMP/flutter/bin" >> "$GITHUB_PATH"
sdkmanager 'platforms;android-36' 'build-tools;36.0.0'
