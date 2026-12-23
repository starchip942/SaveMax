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

fail() { echo "::error::$1" >&2; exit 1; }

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

# read_profile <name> <profile, base64>: unpacks it and prints the ID it's for
read_profile() {
  echo "$2" | base64 --decode > "$work/$1.mobileprovision"
  security cms -D -i "$work/$1.mobileprovision" > "$work/$1.plist" 2>/dev/null || fail "The $1 profile can't be read"
  /usr/libexec/PlistBuddy -x -c "Print :Entitlements" "$work/$1.plist" > "$work/$1.entitlements"
  local id team
  id="$(/usr/libexec/PlistBuddy -c "Print :application-identifier" "$work/$1.entitlements")"
  team="${id%%.*}"
  # The app keeps its settings and sign-ins under this team's name.
  [ "$team" = "C295W4CBW6" ] || fail "The $1 profile is of team $team, but the app is set up for C295W4CBW6"
  id="${id#*.}"
  case "$id" in *"*"*) fail "The $1 profile is a wildcard; it has to be for one ID" ;; esac
  echo "$id"
}

# sign <name> <bundle> <ID>: the bundle takes over the ID its profile is for
sign() {
  cp "$work/$1.mobileprovision" "$2/embedded.mobileprovision"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $3" "$2/Info.plist"
  # Profiles allow every keychain group of the team; the app and the Share button use this one.
  /usr/libexec/PlistBuddy -c "Delete :keychain-access-groups" "$work/$1.entitlements" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" \
    -c "Add :keychain-access-groups:0 string C295W4CBW6.com.metesahin.savemax.shared" "$work/$1.entitlements"
  codesign --force --sign "$identity" --keychain "$keychain" --entitlements "$work/$1.entitlements" "$2"
}

app_id="$(read_profile app "$APP_PROFILE")"
share_id="$(read_profile share "$SHARE_PROFILE")"
case "$share_id" in
  "$app_id".*) ;;
  *) fail "The Share button's ID ($share_id) has to start with the app's ID ($app_id). Are the two profiles swapped?" ;;
esac

# Inside out: the Share button first, then the app around it.
sign share "$share" "$share_id"
sign app "$app" "$app_id"
codesign --verify --deep --strict "$app"
echo "Signed."
