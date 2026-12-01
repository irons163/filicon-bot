#!/bin/zsh
unsetopt xtrace
set -euo pipefail

script_name=${0:t}
script_dir=${0:A:h}

die() {
  print -u2 -- "$script_name: $*"
  exit 2
}

usage() {
  print -u2 -- "usage: $script_name --zip PATH --dmg PATH --version VERSION --build BUILD [--require-gatekeeper] [--require-applications-link] [--feed PATH --feed-url HTTPS_URL --artifact-base-url HTTPS_URL --channel CHANNEL --minimum-system VERSION [--sign-feed | --sign-feed-from-keychain | --verify-published]]"
  exit 2
}

zip_input=
dmg_input=
version=
build=
require_gatekeeper=0
require_applications_link=0
sign_feed=
verify_published=0
feed_path=
feed_url=
artifact_base_url=
channel=
minimum_system=
while (( $# > 0 )); do
  case "$1" in
    --zip) (( $# >= 2 )) || usage; zip_input=$2; shift 2 ;;
    --dmg) (( $# >= 2 )) || usage; dmg_input=$2; shift 2 ;;
    --version) (( $# >= 2 )) || usage; version=$2; shift 2 ;;
    --build) (( $# >= 2 )) || usage; build=$2; shift 2 ;;
    --feed) (( $# >= 2 )) || usage; feed_path=$2; shift 2 ;;
    --feed-url) (( $# >= 2 )) || usage; feed_url=$2; shift 2 ;;
    --artifact-base-url) (( $# >= 2 )) || usage; artifact_base_url=$2; shift 2 ;;
    --channel) (( $# >= 2 )) || usage; channel=$2; shift 2 ;;
    --minimum-system) (( $# >= 2 )) || usage; minimum_system=$2; shift 2 ;;
    --require-gatekeeper) require_gatekeeper=1; shift ;;
    --require-applications-link) require_applications_link=1; shift ;;
    --verify-published)
      verify_published=1
      require_gatekeeper=1
      require_applications_link=1
      shift
      ;;
    --sign-feed|--sign-feed-from-keychain)
      [[ -z "$sign_feed" ]] || usage
      sign_feed=$1
      require_gatekeeper=1
      shift
      ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

[[ -n "$zip_input" && -n "$dmg_input" && -n "$version" && -n "$build" ]] || usage
# Keep the explicitly supplied key out of artifact inspection subprocesses.
typeset +x FILICON_UPDATE_PRIVATE_KEY_BASE64
[[ -f "$zip_input" && ! -L "$zip_input" ]] || die "ZIP is missing or symlinked: $zip_input"
[[ -f "$dmg_input" && ! -L "$dmg_input" ]] || die "DMG is missing or symlinked: $dmg_input"
if (( verify_published )); then
  [[ -z "$sign_feed" && -n "$feed_path" ]] || usage
  [[ "${feed_path:t}" == "$channel.json" && "${zip_input:t}" == *.zip && "${dmg_input:t}" == *.dmg ]] || usage
  for archive_name in "${zip_input:t}" "${dmg_input:t}"; do
    [[ "$archive_name" =~ '^[A-Za-z0-9][A-Za-z0-9._-]*$' ]] || die "published files require URL-safe basenames"
  done
  for url in "$feed_url" "$artifact_base_url"; do
    print -rn -- "$url" | python3 "$script_dir/validate-release-url.py" \
      || die "published release URLs must be credential-free HTTPS URLs"
  done
fi
if [[ -n "$sign_feed$feed_path$feed_url$artifact_base_url$channel$minimum_system" ]]; then
  [[ -n "$feed_path" && -n "$feed_url" && -n "$artifact_base_url" && \
     -n "$channel" && -n "$minimum_system" ]] || usage
  if [[ -n "$sign_feed" ]]; then
    if [[ "$sign_feed" == --sign-feed && -z ${FILICON_UPDATE_PRIVATE_KEY_BASE64:-} ]]; then
      die "--sign-feed requires FILICON_UPDATE_PRIVATE_KEY_BASE64"
    fi
    [[ ! -e "$feed_path" && ! -L "$feed_path" && -d "${feed_path:h}" ]] \
      || die "--sign-feed requires an unused output path in an existing directory"
  else
    [[ -f "$feed_path" && ! -L "$feed_path" ]] || die "feed is missing or symlinked: $feed_path"
  fi
fi

temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/filicon-release-verify.XXXXXX")
mount_point="$temporary_root/mounted"
zip_root="$temporary_root/zip"
mkdir -p "$mount_point" "$zip_root"
mounted=0
pending_feed_root=
cleanup() {
  if (( mounted == 1 )); then
    hdiutil detach "$mount_point" -quiet >/dev/null 2>&1 || true
  fi
  /bin/rm -rf -- "$temporary_root"
  if [[ -n "$pending_feed_root" ]]; then /bin/rm -rf -- "$pending_feed_root"; fi
}
trap cleanup EXIT

verified_zip=$zip_input
verified_dmg=$dmg_input
verified_feed=$feed_path
if [[ -n "$sign_feed" ]] || (( verify_published )); then
  # Keep the checks, signature or public comparison on the same bytes
  # even if an input is replaced midway through the operation.
  mkdir "$temporary_root/artifacts"
  verified_zip="$temporary_root/artifacts/${zip_input:t}"
  verified_dmg="$temporary_root/artifacts/${dmg_input:t}"
  [[ "$verified_zip" != "$verified_dmg" ]] || die "ZIP and DMG filenames must differ"
  /bin/cp -p -- "$zip_input" "$verified_zip"
  /bin/cp -p -- "$dmg_input" "$verified_dmg"
fi
if (( verify_published )); then
  verified_feed="$temporary_root/artifacts/${feed_path:t}"
  /bin/cp -p -- "$feed_path" "$verified_feed"
fi
/usr/bin/ditto -x -k "$verified_zip" "$zip_root"
zip_app="$zip_root/Filicon.app"
[[ -d "$zip_app" && ! -L "$zip_app" ]] || die "ZIP does not contain Filicon.app at its root"
"$script_dir/verify-package.sh" --app "$zip_app" --version "$version" --build "$build"

hdiutil attach -nobrowse -readonly -mountpoint "$mount_point" "$verified_dmg" >/dev/null
mounted=1
dmg_app="$mount_point/Filicon.app"
[[ -d "$dmg_app" && ! -L "$dmg_app" ]] || die "DMG does not contain Filicon.app at its root"
applications_link="$mount_point/Applications"
if (( require_applications_link )) || [[ -e "$applications_link" || -L "$applications_link" ]]; then
  [[ -L "$applications_link" && "$(/usr/bin/readlink "$applications_link")" == /Applications ]] \
    || die "DMG Applications shortcut must point to /Applications"
fi
"$script_dir/verify-package.sh" --app "$dmg_app" --version "$version" --build "$build"
/usr/bin/diff -qr --no-dereference "$zip_app" "$dmg_app" >/dev/null \
  || die "ZIP and DMG contain different Filicon.app bundles"

if [[ -n "$sign_feed" ]]; then
  "$script_dir/generate-update-feed.swift" --resolve-minimum-system "$zip_app/Contents/Info.plist" "$minimum_system" >/dev/null
fi

if (( require_gatekeeper == 1 )); then
  /usr/bin/codesign --verify --strict "$verified_dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$verified_dmg"
  spctl --assess --type execute --verbose=2 "$zip_app"
  spctl --assess --type execute --verbose=2 "$dmg_app"
  xcrun stapler validate "$zip_app"
  xcrun stapler validate "$verified_dmg"
fi

if [[ -n "$sign_feed" ]]; then
  pending_feed_root=$(mktemp -d "${feed_path:h}/.filicon-feed.XXXXXX")
  verified_feed="$pending_feed_root/${feed_path:t}"
  if [[ "$sign_feed" == --sign-feed-from-keychain ]]; then
    "$script_dir/read-update-feed-key.swift" --for-release
  else
    print -rn -- "$FILICON_UPDATE_PRIVATE_KEY_BASE64"
  fi | "$script_dir/generate-update-feed.swift" --sign-from-stdin "$channel" "$version" "$build" \
      "$minimum_system" "$artifact_base_url" "$verified_zip" "$verified_feed" >/dev/null
fi
if [[ -n "$verified_feed" ]]; then
  "$script_dir/generate-update-feed.swift" --verify "$channel" "$version" "$build" "$minimum_system" \
    "$artifact_base_url" "$verified_zip" "$verified_feed" "$feed_url" \
    "$zip_app/Contents/Info.plist" "$dmg_app/Contents/Info.plist"
fi
if [[ -n "$sign_feed" ]]; then
  /usr/bin/cmp -s "$zip_input" "$verified_zip" && /usr/bin/cmp -s "$dmg_input" "$verified_dmg" \
    || die "candidate files changed during verification"
  # Linking in the destination directory is atomic and rejects any existing
  # file, symlink, or directory at the final output path.
  python3 -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$verified_feed" "$feed_path"
  print -r -- "Verified signed update manifest: $feed_path"
fi
if (( verify_published )); then
  download_and_compare() {
    local expected=$1 url=$2 label=$3
    local bytes response
    bytes=$(/usr/bin/stat -f %z "$expected")
    response=$(curl --disable --silent --show-error --fail --location --globoff --max-redirs 8 \
        --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 180 \
        --max-filesize "$bytes" --output "$temporary_root/public-download" --write-out '%{http_code}' "$url") \
      || die "could not download public $label"
    [[ "$response" == 200 ]] || die "public $label returned HTTP $response"
    /usr/bin/cmp -s "$expected" "$temporary_root/public-download" || die "public $label differs from the verified local copy"
  }

  # Check the stable route first so an older GitHub Latest release fails
  # before fetching the larger files. Only the verified local paths and
  # configured URL are used to construct download destinations.
  download_and_compare "$verified_feed" "$feed_url" "update manifest"
  download_and_compare "$verified_zip" "${artifact_base_url%/}/${zip_input:t}" "ZIP"
  download_and_compare "$verified_dmg" "${artifact_base_url%/}/${dmg_input:t}" "DMG"
  {
    for verified_asset in "$verified_zip" "$verified_dmg" "$verified_feed"; do
      digest=$(/usr/bin/shasum -a 256 < "$verified_asset")
      print -r -- "${digest%% *}  ${verified_asset:t}"
    done
  } > "$temporary_root/SHA256SUMS"
  download_and_compare "$temporary_root/SHA256SUMS" "${artifact_base_url%/}/SHA256SUMS" "SHA256SUMS"
  /usr/bin/cmp -s "$zip_input" "$verified_zip" && /usr/bin/cmp -s "$dmg_input" "$verified_dmg" \
    && /usr/bin/cmp -s "$feed_path" "$verified_feed" || die "local release files changed during verification"
  print "Verified the public update manifest, ZIP, DMG and SHA256SUMS"
fi

print "Verified clean-install artifacts: ZIP and read-only DMG"
