#!/usr/bin/env bash
#
# Archives the iOS and/or macOS app with App Store distribution signing and
# uploads it to TestFlight. The same steps .github/workflows/testflight.yml
# runs, for when you want to ship from this machine.
#
#   scripts/testflight-upload.sh            # both platforms
#   scripts/testflight-upload.sh ios        # one platform
#   DRY_RUN=1 scripts/testflight-upload.sh  # archive and export, skip the upload
#
# Needs, in the environment:
#   ASC_KEY_ID      App Store Connect API key id
#   ASC_ISSUER_ID   App Store Connect API issuer id
# and the key itself at ~/private_keys/AuthKey_${ASC_KEY_ID}.p8
#
# Signing uses the Apple Distribution certificate in your login keychain;
# -allowProvisioningUpdates lets Xcode create the profiles it needs.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

: "${ASC_KEY_ID:?set ASC_KEY_ID to your App Store Connect API key id}"
: "${ASC_ISSUER_ID:?set ASC_ISSUER_ID to your App Store Connect issuer id}"
KEY_PATH="${HOME}/private_keys/AuthKey_${ASC_KEY_ID}.p8"
[[ -f "${KEY_PATH}" ]] || { echo "no API key at ${KEY_PATH}" >&2; exit 1; }

[[ $# -gt 0 ]] && platforms=("$@") || platforms=(ios macos)

version=$(sed -n 's/^version: *//p' pubspec.yaml | head -1)
echo "==> Erebrus AI ${version}  (version ${version%%+*}, build ${version##*+})"
echo "    App Store Connect rejects a build number it has already seen:"
echo "    bump the +N in pubspec.yaml for every upload."
echo

AUTH=(
  -allowProvisioningUpdates
  -authenticationKeyPath "${KEY_PATH}"
  -authenticationKeyID "${ASC_KEY_ID}"
  -authenticationKeyIssuerID "${ASC_ISSUER_ID}"
)

[[ -f .env ]] || scripts/write-ci-env.sh

ship() {
  local platform="$1" dest ext altool_type
  case "${platform}" in
    ios)   dest='generic/platform=iOS';   ext=ipa; altool_type=ios ;;
    macos) dest='generic/platform=macOS'; ext=pkg; altool_type=macos ;;
    *) echo "unknown platform: ${platform}" >&2; return 1 ;;
  esac

  local archive="${ROOT_DIR}/build/${platform}-testflight.xcarchive"
  local export_dir="${ROOT_DIR}/build/${platform}-testflight"
  rm -rf "${archive}" "${export_dir}"

  echo "==> ${platform}: configure"
  flutter pub get
  scripts/pin-spm-platforms.sh "${platform}"
  # --config-only regenerates Generated.xcconfig without building; xcodebuild's
  # own Run Script phase does the Dart build, so nothing compiles twice.
  flutter build "${platform}" --release --config-only --dart-define-from-file=.env
  (cd "${platform}" && pod install)

  echo "==> ${platform}: archive"
  xcodebuild archive \
    -workspace "${platform}/Runner.xcworkspace" \
    -scheme Runner \
    -configuration Release \
    -destination "${dest}" \
    -archivePath "${archive}" \
    "${AUTH[@]}"

  echo "==> ${platform}: export"
  xcodebuild -exportArchive \
    -archivePath "${archive}" \
    -exportOptionsPlist "${platform}/ExportOptions-AppStore.plist" \
    -exportPath "${export_dir}" \
    "${AUTH[@]}"

  local artifact
  artifact=$(find "${export_dir}" -maxdepth 1 -name "*.${ext}" | head -1)
  [[ -n "${artifact}" ]] || { echo "no .${ext} was exported" >&2; return 1; }
  echo "==> ${platform}: ${artifact}"

  if [[ -n "${DRY_RUN:-}" ]]; then
    echo "==> ${platform}: DRY_RUN set, not uploading"
    return 0
  fi

  echo "==> ${platform}: upload to TestFlight"
  xcrun altool --upload-app -f "${artifact}" -t "${altool_type}" \
    --apiKey "${ASC_KEY_ID}" --apiIssuer "${ASC_ISSUER_ID}"
  echo "==> ${platform}: uploaded. Processing in App Store Connect takes a few minutes."
}

for platform in "${platforms[@]}"; do
  ship "${platform}"
done
