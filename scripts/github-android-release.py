"""Verify a signed Android APK and prepare the GitHub release assets."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


def run(*command):
    return subprocess.check_output(command, text=True)


def main():
    pubspec = Path("app/pubspec.yaml").read_text(encoding="utf-8")
    declared = re.search(r"^version: (\d+\.\d+\.\d+)\+([1-9]\d*)\s*$", pubspec, re.MULTILINE)
    if declared is None or os.environ["GITHUB_REF_NAME"] != f"v{declared[1]}":
        sys.exit("The stable release tag must match the Android version in app/pubspec.yaml.")
    version, version_code = declared.groups()
    if len(sys.argv) == 2 and sys.argv[1] == "--check-tag":
        return

    expected_cert = os.environ["CLARA_RELEASE_CERT_SHA256"].strip().lower()
    if not re.fullmatch(r"[a-f0-9]{64}", expected_cert):
        sys.exit("Set CLARA_RELEASE_CERT_SHA256 to the release certificate's SHA-256 digest.")

    android_tools = Path(os.environ["ANDROID_HOME"]) / "build-tools/36.0.0"
    apk = Path("app/build/app/outputs/flutter-apk/app-release.apk")
    signing = run(android_tools / "apksigner", "verify", "--print-certs", apk)
    signers = re.findall(r"^Signer #\d+ certificate SHA-256 digest: ([A-Fa-f0-9]{64})$", signing, re.MULTILINE)
    if [cert.lower() for cert in signers] != [expected_cert]:
        sys.exit("The APK signer does not match the configured Clara release certificate.")

    badging = run(android_tools / "aapt", "dump", "badging", apk)
    package = re.search(
        r"^package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'",
        badging,
        re.MULTILINE,
    )
    if package is None or package.groups() != ("com.clara.clara_app", version_code, version):
        sys.exit("The APK package or Android version does not match the release.")

    name = f"clara-{version}.apk"
    output_dir = Path("dist")
    output_dir.mkdir(exist_ok=True)
    shutil.copyfile(apk, output_dir / name)
    with apk.open("rb") as contents:
        digest = hashlib.file_digest(contents, "sha256").hexdigest()

    metadata = {
        "platform": "android",
        "status": "已发布",
        "version": version,
        "versionCode": int(version_code),
        "file": name,
        "size": apk.stat().st_size,
        "sha256": digest,
        "notes": "",
    }
    (output_dir / "latest.json").write_text(
        json.dumps(metadata, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
