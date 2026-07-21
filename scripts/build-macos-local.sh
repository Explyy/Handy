#!/bin/zsh

set -euo pipefail

readonly signing_identity="Handy Local Development"
readonly login_keychain="${HOME}/Library/Keychains/login.keychain-db"
readonly source_repo="${0:A:h:h}"
readonly embedded_source_repo="${HANDY_SOURCE_REPO_OVERRIDE:-${source_repo}}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  print -u2 "build:macos:local is available only on macOS."
  exit 1
fi

if ! security find-identity -v -p codesigning "${login_keychain}" \
  | rg -q "\"${signing_identity}\""; then
  print -u2 "Signing identity '${signing_identity}' is missing from the login keychain."
  exit 2
fi

# Tauri signs the inner executable and then the app bundle. macOS otherwise asks
# for the same Keychain password twice. Read the ACL first and stop without
# invoking codesign when its partition list is not yet configured.
keychain_dump="$(security dump-keychain -a "${login_keychain}" 2>/dev/null)"
key_hash="$(
  print -r -- "${keychain_dump}" \
    | awk -v identity="${signing_identity}" '
        index($0, "\"alis\"<blob>=\"" identity "\"") { certificate = 1; next }
        certificate && /"hpky"<blob>=0x[0-9A-F]{40}/ {
          match($0, /0x[0-9A-F]{40}/)
          print substr($0, RSTART + 2, 40)
          exit
        }
      '
)"

if [[ -z "${key_hash}" ]]; then
  print -u2 "Could not locate the private key for '${signing_identity}'."
  exit 3
fi

key_acl="$(print -r -- "${keychain_dump}" | rg -B 12 -A 45 "0x${key_hash}" | head -n 60)"
missing_partitions=()
for partition in "apple-tool:" "apple:" "codesign:"; do
  if [[ "${key_acl}" != *"${partition}"* ]]; then
    missing_partitions+=("${partition}")
  fi
done

if (( ${#missing_partitions[@]} > 0 )); then
  print -u2 "Local signing is not configured for password-free builds."
  print -u2 "Missing Keychain partitions: ${missing_partitions[*]}"
  print -u2 "Build stopped before codesign, so macOS will not show duplicate password prompts."
  exit 4
fi

export APPLE_SIGNING_IDENTITY="${signing_identity}"
export HANDY_CUSTOM_BUILD="1"
export HANDY_SOURCE_REPO="${embedded_source_repo}"
exec bunx tauri build --bundles app \
  --config '{"bundle":{"createUpdaterArtifacts":false}}' "$@"
