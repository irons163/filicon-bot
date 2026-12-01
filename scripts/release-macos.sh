#!/bin/zsh
unsetopt xtrace
set -euo pipefail

script_dir=${0:A:h}
project_dir=${script_dir:h}
version=${VERSION:?Set VERSION, for example 1.0.0}
build_number=${BUILD_NUMBER:?Set BUILD_NUMBER, for example 100}
channel=${UPDATE_CHANNEL:-stable}
release_tier=${RELEASE_TIER:-production}
configuration=${CONFIGURATION:-release}

die() {
  print -u2 -- "release-macos.sh: $*"
  exit 2
}

usage() {
  die "usage: release-macos.sh [--preflight] [--resume-from SIGNED_APP]"
}

preflight_only=0
resume_app=
while (( $# > 0 )); do
  case "$1" in
    --preflight)
      (( ! preflight_only )) || usage
      preflight_only=1
      shift
      ;;
    --resume-from)
      (( $# >= 2 )) && [[ -z "$resume_app" && -n "$2" ]] || usage
      resume_app=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

require_safe_https_url() {
  local value=$1
  local field=$2
  print -rn -- "$value" | python3 "$script_dir/validate-release-url.py" \
    || die "$field must be a valid credential-free HTTPS URL without query or fragment"
}

[[ "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.-]+)?$' ]] || {
  print -u2 "VERSION must be a semantic version such as 1.0.0"
  exit 2
}
[[ "$build_number" =~ '^[1-9][0-9]*$' ]] || {
  print -u2 "BUILD_NUMBER must be a positive integer"
  exit 2
}
[[ "$channel" == stable || "$channel" == nightly || "$channel" == dogfood ]] || {
  print -u2 "UPDATE_CHANNEL must be stable, nightly, or dogfood"
  exit 2
}
[[ "$release_tier" == production || "$release_tier" == local ]] \
  || die "RELEASE_TIER must be production or local"
[[ "$configuration" == release || "$configuration" == debug ]] \
  || die "CONFIGURATION must be release or debug"
[[ "$release_tier" != production || "$configuration" == release ]] \
  || die "production releases require CONFIGURATION=release"
if [[ -n "$resume_app" ]]; then
  [[ "$release_tier" == production ]] || die "--resume-from requires RELEASE_TIER=production"
  [[ "$resume_app" == *.app && -d "$resume_app" && ! -L "$resume_app" ]] \
    || die "--resume-from must name an existing, non-symlinked .app bundle"
  resume_app=${resume_app:A}
fi

sign_identity=${SIGN_IDENTITY:--}
notary_profile=${NOTARY_PROFILE:-}
feed_base_url=${FEED_BASE_URL:-}
artifact_base_url=${ARTIFACT_BASE_URL:-$feed_base_url}
previous_release_app=${PREVIOUS_RELEASE_APP:-}

# Keep an explicitly supplied key in this shell before starting any preflight
# subprocess. The key goes to the derivation tool and signer on standard input.
typeset +x FILICON_UPDATE_PRIVATE_KEY_BASE64

# Reject malformed URLs before looking up a signing key or touching artifacts.
if [[ -n "$feed_base_url" ]]; then
  require_safe_https_url "$feed_base_url" FEED_BASE_URL
fi
if [[ -n ${ARTIFACT_BASE_URL:-} ]]; then
  require_safe_https_url "$artifact_base_url" ARTIFACT_BASE_URL
  [[ -n "$feed_base_url" ]] || die "ARTIFACT_BASE_URL requires FEED_BASE_URL"
fi
if [[ -n ${RELEASE_NOTES_URL:-} ]]; then
  require_safe_https_url "$RELEASE_NOTES_URL" RELEASE_NOTES_URL
fi
minimum_system=$("$script_dir/generate-update-feed.swift" --resolve-minimum-system \
  "$project_dir/Support/Info.plist" "${MINIMUM_SYSTEM_VERSION:-}") \
  || die "could not resolve the release's minimum macOS version"

previous_feed_url=
previous_public_key=
if [[ -n "$previous_release_app" ]]; then
  [[ -n "$feed_base_url" ]] || die "PREVIOUS_RELEASE_APP requires FEED_BASE_URL"
  [[ -d "$previous_release_app" && ! -L "$previous_release_app" && "${previous_release_app:t}" == *.app ]] \
    || die "PREVIOUS_RELEASE_APP must point to a signed Filicon app bundle"
  previous_release_app=${previous_release_app:A}
  /usr/bin/codesign --verify --deep --strict "$previous_release_app" \
    || die "PREVIOUS_RELEASE_APP has an invalid code signature"
  previous_plist="$previous_release_app/Contents/Info.plist"
  previous_identifier=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$previous_plist" 2>/dev/null) \
    || die "PREVIOUS_RELEASE_APP has no bundle identifier"
  [[ "$previous_identifier" == com.filicon.app ]] || die "PREVIOUS_RELEASE_APP must be a full Filicon app"
  previous_feed_url=$(/usr/bin/plutil -extract FiliconUpdateFeedURL raw -o - "$previous_plist" 2>/dev/null) \
    || die "PREVIOUS_RELEASE_APP has no packaged update feed URL"
  require_safe_https_url "$previous_feed_url" "PREVIOUS_RELEASE_APP update feed URL"
  previous_public_key=$(/usr/bin/plutil -extract FiliconUpdatePublicKeyBase64 raw -o - "$previous_plist" 2>/dev/null) \
    || die "PREVIOUS_RELEASE_APP has no packaged update public key"
  [[ -n "$previous_public_key" ]] || die "PREVIOUS_RELEASE_APP has no packaged update public key"
fi

# A locally generated feed key is kept in Keychain. CI can still provide the
# explicit base64 secret, but a release with a configured feed may safely use
# the local Keychain item by default.
if [[ -n "$feed_base_url" && -z ${FILICON_UPDATE_PRIVATE_KEY_BASE64:-} ]]; then
  keychain_update_key=$("$script_dir/read-update-feed-key.swift" --for-release 2>/dev/null || true)
  if [[ -n "$keychain_update_key" ]]; then
    FILICON_UPDATE_PRIVATE_KEY_BASE64="$keychain_update_key"
  fi
fi
if [[ "$release_tier" == production ]]; then
  [[ "$sign_identity" == "Developer ID Application:"* ]] \
    || die "production releases require SIGN_IDENTITY='Developer ID Application: …'"
  [[ -n "$notary_profile" ]] \
    || die "production releases require NOTARY_PROFILE"
  [[ -n "$feed_base_url" ]] \
    || die "production releases require FEED_BASE_URL"
  [[ -n ${FILICON_UPDATE_PRIVATE_KEY_BASE64:-} ]] \
    || die "production releases require FILICON_UPDATE_PRIVATE_KEY_BASE64"
  command -v xcrun >/dev/null || die "xcrun is required for production releases"
  command -v spctl >/dev/null || die "spctl is required for production releases"
  xcrun --find notarytool >/dev/null || die "notarytool is unavailable"
  xcrun --find stapler >/dev/null || die "stapler is unavailable"
  /usr/bin/security find-identity -v -p codesigning \
    | /usr/bin/grep -F -- "$sign_identity" >/dev/null \
    || die "SIGN_IDENTITY is not available in the signing keychain"
fi

# Optional local-tier signing services must also fail before the release
# directory or app bundle is touched. This keeps a typo from producing a
# partially notarized/feedless artifact that resembles a publishable build.
if [[ -n "$notary_profile" && "$sign_identity" == "-" ]]; then
  die "NOTARY_PROFILE requires a non-ad-hoc SIGN_IDENTITY"
fi
packaged_update_feed_url=
packaged_update_public_key=
if [[ -n "$feed_base_url" ]]; then
  [[ -n ${FILICON_UPDATE_PRIVATE_KEY_BASE64:-} ]] || die "FILICON_UPDATE_PRIVATE_KEY_BASE64 is required when FEED_BASE_URL is set"
  packaged_update_feed_url="${feed_base_url%/}/$channel.json"
  packaged_update_public_key=$(print -rn -- "$FILICON_UPDATE_PRIVATE_KEY_BASE64" \
    | /usr/bin/env -u FILICON_UPDATE_PRIVATE_KEY_BASE64 "$script_dir/derive-update-public-key.swift") \
    || die "could not derive the packaged Ed25519 public key"
  if [[ -n "$previous_release_app" && "$previous_public_key" != "$packaged_update_public_key" ]]; then
    die "The update signing key does not match the public key trusted by PREVIOUS_RELEASE_APP"
  fi
fi

verify_resumable_app() {
  local signed_app=$1
  local info_plist="$signed_app/Contents/Info.plist"
  local component requirement actual_feed actual_key
  local -a match
  [[ "$sign_identity" =~ ' \(([A-Z0-9]{10})\)$' ]] \
    || die "could not determine the Developer ID signing team from SIGN_IDENTITY"
  requirement='=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
  requirement+=' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  requirement+=" and certificate leaf[subject.OU] = \"$match[1]\""

  "$script_dir/verify-package.sh" --app "$signed_app" --version "$version" --build "$build_number"
  for component in "$signed_app" \
    "$signed_app/Contents/Helpers/FiliconLocalToolHelper" \
    "$signed_app/Contents/Helpers/FiliconUpdateHelper" \
    "$signed_app/Contents/XPCServices/FiliconLocalToolService.xpc"; do
    /usr/bin/codesign --verify --strict -R "$requirement" "$component" \
      || die "resumed release requires Developer ID signatures from the configured team: $component"
  done

  actual_feed=$(/usr/bin/plutil -extract FiliconUpdateFeedURL raw -o - "$info_plist") \
    || die "resumed app has no packaged update feed URL"
  [[ "$actual_feed" == "$packaged_update_feed_url" ]] \
    || die "resumed app's packaged update feed URL does not match this release"
  actual_key=$(/usr/bin/plutil -extract FiliconUpdatePublicKeyBase64 raw -o - "$info_plist") \
    || die "resumed app has no packaged update public key"
  [[ "$actual_key" == "$packaged_update_public_key" ]] \
    || die "resumed app's update public key does not match the release signing key"
  "$script_dir/generate-update-feed.swift" --resolve-minimum-system "$info_plist" "$minimum_system" >/dev/null \
    || die "resumed app's minimum macOS version exceeds the release minimum"
}

dist_dir="$project_dir/dist"
release_dir="$dist_dir/release-$version-$build_number"
[[ ! -L "$dist_dir" && ( ! -e "$dist_dir" || -d "$dist_dir" ) ]] \
  || die "dist must be a regular directory: $dist_dir"

if [[ -e "$release_dir" || -L "$release_dir" ]]; then
  [[ -d "$release_dir" && ! -L "$release_dir" ]] \
    || die "release destination is not a regular directory: $release_dir"
  first_release_entry=$(find "$release_dir" -mindepth 1 -maxdepth 1 -print -quit)
  [[ -z "$first_release_entry" ]] \
    || die "release destination is not empty; refusing to mix artifacts: $release_dir"
fi
if (( preflight_only )); then
  if [[ -n "$resume_app" ]]; then
    verify_resumable_app "$resume_app"
  fi
  print -r -- "Release preflight passed for $version ($build_number), macOS $minimum_system or later"
  exit 0
fi
mkdir -p "$dist_dir"
work_dir=$(mktemp -d "$dist_dir/.release-$version-$build_number.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT
artifacts="$work_dir/artifacts"
mkdir "$artifacts"
app_path="$artifacts/Filicon.app"
zip_path="$artifacts/Filicon-$version-$build_number.zip"
dmg_path="$artifacts/Filicon-$version-$build_number.dmg"
if [[ -n "$resume_app" ]]; then
  /usr/bin/ditto "$resume_app" "$app_path"
  verify_resumable_app "$app_path"
  print -r -- "Resuming release from a verified copy of the signed app"
else
  SIGN_IDENTITY="$sign_identity" VERSION="$version" BUILD_NUMBER="$build_number" CONFIGURATION="$configuration" \
    BUNDLE_PATH="$app_path" FILICON_LIMITED_BETA=0 \
    FILICON_UPDATE_FEED_URL="$packaged_update_feed_url" \
    FILICON_UPDATE_PUBLIC_KEY_BASE64="$packaged_update_public_key" \
    "$script_dir/package-app.sh"
fi

if [[ -n "$notary_profile" ]]; then
  if [[ "$sign_identity" == "-" ]]; then
    print -u2 "SIGN_IDENTITY must be a Developer ID Application identity when NOTARY_PROFILE is set"
    exit 2
  fi
  if [[ -n "$resume_app" ]] && xcrun stapler validate "$app_path" >/dev/null 2>&1; then
    print -r -- "Reusing existing app notarization ticket"
  else
    temporary_zip="$work_dir/notarization-upload.zip"
    /usr/bin/ditto -c -k --keepParent "$app_path" "$temporary_zip"
    xcrun notarytool submit "$temporary_zip" --keychain-profile "$notary_profile" --wait
    xcrun stapler staple "$app_path"
  fi
else
  print "Local release tier: producing an explicitly non-notarized artifact"
fi

# Re-verify after any optional notarization/stapling step.  package-app.sh
# verifies the freshly assembled bundle; this second check ensures the final
# release bundle still contains the expected plist metadata, nested XPC
# service, entitlements, and strict code signature.
"$script_dir/verify-package.sh" --app "$app_path" --version "$version" --build "$build_number"
if [[ ${RUN_LAUNCH_SMOKE:-0} == 1 ]]; then
  "$script_dir/smoke-launch.sh" "$app_path"
fi

/usr/bin/ditto -c -k --keepParent "$app_path" "$zip_path"
staging_dir="$work_dir/disk-image"
mkdir "$staging_dir"
/usr/bin/ditto "$app_path" "$staging_dir/Filicon.app"
/bin/ln -s /Applications "$staging_dir/Applications"
hdiutil create -fs HFS+ -srcfolder "$staging_dir" -volname Filicon -format UDZO "$dmg_path"

if [[ "$sign_identity" != "-" ]]; then
  codesign --force --timestamp --sign "$sign_identity" "$dmg_path"
fi
if [[ -n "$notary_profile" ]]; then
  xcrun notarytool submit "$dmg_path" --keychain-profile "$notary_profile" --wait
  xcrun stapler staple "$dmg_path"
fi

if [[ -n "$feed_base_url" ]]; then
  print -rn -- "$FILICON_UPDATE_PRIVATE_KEY_BASE64" \
    | "$script_dir/generate-update-feed.swift" --sign-from-stdin "$channel" "$version" "$build_number" "$minimum_system" \
    "$artifact_base_url" "$zip_path" "$artifacts/$channel.json"
else
  print "Local release tier: FEED_BASE_URL is unset; update feed generation was skipped"
fi

codesign --verify --deep --strict --verbose=1 "$app_path"
if [[ -n "$notary_profile" ]]; then
  spctl --assess --type execute --verbose=2 "$app_path"
  xcrun stapler validate "$app_path"
  xcrun stapler validate "$dmg_path"
fi
release_verify_args=(
  --zip "$zip_path"
  --dmg "$dmg_path"
  --version "$version"
  --build "$build_number"
  --require-applications-link
)
if [[ -n "$notary_profile" ]]; then
  release_verify_args+=(--require-gatekeeper)
fi
if [[ -n "$feed_base_url" ]]; then
  release_verify_args+=(--feed "$artifacts/$channel.json" --feed-url "$packaged_update_feed_url" \
    --artifact-base-url "$artifact_base_url" --channel "$channel" --minimum-system "$minimum_system")
fi
"$script_dir/verify-release-artifacts.sh" "${release_verify_args[@]}"

manifest_path="$artifacts/SHA256SUMS"
manifest_inputs=("${zip_path:t}" "${dmg_path:t}")
if [[ -f "$artifacts/$channel.json" ]]; then
  manifest_inputs+=("$channel.json")
fi
(
  cd "$artifacts"
  /usr/bin/shasum -a 256 "${manifest_inputs[@]}"
) > "$manifest_path"
# On the same volume, rename publishes the verified directory in one step.
# A concurrent run that already published files makes this rename fail.
python3 - "$artifacts" "$release_dir" <<'PY' || die "could not finalize release artifacts"
import os
import sys

os.rename(sys.argv[1], sys.argv[2])
PY
print "Created release artifacts in $release_dir"
if [[ -n "$previous_feed_url" && "$previous_feed_url" != "$packaged_update_feed_url" ]]; then
  print -r -- "Previous installs also check $previous_feed_url"
fi
