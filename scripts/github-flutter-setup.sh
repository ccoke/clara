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

android_sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
sdkmanager="$(find "$android_sdk/cmdline-tools" -type f -name sdkmanager -print -quit 2>/dev/null || true)"
if [[ -z "$sdkmanager" ]]; then
  printf 'Android sdkmanager was not found under %s/cmdline-tools\n' "$android_sdk" >&2
  exit 1
fi
export ANDROID_HOME="$android_sdk"
export ANDROID_SDK_ROOT="$android_sdk"
export PATH="$(dirname "$sdkmanager"):$PATH"
printf 'ANDROID_HOME=%s\n' "$ANDROID_HOME" >> "$GITHUB_ENV"
printf 'ANDROID_SDK_ROOT=%s\n' "$ANDROID_SDK_ROOT" >> "$GITHUB_ENV"
printf '%s\n' "$(dirname "$sdkmanager")" >> "$GITHUB_PATH"
"$sdkmanager" 'platforms;android-36' 'build-tools;36.0.0'
