#!/bin/bash
# Signs SaveMax.app and the Share button inside it. Used by GitHub Actions, on macOS:
#   CERT, CERT_PASSWORD, APP_PROFILE and SHARE_PROFILE come from the secrets listed in ios.yml.
set -euo pipefail

app="$1"
share="$app/PlugIns/SaveMaxShare.appex"
work="$(mktemp -d)"
keychain="$work/sign.keychain-db"
keychain_password="$(uuidgen)"
trap 'security delete-keychain "$keychain" 2>/dev/null || true; rm -rf "$work"' EXIT

fail() { echo "::error::$1"; exit 1; }

echo "$CERT" | base64 --decode > "$work/cert.p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work/cert.p12" -k "$keychain" -P "$CERT_PASSWORD" -T /usr/bin/codesign >/dev/null \
  || fail "The certificate didn't open. Is IOS_CERT_PASSWORD the password of that .p12?"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" login.keychain-db
identity="$(security find-identity -v -p codesigning "$keychain" | awk '/[0-9A-F]{40}/ {print $2; exit}')"
[ -n "$identity" ] || fail "There's no usable signing certificate with a private key in the .p12"

# sign <bundle> <profile, base64> <bundle ID>
sign() {
  local name="${3##*.}" profile="$1/embedded.mobileprovision"
  echo "$2" | base64 --decode > "$profile"
  security cms -D -i "$profile" > "$work/$name.plist" || fail "The profile for $3 can't be read"
  /usr/libexec/PlistBuddy -x -c "Print :Entitlements" "$work/$name.plist" > "$work/$name.entitlements"
  local team given
  team="$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$work/$name.plist")"
  given="$(/usr/libexec/PlistBuddy -c "Print :application-identifier" "$work/$name.entitlements")"
  # The app reads its settings and sign-ins under this team's name.
  [ "$team" = "C295W4CBW6" ] || fail "The profile for $3 is of team $team, but the app is set up for C295W4CBW6"
  case "$given" in
    "$team.$3") ;;
    "$team.*") /usr/libexec/PlistBuddy -c "Set :application-identifier $team.$3" "$work/$name.entitlements" ;;
    *) fail "This profile is for $given, not for $3" ;;
  esac
  # Profiles allow every group of the team; the app and the Share button use this one.
  /usr/libexec/PlistBuddy -c "Delete :keychain-access-groups" "$work/$name.entitlements" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" \
    -c "Add :keychain-access-groups:0 string $team.com.metesahin.savemax.shared" "$work/$name.entitlements"
  codesign --force --sign "$identity" --keychain "$keychain" --entitlements "$work/$name.entitlements" "$1"
}

# Inside out: the Share button first, then the app around it.
sign "$share" "$SHARE_PROFILE" com.metesahin.savemax.share
sign "$app" "$APP_PROFILE" com.metesahin.savemax
codesign --verify --deep --strict "$app"
echo "Signed."
