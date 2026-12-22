#!/usr/bin/env bash
# Production builds for Flutter apps and native Xcode (iOS) apps: bump the version, build, commit, upload.
# Run `release help` for usage. The help text lives in print_help below; keep it in sync with the code.

set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# A file's permission bits as an octal number such as 600; empty when they cannot be read.
# GNU stat takes -c, macOS stat takes -f. Anything that is not a number is dropped.
file_mode() {
  local m
  m="$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || true)"
  case "$m" in ''|*[!0-7]*) return 0 ;; esac
  echo "$m"
}

print_help() {
  cat <<'HELP'
release: build and ship an app to TestFlight and Google Play
  Flutter apps (pubspec.yaml): iOS and Android.  Native Xcode apps (an .xcodeproj): iOS.

USAGE
  release                          ask each question in turn
  release <bump> [options]         run without questions
  release clean [options]          delete old builds
  release undo [options]           take back the last release (commit, tag, build files)
  release setup                    choose flavor, entry point and compile-time flags (saved in release.config)
  release signing <file>           remember the Android signing file
  release update                   install the latest release-tools (alias: upgrade)
  release doctor                   check the tools, signing file and upload settings
  release help                     show this help

BUMPS
  patch | minor | major    raise the version name and the build number
  build                    raise only the build number (after a rejected binary)
  current                  no bump: build another platform of the current version
  upload                   no build: upload what is already built for the current version

OPTIONS (builds and uploads)
  --ios, --android         one platform only (default: both; for `upload`, whatever was built)
  --upload                 upload to TestFlight / Play after building
  --dry-run                show the plan and change nothing
  --no-commit              leave the version bump uncommitted (default: commit pubspec.yaml)
  --tag                    tag the release commit as <app>/v<version> (default: no tag)
  --allow-dirty            allow unrelated uncommitted changes (only pubspec.yaml is committed)
  --rollback-on-failure    if every upload fails, undo the release (default: keep the build for a retry)
  --flavor=NAME            build this flavor (overrides release.config)
  --target=FILE            entry point, like flutter's --target
  --define=KEY=VALUE       a compile-time value, like --dart-define (repeat for more)
  --define-from-file=FILE  like --dart-define-from-file
  --skip-tests             do not run the tests (analyze, or the CI checks, still run)
  --reupload               upload again even if this version was marked as uploaded (it never showed up)
  --verbose                show fastlane's own output during uploads instead of the progress line

CLEAN OPTIONS
  --keep N                 builds to keep, newest first (default: 3; the current version always stays)
  --dry-run                list what would be deleted
  --yes, -y                do not ask first

UNDO OPTIONS
  --yes, -y                do not ask first
  --force                  undo even though a platform was already uploaded (its build number stays taken)

EXAMPLES
  release                              interactive release
  release patch --upload               patch release, upload both platforms
  release minor --android --tag        Android-only minor release, tagged
  release current --ios --upload       build and upload iOS for the version already released
  release upload                       retry an upload without rebuilding
  release undo                         take back the last release if it was never pushed or uploaded
  release clean --dry-run              see what old builds would be removed

FILES
  pubspec.yaml                         Flutter: the version lives here (X.Y.Z+N); the app name comes from it
  <App>.xcodeproj/project.pbxproj      Xcode: MARKETING_VERSION + CURRENT_PROJECT_VERSION, the same in every target
  ci_scripts/ci_post_clone.sh          Xcode: run before the tests, as Xcode Cloud would
  android/app/build.gradle.kts         the Android package is read from applicationId
  release.config                       optional per-app overrides as KEY=value lines (read, not run):
                                       APP_NAME, ANDROID_PACKAGE, TAG_PREFIX, KEYSTORE_PROPERTIES,
                                       FLAVOR, TARGET, DART_DEFINE_FROM_FILE, DART_DEFINES (KEY=VALUE KEY=VALUE),
                                       XCODE_PROJECT, XCODE_SCHEME, IOS_TEST_DESTINATION, XCODE_AUTH=account
  ~/.config/release-tools/config       the signing file path, set once by `release signing`
  <install>/fastlane/.env              App Store Connect and Play credentials (see .env.example)
  build/releases/<version>/            the IPA and AAB of each release
  .git/release-tools/<app id>/uploaded-*  records of what reached a store (kept out of build/ and of commits)
HELP
}

# Help goes to stdout when asked for, to stderr when it follows an error.
usage() {
  if [ "${1:-0}" = 0 ]; then print_help; else print_help >&2; fi
  exit "${1:-0}"
}
case " ${1:-} " in " help " | " -h " | " --help ") usage 0 ;; esac
case " $* " in *" -h "* | *" --help "*) usage 0 ;; esac

# The Android signing file is machine-level: remembered once in ~/.config/release-tools/config.
GLOBAL_CONFIG="$HOME/.config/release-tools/config"

# Warn when a secrets file can be read by other local users.
warn_loose() {
  local mode
  mode="$(file_mode "$1")"
  if [ -n "$mode" ] && [ $((mode % 100)) -ne 0 ]; then
    echo "warning: $1 is readable by other users (mode $mode); run: chmod 600 \"$1\"" >&2
  fi
}

# Check the signing file has every key Gradle needs, and that the keystore it points to exists.
check_signing_file() {
  local key missing=""
  for key in KEY_ALIAS KEY_PATH KEY_STORE_PASSWORD KEY_PASSWORD; do
    [ -n "$(prop_java "$1" "$key")" ] || missing="$missing $key"
  done
  [ -z "$missing" ] || die "$1 is missing:$missing"
  local jks
  jks="$(prop_java "$1" KEY_PATH)"; jks="${jks/#\~/$HOME}"
  [ -f "$jks" ] || die "KEY_PATH in $1 is not a file: $jks"
  warn_loose "$1"
  warn_loose "$jks"
}

# A value from the signing file exactly as Gradle reads it (java.util.Properties): "key = value", "key: value"
# and "key=value" all work, leading spaces after the separator are dropped, but trailing spaces and quotes are
# kept and a backslash escapes the next character. The .env file below is read the way fastlane reads it instead.
prop_java() {
  local v
  v="$(sed -n -E "s/^[[:space:]]*$2[[:space:]]*[=:][[:space:]]*//p" "$1" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
  case "$v" in
    *\\*) v="$(printf '%s' "$v" | perl -pe 's/\\(.)/$1/g' 2>/dev/null || printf '%s' "$v")" ;;
  esac
  printf '%s' "$v"
}

# A "KEY=value" line from a file: surrounding spaces, quotes and carriage returns removed, as fastlane's loader does.
value_in() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1 | tr -d '\r' \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\\(.*\\)'\$/\\1/" || true
}

# Runs a command and stops it after N seconds, so a broken stub can never hang the tool (macOS has no
# `timeout`). Returns 124 when it had to be stopped.
run_with_timeout() {
  local secs="$1" pid killer rc
  shift
  "$@" & pid=$!
  ( sleep "$secs"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 & killer=$!
  wait "$pid" 2>/dev/null && rc=0 || rc=$?
  kill "$killer" 2>/dev/null || true
  [ "$rc" -lt 128 ] || return 124
  return "$rc"
}

# Every usable jarsigner, one per line: the one on PATH, JAVA_HOME's, then Android Studio's. Gradle may use any
# of them, so a password counts as good if any accepts it. macOS ships a stub at /usr/bin/jarsigner that only
# complains when no JDK is installed, so each candidate must actually print its usage.
find_jarsigners() {
  local c seen=""
  for c in "$(command -v jarsigner 2>/dev/null || true)" "${JAVA_HOME:+$JAVA_HOME/bin/jarsigner}" \
           "/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/jarsigner" \
           "$HOME/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/jarsigner"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    case "$seen" in *"|$c|"*) continue ;; esac
    seen="$seen|$c|"
    run_with_timeout 5 "$c" -help 2>&1 | grep -qi usage && echo "$c"
  done
  return 0
}

# Opens the keystore with the passwords from a signing file by signing a throwaway zip, which is what a real
# release does. Prints one word: ok | incomplete | no-tool | store | key | alias | other. Passwords go to the JDK
# through environment variables, never on a command line, and are never printed. With several JDKs available it
# is ok when any accepts them, and otherwise reports what the first one said.
keystore_check() {
  local f="$1" alias sp kp jks tools tool tmp out first=""
  local -x JT_STOREPASS JT_KEYPASS          # exported only for this function's children
  alias="$(prop_java "$f" KEY_ALIAS)"; sp="$(prop_java "$f" KEY_STORE_PASSWORD)"
  kp="$(prop_java "$f" KEY_PASSWORD)"; jks="$(prop_java "$f" KEY_PATH)"; jks="${jks/#\~/$HOME}"
  JT_STOREPASS="$sp"; JT_KEYPASS="$kp"
  if [ -z "$alias" ] || [ -z "$sp" ] || [ -z "$kp" ] || [ ! -f "$jks" ]; then echo incomplete; return 0; fi
  tools="$(find_jarsigners)"
  if [ -z "$tools" ] || ! command -v zip >/dev/null; then echo no-tool; return 0; fi
  tmp="$(mktemp -d)"
  while IFS= read -r tool; do
    ( cd "${tmp:?}" && echo x > a.txt && rm -f t.zip && zip -q t.zip a.txt )
    out="$(run_with_timeout 30 "$tool" -keystore "$jks" -storepass:env JT_STOREPASS \
            -keypass:env JT_KEYPASS "${tmp:?}/t.zip" "$alias" 2>&1)" && { rm -rf "${tmp:?}"; echo ok; return 0; }
    case "$out" in
      *"password was incorrect"* | *"Keystore was tampered"*) [ -n "$first" ] || first=store ;;
      *"not a private key"* | *"Cannot recover key"* | *"UnrecoverableKey"* | *"Get Key failed"* | *"padded"*) [ -n "$first" ] || first=key ;;
      *"Certificate chain not found"* | *"does not exist"* | *"No key"*) [ -n "$first" ] || first=alias ;;
      *) [ -n "$first" ] || first=other ;;
    esac
  done <<<"$tools"
  rm -rf "${tmp:?}"
  echo "$first"
}

saved_signing_path() { sed -n 's/^KEYSTORE_PROPERTIES=//p' "$GLOBAL_CONFIG" 2>/dev/null | head -n 1 || true; }

save_signing_path() {
  local p="${1/#\~/$HOME}"
  [ -f "$p" ] || die "not a file: $p"
  p="$(cd "$(dirname "$p")" && pwd)/$(basename "$p")"
  mkdir -p "$(dirname "$GLOBAL_CONFIG")"
  printf 'KEYSTORE_PROPERTIES=%s\n' "$p" > "$GLOBAL_CONFIG"
  KEYSTORE_PROPERTIES="$p"
}

if [ "${1:-}" = "signing" ]; then
  save_signing_path "${2:?usage: release signing /path/to/keystore.properties}"
  echo "signing file saved: $KEYSTORE_PROPERTIES"
  exit 0
fi

# TOOLS_DIR is this repo (shared Fastfile, credentials). `release` is usually a symlink, so resolve it.
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
  LINK="$(readlink "$SELF")"
  case "$LINK" in /*) SELF="$LINK" ;; *) SELF="$(dirname "$SELF")/$LINK" ;; esac
done
TOOLS_DIR="$(cd "$(dirname "$SELF")" && pwd)"
FASTFILE="$TOOLS_DIR/fastlane/Fastfile"

# `release update`: fast-forward the install to the latest commit. Runs from anywhere, not only inside an app.
# The whole command sits in one function and the script exits right after it, because bash reads this
# file as it runs and the update replaces the file.
update_tools() {
  [ -d "$TOOLS_DIR/.git" ] || die "$TOOLS_DIR is not a git checkout; re-run the install command from the README"
  command -v git >/dev/null || die "git is required"
  local before after branch
  before="$(git -C "$TOOLS_DIR" rev-parse HEAD)"
  branch="$(git -C "$TOOLS_DIR" rev-parse --abbrev-ref HEAD)"
  echo "Updating $TOOLS_DIR ($branch)"
  git -C "$TOOLS_DIR" pull --ff-only --quiet \
    || die "could not update; check the network, and local changes or a diverged branch: git -C $TOOLS_DIR status"
  after="$(git -C "$TOOLS_DIR" rev-parse HEAD)"
  chmod +x "$TOOLS_DIR/release.sh"
  if [ "$before" = "$after" ]; then
    echo "already up to date ($(git -C "$TOOLS_DIR" rev-parse --short HEAD))"
  else
    echo "updated $(git -C "$TOOLS_DIR" rev-parse --short "$before") -> $(git -C "$TOOLS_DIR" rev-parse --short "$after"):"
    git -C "$TOOLS_DIR" log --format='  %s' "$before..$after"
  fi
}
case "${1:-}" in update | upgrade) update_tools; exit 0 ;; esac

# `release doctor`: a checklist of what a release needs. Reads settings to check them and never prints a value:
# only names, formats, and whether files exist. Exits 1 when something required is wrong.
doctor_run() {
  local problems=0 warnings=0 G="" R="" Y="" D="" B="" O=""
  if [ -t 1 ]; then G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; D=$'\033[2m'; B=$'\033[1m'; O=$'\033[0m'; fi

  row()  { printf '%s%s %-*s %s%s%s\n' "$1" "$2" "$((24 - ${#1}))" "$3" "$D" "$4" "$O"; }   # indent, symbol, name, detail; detail column stays aligned
  pass() { row "$1" "$G[✓]$O" "$2" "$3"; }
  fail() { row "$1" "$R[✗]$O" "$2" "$3"; problems=$((problems + 1)); }
  warn() { row "$1" "$Y[!]$O" "$2" "$3"; warnings=$((warnings + 1)); }
  skip() { row "$1" "$D[–]$O" "$2" "$3"; }

  loose() {                                                                       # file readable by group or others?
    local m; m="$(file_mode "$1")"
    [ -n "$m" ] && [ $((m % 100)) -ne 0 ]
  }

  # A store counts as set up when any of its keys has a value that is not the .env.example placeholder.
  local envf="$TOOLS_DIR/fastlane/.env" examplef="$TOOLS_DIR/fastlane/.env.example"
  group_is_set() {
    local key v
    for key in "$@"; do
      v="$(value_in "$envf" "$key")"
      if [ -n "$v" ] && [ "$v" != "$(value_in "$examplef" "$key")" ]; then return 0; fi
    done
    return 1
  }
  local uploads_set=0
  group_is_set ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH && uploads_set=1
  group_is_set PLAY_JSON_KEY_PATH && uploads_set=1

  echo "${B}release doctor${O}"
  echo
  echo "${B}Tools${O}"
  if command -v git >/dev/null; then pass "  " git "$(command -v git)"; else fail "  " git "not installed"; fi
  local fl="" d
  fl="$(command -v flutter 2>/dev/null || true)"
  if [ -z "$fl" ]; then
    for d in "$HOME/fvm/default/bin" "$HOME/development/flutter/bin" "$HOME/flutter/bin"; do
      [ -x "$d/flutter" ] && { fl="$d/flutter"; break; }
    done
  fi
  if [ -n "$fl" ]; then pass "  " flutter "$fl"; else skip "  " flutter "not found (only needed for Flutter apps)"; fi
  if command -v xcodebuild >/dev/null && xcodebuild -version >/dev/null 2>&1; then pass "  " xcodebuild "$(xcodebuild -version 2>/dev/null | head -n 1)"
  else fail "  " xcodebuild "Xcode is not installed or not selected (xcode-select -s /Applications/Xcode.app)"; fi
  if command -v fastlane >/dev/null; then pass "  " fastlane "$(command -v fastlane)"
  elif [ "$uploads_set" = 1 ]; then fail "  " fastlane "not installed, but upload settings are filled in: brew install fastlane"
  else skip "  " fastlane "not installed (only needed for uploads): brew install fastlane"; fi

  echo
  echo "${B}Android signing${O}"
  local sf="${KEYSTORE_PROPERTIES:-$(saved_signing_path)}" k v
  if [ -z "$sf" ]; then
    fail "  " "signing file" "not set; run: release signing /path/to/keystore.properties"
  elif [ ! -f "$sf" ]; then
    fail "  " "signing file" "not found: $sf"
  else
    pass "  " "signing file" "$sf"
    for k in KEY_ALIAS KEY_STORE_PASSWORD KEY_PASSWORD; do
      v="$(prop_java "$sf" "$k")"
      if [ -z "$v" ]; then fail "    " "$k" "missing or empty"; else pass "    " "$k" "set"; fi
      # Gradle takes these literally, unlike a shell or a .env file, so they are usually a mistake.
      if [[ "$v" =~ ^[\"\'].*[\"\']$ ]]; then warn "    " "$k quotes" "has surrounding quotes; Gradle keeps them as part of the value"; fi
      if [[ "$v" =~ [[:space:]]$ ]]; then warn "    " "$k spaces" "ends with a space; Gradle keeps it as part of the value"; fi
      if grep -qE "^[[:space:]]*$k[[:space:]]*[=:].*\\\\" "$sf" 2>/dev/null; then warn "    " "$k backslash" "contains a backslash; Gradle reads it as an escape character"; fi
    done
    v="$(prop_java "$sf" KEY_PATH)"
    if [ -z "$v" ]; then fail "    " KEY_PATH "missing or empty"
    elif [ ! -f "${v/#\~/$HOME}" ]; then fail "    " KEY_PATH "no keystore file at that path"
    else
      pass "    " KEY_PATH "keystore file found"
      if loose "${v/#\~/$HOME}"; then warn "    " "keystore access" "readable by other users: chmod 600 on the keystore"; fi
      case "$(keystore_check "$sf")" in
        ok)         pass "    " passwords "the keystore opens and the alias signs" ;;
        no-tool)    skip "    " passwords "not checked: jarsigner (a JDK) or zip not found" ;;
        store)      fail "    " KEY_STORE_PASSWORD "rejected by the keystore" ;;
        key)        fail "    " KEY_PASSWORD "rejected (the store password is right)" ;;
        alias)      fail "    " KEY_ALIAS "no key with that alias in the keystore" ;;
        incomplete) ;;
        *)          fail "    " passwords "the keystore did not open with these settings" ;;
      esac
    fi
    if loose "$sf"; then warn "    " "file access" "readable by other users: chmod 600 \"$sf\""; fi
  fi

  # Upload settings live in fastlane/.env. A store with nothing filled in is skipped; a half-filled one is checked key by key.
  upload_group() {                                                                # label, then the keys
    local label="$1" key ext
    local key_id='^[A-Z0-9]{10}$' uuid='^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
    shift
    echo
    echo "${B}$label uploads${O} ${D}(optional)${O}"
    if ! group_is_set "$@"; then skip "  " "not set up" "fill in $envf"; return 0; fi
    for key in "$@"; do
      v="$(value_in "$envf" "$key")"; ext=""
      if [ -z "$v" ]; then fail "  " "$key" "is empty"; continue; fi
      case "$key" in
        ASC_KEY_ID)         if [[ "$v" =~ $key_id ]]; then pass "  " "$key" "format ok"; else fail "  " "$key" "should be 10 capital letters or digits"; fi ;;
        ASC_ISSUER_ID)      if [[ "$v" =~ $uuid ]]; then pass "  " "$key" "format ok"; else fail "  " "$key" "should be a UUID like 69a6de70-03db-47e3-e053-5b8c7c11a4d1"; fi ;;
        ASC_KEY_PATH)       ext=p8 ;;
        PLAY_JSON_KEY_PATH) ext=json ;;
      esac
      if [ -n "$ext" ]; then
        if [ "${v##*.}" != "$ext" ]; then fail "  " "$key" "should be a path ending in .$ext"
        elif [ ! -f "${v/#\~/$HOME}" ]; then fail "  " "$key" "no file at that path"
        else
          pass "  " "$key" ".$ext file found"
          if loose "${v/#\~/$HOME}"; then warn "  " "$key access" "readable by other users: chmod 600 on that file"; fi
        fi
      fi
    done
  }
  upload_group iOS ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH
  upload_group Play PLAY_JSON_KEY_PATH

  echo
  if [ "$problems" = 0 ]; then
    echo "${G}No problems found.${O}$([ "$warnings" = 0 ] || echo " ${Y}$warnings warning(s).${O}")"
  else
    echo "${R}$problems problem(s) found.${O}$([ "$warnings" = 0 ] || echo " ${Y}$warnings warning(s).${O}")"
  fi
  [ "$problems" = 0 ]
}
case "${1:-}" in doctor) doctor_run && exit 0 || exit 1 ;; esac

# The app is the git repo we are run from.
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "run this from inside an app repository"
cd "$ROOT"

# release.config holds plain KEY=value lines. It is read, never executed, so a repo cannot run code through it.
config_value() {
  [ -f release.config ] || return 0
  sed -n "s/^$1=//p" release.config | head -n 1 \
    | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\\(.*\\)'\$/\\1/" -e "s|^~|$HOME|" -e "s|^\\\$HOME|$HOME|"
}

# A Flutter app has pubspec.yaml. A native app has one .xcodeproj at the top (or XCODE_PROJECT in release.config).
XCODE_PROJECT="$(config_value XCODE_PROJECT)"
if [ -f pubspec.yaml ]; then
  KIND=flutter; VERSION_FILE="pubspec.yaml"
else
  if [ -z "$XCODE_PROJECT" ]; then
    XCODE_PROJECT="$(ls -d ./*.xcodeproj 2>/dev/null | sed 's|^\./||' || true)"
    [ "$(printf '%s\n' "$XCODE_PROJECT" | grep -c .)" -le 1 ] \
      || die "several .xcodeproj here ($(echo $XCODE_PROJECT)); set XCODE_PROJECT in release.config"
  fi
  { [ -n "$XCODE_PROJECT" ] && [ -f "$XCODE_PROJECT/project.pbxproj" ]; } \
    || die "no pubspec.yaml or .xcodeproj in $ROOT"
  KIND=xcode; VERSION_FILE="$XCODE_PROJECT/project.pbxproj"
fi

# Every value of a build setting in project.pbxproj, one per line, quotes removed.
xcode_setting() { sed -nE "s/^[[:space:]]*$1 = \"?([^\";]*)\"?;.*/\1/p" "$VERSION_FILE"; }

# Reads a version file on stdin and prints X.Y.Z+N, or nothing when it cannot.
# Xcode: every target must have the same MARKETING_VERSION and CURRENT_PROJECT_VERSION (an app extension
# with another version is rejected by App Store Connect). X.Y is read as X.Y.0.
version_of() {
  if [ "$KIND" = flutter ]; then
    sed -nE 's/^version:[[:space:]]*([0-9]+\.[0-9]+\.[0-9]+\+[0-9]+)[[:space:]]*$/\1/p' | head -n 1
  else
    awk '
      /\$\(/ { next }    # "$(MARKETING_VERSION)" in an extension follows the app; nothing to read
      /^[ \t]*MARKETING_VERSION = / { v = $3; gsub(/[";]/, "", v); if (!(v in mv)) { mv[v] = 1; nm++ }; m = v }
      /^[ \t]*CURRENT_PROJECT_VERSION = / { b = $3; gsub(/[";]/, "", b); if (!(b in bv)) { bv[b] = 1; nb++ }; n = b }
      END {
        if (nm != 1 || nb != 1) exit
        if (m ~ /^[0-9]+\.[0-9]+$/) m = m ".0"
        if (m ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ && n ~ /^[0-9]+$/) print m "+" n
      }'
  fi
}
# Writes X.Y.Z+N into the version file. For Xcode, every target gets it.
set_version() {
  if [ "$KIND" = flutter ]; then
    sed -E -i '' "s/^version:.*/version: $1/" "$VERSION_FILE"
  else
    # Lines that refer to another setting ("$(MARKETING_VERSION)") are left as they are.
    sed -E -i '' -e "/\\\$\\(/!s/^([[:space:]]*MARKETING_VERSION = )[^;]*;/\1${1%%+*};/" \
      -e "/\\\$\\(/!s/^([[:space:]]*CURRENT_PROJECT_VERSION = )[^;]*;/\1${1##*+};/" "$VERSION_FILE"
  fi
}

# Read what the project already says; release.config only overrides.
ENV_SIGNING="${KEYSTORE_PROPERTIES:-}"
APP_NAME="$(config_value APP_NAME)"
ANDROID_PACKAGE="$(config_value ANDROID_PACKAGE)"
TAG_PREFIX="$(config_value TAG_PREFIX)"
CONFIG_SIGNING="$(config_value KEYSTORE_PROPERTIES)"
if [ "$KIND" = flutter ]; then
  : "${APP_NAME:=$(sed -nE 's/^name:[[:space:]]*([A-Za-z0-9_]+).*/\1/p' "$VERSION_FILE" | head -n 1)}"
  : "${ANDROID_PACKAGE:=$(sed -nE 's/.*applicationId[[:space:]]*=?[[:space:]]*"([^"]+)".*/\1/p' android/app/build.gradle.kts android/app/build.gradle 2>/dev/null | head -n 1 || true)}"
  APP_ID="$ANDROID_PACKAGE"
  APP_LABEL="$(sed -nE 's|.*<string name="app_name">([^<]+)</string>.*|\1|p' android/app/src/main/res/values/strings.xml 2>/dev/null | head -n 1 || true)"
  KIND_LABEL="Flutter"
else
  : "${APP_NAME:=$(basename "$XCODE_PROJECT" .xcodeproj | tr '[:upper:]' '[:lower:]')}"
  # The app's bundle id is the shortest one; extensions and test targets add a suffix to it.
  APP_ID="$(xcode_setting PRODUCT_BUNDLE_IDENTIFIER | grep -v '\$' | awk '{ print length, $0 }' | sort -n | head -n 1 | cut -d' ' -f2- || true)"
  XCODE_SCHEME="$(config_value XCODE_SCHEME)"
  if [ -z "$XCODE_SCHEME" ]; then
    schemes="$(ls "$XCODE_PROJECT/xcshareddata/xcschemes" 2>/dev/null | sed -n 's/\.xcscheme$//p' || true)"
    XCODE_SCHEME="$(printf '%s\n' "$schemes" | grep -ix "$APP_NAME" | head -n 1 || true)"
    [ -n "$XCODE_SCHEME" ] || [ "$(printf '%s\n' "$schemes" | grep -c .)" != 1 ] || XCODE_SCHEME="$schemes"
    [ -n "$XCODE_SCHEME" ] || die "cannot tell which scheme builds the app; set XCODE_SCHEME in release.config (shared schemes: $(echo $schemes))"
  fi
  XCODE_TEAM="$(xcode_setting DEVELOPMENT_TEAM | grep -v '^$' | head -n 1 || true)"
  APP_LABEL="$(xcode_setting INFOPLIST_KEY_CFBundleDisplayName | head -n 1 || true)"
  : "${APP_LABEL:=$XCODE_SCHEME}"
  KIND_LABEL="iOS (Xcode)"
fi
: "${TAG_PREFIX:=${APP_ID##*.}}"
: "${TAG_PREFIX:=$APP_NAME}"
[ -n "$APP_NAME" ] || die "cannot read the app name from $VERSION_FILE (set APP_NAME in release.config)"

# Say which app this is before anything else: the name users see, then its id, branch and kind.
: "${APP_LABEL:=$APP_NAME}"
printf '\033[1m%s\033[0m  \033[2m·  %s  ·  %s  ·  %s\033[0m\n' "$APP_LABEL" "${APP_ID:-$APP_NAME}" "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')" "$KIND_LABEL"

# One signing key for every app. Order: environment, release.config, the remembered path.
# Exported so each app's Gradle build reads the same file.
KEYSTORE_PROPERTIES="${ENV_SIGNING:-${CONFIG_SIGNING:-$(saved_signing_path)}}"

# Find flutter when it is not on PATH (fvm or a plain checkout).
if ! command -v flutter >/dev/null; then
  for dir in "$HOME/fvm/default/bin" "$HOME/development/flutter/bin" "$HOME/flutter/bin"; do
    [ -x "$dir/flutter" ] && { export PATH="$dir:$PATH"; break; }
  done
fi

# ---- current version --------------------------------------------------------
CURRENT="$(version_of <"$VERSION_FILE")"
if [ -z "$CURRENT" ]; then
  [ "$KIND" = flutter ] && die "no 'version: X.Y.Z+N' line in $VERSION_FILE"
  xcode_setting MARKETING_VERSION | grep -q . \
    || die "$VERSION_FILE has no MARKETING_VERSION: set Version and Build in Xcode (target > General) instead of Info.plist"
  die "$VERSION_FILE: every target needs the same MARKETING_VERSION (X.Y or X.Y.Z) and CURRENT_PROJECT_VERSION; found $(xcode_setting MARKETING_VERSION | sort -u | tr '\n' ' ')/ $(xcode_setting CURRENT_PROJECT_VERSION | sort -u | tr '\n' ' ')"
fi

NAME="${CURRENT%%+*}"
BUILD="${CURRENT##*+}"

# Prints the next version for a bump mode. The build number always grows and never resets,
# because store build numbers must only increase.
next_version() {
  local major minor patch
  IFS=. read -r major minor patch <<EOF2
$NAME
EOF2
  case "$1" in
    major) major=$((major + 1)); minor=0; patch=0 ;;
    minor) minor=$((minor + 1)); patch=0 ;;
    patch) patch=$((patch + 1)) ;;
  esac
  if [ "$1" = "current" ] || [ "$1" = "upload" ]; then echo "$CURRENT"; else echo "$major.$minor.$patch+$((BUILD + 1))"; fi
}

# ---- prompts ----------------------------------------------------------------
# choose "Question" DEFAULT_INDEX option... -> sets CHOICE (0-based). Arrow keys or j/k, enter to pick.
# An option may be "primary<TAB>secondary<TAB>note". On the selected row the primary is bold, the secondary
# sits on a cyan badge and the note is in the normal text colour; other rows have a grey badge and a dim note.
# Badge colours set foreground and background together, so they read on light and dark terminals.
# A row must never wrap, or the redraw (cursor up n lines) breaks, so the note is cut to the terminal width.
# A plain option is shown as one dim line when not selected.
choose() {
  local title="$1" sel="$2" n i key rest p s t cols pw=0 sw=0 room
  shift 2
  local opts=("$@")
  n=${#opts[@]}
  # Column widths come from the options themselves, so a badge has the same space on both sides of its text.
  for ((i = 0; i < n; i++)); do
    [[ "${opts[$i]}" == *$'\t'* ]] || continue
    p="${opts[$i]%%$'\t'*}"; rest="${opts[$i]#*$'\t'}"; s="${rest%%$'\t'*}"
    [ "${#p}" -le "$pw" ] || pw=${#p}
    [ "${#s}" -le "$sw" ] || sw=${#s}
  done
  cols="$(stty size 2>/dev/null | awk '{print $2}')"          # stdin is the terminal here
  case "$cols" in ''|*[!0-9]*|0) cols=80 ;; esac
  draw() {
    for ((i = 0; i < n; i++)); do
      printf '\033[2K\r'
      if [[ "${opts[$i]}" == *$'\t'* ]]; then
        p="${opts[$i]%%$'\t'*}"; rest="${opts[$i]#*$'\t'}"; s="${rest%%$'\t'*}"; t="${rest#*$'\t'}"
        room=$(( cols - (2 + 1 + 1 + pw + 1 + 1 + sw + 1 + 2) - 1 ))      # columns left for the note
        if [ "$room" -lt 8 ]; then t=""
        elif [ "${#t}" -gt "$room" ]; then t="${t:0:$((room - 3))}..."; fi
        if [ "$i" -eq "$sel" ]; then printf '  \033[36m●\033[0m \033[1m%-*s\033[0m \033[46;30m %-*s \033[0m  %s\n' "$pw" "$p" "$sw" "$s" "$t"
        else printf '  \033[2m○\033[0m %-*s \033[48;5;238;38;5;250m %-*s \033[0m  \033[2m%s\033[0m\n' "$pw" "$p" "$sw" "$s" "$t"; fi
      elif [ "$i" -eq "$sel" ]; then printf '  \033[36m●\033[0m %s\n' "${opts[$i]}"
      else printf '  \033[2m○ %s\033[0m\n' "${opts[$i]}"; fi
    done
  }
  printf '\033[36m◆\033[0m \033[1m%s\033[0m\n' "$title"
  draw
  while true; do
    IFS= read -rsn1 key || exit 1
    case "$key" in
      $'\033')
        read -rsn2 rest
        case "$rest" in
          '[A') sel=$(((sel + n - 1) % n)) ;;
          '[B') sel=$(((sel + 1) % n)) ;;
        esac ;;
      k) sel=$(((sel + n - 1) % n)) ;;
      j) sel=$(((sel + 1) % n)) ;;
      '') break ;;
      q) echo; exit 1 ;;
    esac
    printf '\033[%dA' "$n"
    draw
  done
  printf '\033[%dA\033[J' "$((n + 1))"
  p="${opts[$sel]}"
  if [[ "$p" == *$'\t'* ]]; then rest="${p#*$'\t'}"; p="${p%%$'\t'*} ${rest%%$'\t'*}"; fi
  printf '\033[32m✔\033[0m %s \033[2m%s\033[0m\n' "$title" "$p"
  CHOICE=$sel
}

# ---- upload markers ----------------------------------------------------------
# A marker records that a platform of a version reached its store, so that build number is taken. It lives
# in .git, which neither `flutter clean` nor `release clean` touches, and is never committed.
# Kept per app (its package or bundle id), since one repo can hold several apps on different branches whose
# versions overlap.
GIT_DIR_ABS="$(git rev-parse --absolute-git-dir)"
MARKER_DIR="$GIT_DIR_ABS/release-tools/${APP_ID:-$APP_NAME}"
# Markers from before sat directly in release-tools/: they belong to the first app released here after that.
for f in "$GIT_DIR_ABS"/release-tools/uploaded-*; do
  [ -e "$f" ] && mkdir -p "$MARKER_DIR" && mv "$f" "$MARKER_DIR/"
done
marker_path() { echo "$MARKER_DIR/uploaded-$1-$2"; }                      # version, platform
marker_date() { stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$(marker_path "$1" "$2")" 2>/dev/null || echo "earlier"; }
mark_uploaded() { mkdir -p "$MARKER_DIR" && : > "$(marker_path "$1" "$2")"; }
uploaded_platforms() {                                                     # version -> "ios android"
  local f out=""
  for f in "$MARKER_DIR/uploaded-$1"-*; do
    [ -e "$f" ] && out="$out ${f##*-}"
  done
  echo "${out# }"
}

# ---- undo -------------------------------------------------------------------
# Takes back a release: the tag, the release commit (or the uncommitted bump), and its build folder.
# $1 commit|worktree, $2 the version being removed, $3 the tag to delete (may be empty),
# $4 the version to go back to (used for an uncommitted bump).
revert_release() {
  local mode="$1" ver="$2" tag="${3:-}" back_to="${4:-}"
  if [ -n "$tag" ] && git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    git tag -d "$tag" >/dev/null && echo "removed tag $tag"
  fi
  if [ "$mode" = "commit" ]; then
    git reset --soft HEAD~1 && git checkout HEAD -- "$VERSION_FILE"
    echo "removed the release commit"
  else
    # Only the version lines change, so other edits to the file (a new dependency, say) are kept.
    set_version "$back_to"
  fi
  rm -f "$MARKER_DIR"/uploaded-"$ver"-*
  rm -rf "${ROOT:?}/build/releases/$ver"
  echo "removed build/releases/$ver; $VERSION_FILE is back to $(version_of <"$VERSION_FILE")"
}

if [ "${1:-}" = "undo" ]; then
  shift
  ASSUME_YES=0; FORCE=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) ASSUME_YES=1 ;;
      --force) FORCE=1 ;;
      *) die "unknown undo option: $1" ;;
    esac
    shift
  done

  head_version="$(git show "HEAD:$VERSION_FILE" | version_of)"
  tag="$TAG_PREFIX/v$CURRENT"

  if [ "$head_version" != "$CURRENT" ]; then
    mode="worktree"; back_to="$head_version"      # a bump that was never committed (--no-commit)
  else
    [ "$(git log -1 --format=%s)" = "release: $APP_NAME $CURRENT" ] \
      || die "HEAD is not the release commit for $CURRENT, so there is nothing to undo"
    [ -z "$(git branch -r --contains HEAD 2>/dev/null)" ] \
      || die "the release commit is already pushed; undo it by hand"
    git rev-parse -q --verify HEAD~1 >/dev/null || die "the release commit has no parent"
    mode="commit"; back_to="$(git show "HEAD~1:$VERSION_FILE" | version_of)"
  fi

  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    rc=0; git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) die "tag $tag is already on the remote; undo it by hand" ;;
      2) ;;
      *) echo "warning: could not check the remote for tag $tag" >&2 ;;
    esac
  else
    tag=""
  fi

  uploaded="$(uploaded_platforms "$CURRENT")"
  if [ -n "$uploaded" ] && [ "$FORCE" = 0 ]; then
    die "$CURRENT was uploaded to: $uploaded. That build number is taken, so a new release would reuse it. Pass --force to undo anyway"
  fi

  echo "Undo release $CURRENT, back to $back_to:"
  [ "$mode" = "commit" ] && echo "  - remove the commit \"release: $APP_NAME $CURRENT\""
  [ "$mode" = "worktree" ] && echo "  - restore $VERSION_FILE (the bump was never committed)"
  [ -z "$tag" ] || echo "  - delete the tag $tag"
  echo "  - delete build/releases/$CURRENT"
  if [ "$ASSUME_YES" = 0 ]; then
    [ -t 0 ] || die "not a terminal; pass --yes to undo"
    choose "Undo release $CURRENT?" 0 "No, keep it" "Yes, undo"
    [ "$CHOICE" = 1 ] || exit 1
  fi
  revert_release "$mode" "$CURRENT" "$tag" "$back_to"
  exit 0
fi

# ---- clean ------------------------------------------------------------------
# Removes old build/releases/<version>/ folders, newest build numbers kept. The version in
# pubspec.yaml is never removed, because `release current` and `release upload` use it.
if [ "${1:-}" = "clean" ]; then
  shift
  KEEP=3; ASSUME_YES=0; CLEAN_DRY=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --keep) KEEP="${2:?--keep needs a number}"; shift ;;
      --yes|-y) ASSUME_YES=1 ;;
      --dry-run) CLEAN_DRY=1 ;;
      *) die "unknown clean option: $1" ;;
    esac
    shift
  done
  case "$KEEP" in ''|*[!0-9]*) die "--keep must be a number" ;; esac

  REL_DIR="$ROOT/build/releases"
  [ -d "$REL_DIR" ] || { echo "nothing to clean: $REL_DIR does not exist"; exit 0; }

  # Newest first by build number (the part after +), which only ever grows.
  victims=(); seen=0; total_kb=0
  while IFS= read -r name; do
    seen=$((seen + 1))
    [ "$seen" -gt "$KEEP" ] || continue
    [ "$name" != "$CURRENT" ] || continue
    victims[${#victims[@]}]="$name"
  done < <(ls -1 "$REL_DIR" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$' | sort -t+ -k2 -n -r)

  if [ "${#victims[@]}" -eq 0 ]; then
    echo "nothing to clean (keeping $KEEP, plus the current version $CURRENT)"
    exit 0
  fi
  for name in "${victims[@]}"; do
    kb="$(du -sk "$REL_DIR/$name" | cut -f1)"
    total_kb=$((total_kb + kb))
    printf '  %-14s %s\n' "$name" "$(du -sh "$REL_DIR/$name" | cut -f1)"
  done
  echo "$((${#victims[@]})) release(s), $((total_kb / 1024)) MB, in $REL_DIR"
  [ "$CLEAN_DRY" = 0 ] || { echo "dry run, nothing deleted."; exit 0; }

  if [ "$ASSUME_YES" = 0 ]; then
    [ -t 0 ] || die "not a terminal; pass --yes to delete"
    choose "Delete these ${#victims[@]} release(s)?" 0 "No, keep them" "Yes, delete"
    [ "$CHOICE" = 1 ] || exit 1
  fi
  for name in "${victims[@]}"; do rm -rf "${REL_DIR:?}/$name"; done
  echo "deleted ${#victims[@]} release(s)."
  exit 0
fi

# ---- build setup: flavor, target, defines ----------------------------------------
# What `flutter build` needs beyond --release. Found in the project, confirmed once by the user, then
# remembered in release.config (FLAVOR, TARGET, DART_DEFINE_FROM_FILE, DART_DEFINES, BUILD_SETUP).
# Nothing here is guessed silently: detected things are only offered, and the plan shows the final command.
FLAVOR="$(config_value FLAVOR)"
TARGET="$(config_value TARGET)"
DEFINE_FILE="$(config_value DART_DEFINE_FROM_FILE)"
DEFINES="$(config_value DART_DEFINES)"      # space separated KEY=VALUE, no spaces inside a value
BUILD_SETUP="$(config_value BUILD_SETUP)"   # 1 once the questions were answered and saved

detect_flavors() {
  local f
  for f in android/app/build.gradle.kts android/app/build.gradle; do
    [ -f "$f" ] || continue
    awk '
      /productFlavors[ \t]*\{/ && !inside { inside = 1; depth = 1; next }
      inside {
        l = $0
        if (depth == 1) {
          if (match(l, /(create|register|maybeCreate)\("[^"]+"\)/)) { n = substr(l, RSTART, RLENGTH); gsub(/.*\("|"\)/, "", n); print n }
          else if (match(l, /^[ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*\{/)) { n = l; gsub(/^[ \t]*|[ \t]*\{.*/, "", n); print n }
        }
        o = gsub(/\{/, "{", l); c = gsub(/\}/, "}", l); depth += o - c
        if (depth <= 0) inside = 0
      }' "$f"
  done | sort -u
}
detect_targets() { local f; for f in lib/main_*.dart lib/main.*.dart; do [ -f "$f" ] && echo "$f"; done; return 0; }
detect_define_files() {
  local f
  for f in env/*.json config/*.json .env*.json dart_define*.json *.defines.json; do [ -f "$f" ] && echo "$f"; done
  return 0
}
# "bool ADS_ENABLED" lines for every compile-time value the code reads. Joined first so wrapped calls match.
detect_define_keys() {
  [ -d lib ] || return 0
  find lib -name '*.dart' -exec cat {} + 2>/dev/null | tr '\n' ' ' \
    | grep -oE "(bool|String|int)\.fromEnvironment\([[:space:]]*['\"][A-Za-z0-9_]+['\"]" \
    | sed -E "s/^([A-Za-z]+)\.fromEnvironment\([[:space:]]*['\"]([A-Za-z0-9_]+)['\"]/\1 \2/" | sort -u || true
}

# Writes KEY=value into release.config; an empty value removes the line.
config_set() {
  local tmp; tmp="$(mktemp)"
  if [ -f release.config ]; then grep -v "^$1=" release.config >"$tmp" || true; fi
  [ -z "$2" ] || echo "$1=$2" >>"$tmp"
  cat "$tmp" >release.config
  rm -f "$tmp"
}

defines_get() { local p; for p in $DEFINES; do case "$p" in "$1="*) echo "${p#*=}"; return 0 ;; esac; done; return 0; }
defines_set() {
  local out="" p
  for p in $DEFINES; do case "$p" in "$1="*) ;; *) out="$out $p" ;; esac; done
  DEFINES="${out# } $1=$2"
  DEFINES="${DEFINES# }"
}

# Index of $1 among the remaining arguments (0 when absent), for the default of a menu.
index_of() { local want="$1" i=0 x; shift; for x in "$@"; do [ "$x" = "$want" ] && { echo "$i"; return 0; }; i=$((i + 1)); done; echo 0; }

# Asks for whatever the project offers. Quiet when it offers nothing.
build_setup() {
  local flavors targets files keys line kind key idx
  flavors="$(detect_flavors)"; targets="$(detect_targets)"; files="$(detect_define_files)"; keys="$(detect_define_keys)"
  if [ -z "$flavors$targets$files$keys" ]; then
    echo "Nothing to set up: no flavors, extra targets, define files or compile-time values found."
    return 0
  fi
  echo
  if [ -n "$flavors" ]; then
    set --; for line in $flavors; do set -- "$@" "$line"; done
    choose "Flavor" "$(index_of "$FLAVOR" "$@")" "$@"
    shift "$CHOICE"; FLAVOR="$1"
  fi
  if [ -n "$targets" ]; then
    set -- "lib/main.dart"; for line in $targets; do set -- "$@" "$line"; done
    choose "Entry point (--target)" "$(index_of "${TARGET:-lib/main.dart}" "$@")" "$@"
    shift "$CHOICE"; TARGET="$1"; [ "$TARGET" != "lib/main.dart" ] || TARGET=""
  fi
  if [ -n "$files" ]; then
    set -- "none"; for line in $files; do set -- "$@" "$line"; done
    choose "Define file (--dart-define-from-file)" "$(index_of "${DEFINE_FILE:-none}" "$@")" "$@"
    shift "$CHOICE"; DEFINE_FILE="$1"; [ "$DEFINE_FILE" != "none" ] || DEFINE_FILE=""
  fi
  while read -r kind key <&3; do
    [ -n "$key" ] || continue
    if [ "$kind" = "bool" ]; then
      idx=0; [ "$(defines_get "$key")" != "true" ] || idx=1
      choose "$key (compile-time flag)" "$idx" "Off" "On"
      defines_set "$key" "$([ "$CHOICE" = 1 ] && echo true || echo false)"
    elif [ -z "$DEFINE_FILE" ] && [ -z "$(defines_get "$key")" ]; then
      printf '\033[2m%s %s is read by the code: pass it with --define=%s=VALUE or a define file\033[0m\n' "$kind" "$key" "$key"
    fi
  done 3<<EOF2
$keys
EOF2
  BUILD_SETUP=1
  choose "Remember this in release.config?" 0 "Yes" "No, ask again next time"
  if [ "$CHOICE" = 0 ]; then
    config_set FLAVOR "$FLAVOR"; config_set TARGET "$TARGET"
    config_set DART_DEFINE_FROM_FILE "$DEFINE_FILE"; config_set DART_DEFINES "$DEFINES"
    config_set BUILD_SETUP 1
    echo "saved to release.config (commit it to share the setup, or leave it local)"
  else
    BUILD_SETUP=""
  fi
}

if [ "${1:-}" = "setup" ]; then
  [ "$KIND" = flutter ] || die "release setup is for Flutter apps (flavors, targets, defines)"
  [ -t 0 ] || die "release setup asks questions and needs a terminal"
  build_setup
  exit 0
fi

# The options that go after `flutter build <kind> --release`, one per line.
build_flags() {
  local p
  [ -z "$FLAVOR" ] || echo "--flavor=$FLAVOR"
  [ -z "$TARGET" ] || echo "--target=$TARGET"
  [ -z "$DEFINE_FILE" ] || echo "--dart-define-from-file=$DEFINE_FILE"
  for p in $DEFINES; do echo "--dart-define=$p"; done
}
# The command as it is shown to the user. Define values other than flags and numbers are hidden.
show_build() {
  local out="flutter build $1 --release" o k v
  for o in ${BUILD_OPTS[@]+"${BUILD_OPTS[@]}"}; do
    case "$o" in
      --dart-define=*=*)
        k="${o#--dart-define=}"; v="${k#*=}"; k="${k%%=*}"
        echo "$v" | grep -qE '^(true|false|[0-9]+)$' || v='***'
        o="--dart-define=$k=$v" ;;
    esac
    out="$out $o"
  done
  echo "$out"
}

# ---- Xcode builds --------------------------------------------------------------
# The simulator for the tests: IOS_TEST_DESTINATION in release.config, else an iPhone on the newest runtime.
xcode_test_destination() {
  local d; d="$(config_value IOS_TEST_DESTINATION)"
  if [ -n "$d" ]; then echo "$d"; return 0; fi
  d="$(xcrun simctl list devices available 2>/dev/null | awk '
      /^-- / { ios = ($0 ~ /^-- iOS /); found = 0; next }
      ios && !found && /^[ \t]+iPhone/ { if (match($0, /\([0-9A-F-]{36}\)/)) { latest = substr($0, RSTART + 1, RLENGTH - 2); found = 1 } }
      END { print latest }' || true)"
  [ -n "$d" ] && echo "id=$d"
  return 0
}
# Project or workspace arguments for xcodebuild: a workspace next to the project wins (CocoaPods).
if [ "$KIND" = xcode ]; then
  if [ -d "${XCODE_PROJECT%.xcodeproj}.xcworkspace" ]; then CONTAINER=(-workspace "${XCODE_PROJECT%.xcodeproj}.xcworkspace")
  else CONTAINER=(-project "$XCODE_PROJECT"); fi
fi
# The App Store Connect key from fastlane/.env also signs the build, so Xcode needs no logged-in account.
# Set XCODE_AUTH=account in release.config to use the Xcode account instead. Values are never printed.
xcode_auth_args() {
  [ "$(config_value XCODE_AUTH)" != "account" ] || return 0
  local env="$TOOLS_DIR/fastlane/.env" id issuer key
  id="$(value_in "$env" ASC_KEY_ID)"; issuer="$(value_in "$env" ASC_ISSUER_ID)"; key="$(value_in "$env" ASC_KEY_PATH)"
  key="${key/#\~/$HOME}"
  [ -n "$id" ] && [ -n "$issuer" ] && [ -f "$key" ] || return 0
  printf '%s\n' -authenticationKeyPath "$key" -authenticationKeyID "$id" -authenticationKeyIssuerID "$issuer"
}

# Exports an archive to $OUT_DIR/*.ipa. Uses AUTH (the API key) when set, else the Xcode account.
export_ipa() {
  local archive="$1" team="$2"
  # manageAppVersionAndBuildNumber=false: the version in the project is the one that ships, unchanged.
  cat >"$OUT_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>automatic</string>
  $([ -z "$team" ] || echo "<key>teamID</key><string>$team</string>")
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$ROOT/$OUT_DIR" \
    -exportOptionsPlist "$OUT_DIR/ExportOptions.plist" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"}
}

# ---- args -------------------------------------------------------------------
MODE=""
DO_IOS=0; DO_ANDROID=0
SKIP_TESTS=0; REUPLOAD=0; UPLOAD=0; DRY=0; COMMIT=1; TAG=0; DIRTY_OK=0; ROLLBACK_ON_FAIL=0; VERBOSE=0
SET_PLATFORM=0; SET_UPLOAD=0; SET_COMMIT=0; SET_TAG=0

for arg in "$@"; do
  case "$arg" in
    patch|minor|major|build|current|upload) MODE="$arg" ;;
    --ios) DO_IOS=1; SET_PLATFORM=1 ;;
    --android) DO_ANDROID=1; SET_PLATFORM=1 ;;
    --upload) UPLOAD=1; SET_UPLOAD=1 ;;
    --dry-run) DRY=1 ;;
    --no-commit) COMMIT=0; SET_COMMIT=1 ;;
    --tag) TAG=1; SET_TAG=1 ;;
    --allow-dirty) DIRTY_OK=1 ;;
    --rollback-on-failure) ROLLBACK_ON_FAIL=1 ;;
    --verbose) VERBOSE=1 ;;
    --reupload) REUPLOAD=1 ;;
    --skip-tests) SKIP_TESTS=1 ;;
    --flavor=*) FLAVOR="${arg#--flavor=}" ;;
    --target=*) TARGET="${arg#--target=}" ;;
    --define-from-file=*) DEFINE_FILE="${arg#--define-from-file=}" ;;
    --define=*)
      pair="${arg#--define=}"
      echo "$pair" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$' || die "--define needs KEY=VALUE without spaces: $arg"
      defines_set "${pair%%=*}" "${pair#*=}" ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $arg" >&2; usage 1 ;;
  esac
done

# No bump type on the command line: ask, but only on a terminal.
if [ -z "$MODE" ]; then
  [ -t 0 ] || usage 1
  printf '\033[1mRelease\033[0m \033[36m%s\033[0m\n\n' "$CURRENT"
  bump_label() { printf '%s\t%s\t%s' "$1" "$2" "$3"; }      # name, version, when to use it
  choose "Version bump" 0 \
    "$(bump_label patch "$(next_version patch)" "a fix or small improvement")" \
    "$(bump_label minor "$(next_version minor)" "a new feature; nothing breaks")" \
    "$(bump_label major "$(next_version major)" "a breaking change or big redesign")" \
    "$(bump_label build "$(next_version build)" "no visible change; new binary after a rejection")" \
    "$(bump_label current "$CURRENT" "same version, build the other platform")" \
    "$(bump_label upload "$CURRENT" "send the existing build, no rebuild")"
  MODE="$(echo "patch minor major build current upload" | cut -d' ' -f$((CHOICE + 1)))"
  # Rebuilding or uploading the current version changes nothing to commit or tag.
  if [ "$MODE" = "current" ] || [ "$MODE" = "upload" ]; then COMMIT=0; TAG=0; SET_COMMIT=1; SET_TAG=1; fi
  if [ "$MODE" = "upload" ]; then UPLOAD=1; SET_UPLOAD=1; fi

  if [ "$KIND" = xcode ]; then
    DO_IOS=1; SET_PLATFORM=1
  fi
  if [ "$SET_PLATFORM" = 0 ]; then
    choose "Platforms" 0 "iOS and Android" "iOS only" "Android only"
    case "$CHOICE" in
      0) DO_IOS=1; DO_ANDROID=1 ;;
      1) DO_IOS=1; SET_PLATFORM=1 ;;
      2) DO_ANDROID=1; SET_PLATFORM=1 ;;
    esac
  fi
  if [ "$KIND" = flutter ] && [ "$MODE" != "upload" ] && [ "$BUILD_SETUP" != 1 ] \
     && [ -n "$(detect_flavors)$(detect_targets)$(detect_define_files)$(detect_define_keys)" ]; then
    build_setup
  fi
  if [ "$SET_UPLOAD" = 0 ]; then
    if [ "$KIND" = xcode ]; then where="TestFlight"
    else where="TestFlight / Play $(grep -s '^PLAY_TRACK=' "$TOOLS_DIR/fastlane/.env" | cut -d= -f2- | grep . || echo internal)"; fi
    choose "Upload to the stores after building?" 1 "Yes ($where)" "No, build only"
    [ "$CHOICE" = 0 ] && UPLOAD=1
  fi
  if [ "$SET_COMMIT" = 0 ]; then
    choose "Commit the version bump?" 0 "Yes" "No"
    [ "$CHOICE" = 1 ] && COMMIT=0
  fi
  if [ "$SET_TAG" = 0 ] && [ "$COMMIT" = 1 ]; then
    choose "Tag the release commit?" 0 "No" "Yes ($TAG_PREFIX/v$(next_version "$MODE"))"
    [ "$CHOICE" = 1 ] && TAG=1
  fi
  if [ "$MODE" != "upload" ] && [ -n "$(git status --porcelain -- . ':!release.config')" ] && [ "$DIRTY_OK" = 0 ]; then
    choose "Working tree has uncommitted changes. Continue anyway?" 1 "No, stop" "Yes, release with them left out"
    [ "$CHOICE" = 0 ] && exit 1
    DIRTY_OK=1
  fi
  choose "Go?" 0 "Release now" "Dry run only" "Cancel"
  case "$CHOICE" in
    1) DRY=1 ;;
    2) exit 1 ;;
  esac
  echo
fi

if [ "$KIND" = xcode ]; then
  [ "$DO_ANDROID" = 0 ] || die "--android: this is an Xcode app, there is no Android build"
  DO_IOS=1
fi
if [ "$DO_IOS" = 0 ] && [ "$DO_ANDROID" = 0 ]; then DO_IOS=1; DO_ANDROID=1; fi
if [ "$MODE" = "current" ] || [ "$MODE" = "upload" ]; then COMMIT=0; TAG=0; fi
[ "$MODE" != "upload" ] || UPLOAD=1
[ "$TAG" = 0 ] || [ "$COMMIT" = 1 ] || die "--tag needs the release commit (drop --no-commit)"

NEXT="$(next_version "$MODE")"
NEXT_NAME="${NEXT%%+*}"
TAG_NAME="$TAG_PREFIX/v$NEXT"
OUT_DIR="build/releases/$NEXT"

# ---- preflight --------------------------------------------------------------
if [ "$MODE" = "upload" ]; then step "Upload $CURRENT (no rebuild)"
elif [ "$MODE" = "current" ]; then step "Rebuild $CURRENT (no version change)"; else step "Release $CURRENT -> $NEXT ($MODE)"; fi

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[ "$BRANCH" = "main" ] || echo "warning: on branch '$BRANCH', not main"

# Uploading builds nothing and commits nothing, so the state of the tree does not matter for it.
if [ "$MODE" != "upload" ]; then
  git diff --quiet -- "$VERSION_FILE" && git diff --cached --quiet -- "$VERSION_FILE" \
    || die "$VERSION_FILE has uncommitted changes"
  if [ "$DIRTY_OK" = 0 ] && [ -n "$(git status --porcelain -- . ':!release.config')" ]; then
    die "working tree is not clean (commit or stash, or pass --allow-dirty)"
  fi
fi
if [ "$TAG" = 1 ] && git rev-parse -q --verify "refs/tags/$TAG_NAME" >/dev/null; then
  die "tag $TAG_NAME already exists"
fi
if [ "$MODE" != "upload" ]; then
  if [ "$KIND" = flutter ]; then command -v flutter >/dev/null || die "flutter not on PATH"
  else command -v xcodebuild >/dev/null || die "xcodebuild not found: install Xcode"; fi
fi
if [ "$MODE" != "upload" ] && ! git check-ignore -q build/releases/x 2>/dev/null; then
  echo "warning: build/ is not in .gitignore, so the builds will show up as untracked files" >&2
fi
if [ "$TAG" = 1 ] && [ -d ci_scripts ]; then
  echo "warning: this repo has ci_scripts/, so Xcode Cloud may also build when the tag $TAG_NAME is pushed" >&2
fi
BUILD_OPTS=()
if [ "$KIND" = flutter ] && [ "$MODE" != "upload" ]; then
  FLAVORS_FOUND="$(detect_flavors)"
  if [ -n "$FLAVORS_FOUND" ]; then
    [ -n "$FLAVOR" ] || die "this app has flavors ($(echo $FLAVORS_FOUND | tr ' ' ',')): pass --flavor=NAME or run: release setup"
    echo "$FLAVORS_FOUND" | grep -qx "$FLAVOR" || die "unknown flavor '$FLAVOR' (found: $(echo $FLAVORS_FOUND | tr ' ' ','))"
  elif [ -n "$FLAVOR" ]; then
    echo "warning: FLAVOR=$FLAVOR is set but no productFlavors were found in android/app/build.gradle*" >&2
  fi
  [ -z "$TARGET" ] || [ -f "$TARGET" ] || die "target not found: $TARGET"
  [ -z "$DEFINE_FILE" ] || [ -f "$DEFINE_FILE" ] || die "define file not found: $DEFINE_FILE"
  while IFS= read -r line; do [ -z "$line" ] || BUILD_OPTS+=("$line"); done <<EOF3
$(build_flags)
EOF3
fi
if [ "$DO_ANDROID" = 1 ] && [ "$MODE" != "upload" ]; then
  if [ ! -f "${KEYSTORE_PROPERTIES:-}" ]; then
    if [ "$DRY" = 1 ]; then
      echo "warning: Android signing file not set; run: release signing /path/to/keystore.properties" >&2
    else
      [ -t 0 ] || die "Android signing file not set; run: release signing /path/to/keystore.properties"
      [ -z "${KEYSTORE_PROPERTIES:-}" ] || echo "signing file not found: $KEYSTORE_PROPERTIES"
      printf 'Path to your keystore.properties (saved for every app): '
      read -r answer
      save_signing_path "$answer"
    fi
  fi
  if [ -f "${KEYSTORE_PROPERTIES:-}" ]; then
    check_signing_file "$KEYSTORE_PROPERTIES"
    case "$(keystore_check "$KEYSTORE_PROPERTIES")" in
      store) die "KEY_STORE_PASSWORD is rejected by the keystore in $KEYSTORE_PROPERTIES (run: release doctor)" ;;
      key)   die "KEY_PASSWORD is rejected by the keystore in $KEYSTORE_PROPERTIES (run: release doctor)" ;;
      alias) die "KEY_ALIAS has no key in the keystore from $KEYSTORE_PROPERTIES (run: release doctor)" ;;
      other) die "the keystore from $KEYSTORE_PROPERTIES did not open with its settings (run: release doctor)" ;;
    esac
    export KEYSTORE_PROPERTIES
  fi
fi
if [ "$UPLOAD" = 1 ]; then
  command -v fastlane >/dev/null || die "--upload needs fastlane"
  [ -f "$FASTFILE" ] || die "--upload needs $FASTFILE"
fi

IPA=""; AAB=""; RELEASE_COMMIT=""; TAG_MADE=0
if [ "$MODE" = "upload" ]; then
  # Without --ios/--android, upload whichever platforms were built for this version.
  if [ "$DO_IOS" = 1 ]; then
    IPA="$(ls -t "$ROOT/$OUT_DIR"/*.ipa 2>/dev/null | head -n 1 || true)"
    [ -n "$IPA" ] || [ "$SET_PLATFORM" = 0 ] || die "no .ipa in $OUT_DIR (build it first: release current --ios)"
  fi
  if [ "$DO_ANDROID" = 1 ]; then
    AAB="$ROOT/$OUT_DIR/$APP_NAME-$NEXT.aab"
    if [ ! -f "$AAB" ]; then
      [ "$SET_PLATFORM" = 0 ] || die "no .aab at $AAB (build it first: release current --android)"
      AAB=""
    fi
  fi
  # A marker means fastlane reported success. The build can still go missing (Apple drops a binary that
  # fails processing, a Play upload lands in an unexpected track), so offer to send it again. A store that
  # did receive it rejects the same build number, so a second upload cannot create a duplicate.
  ALREADY=""
  for p in ios android; do
    if [ "$p" = ios ]; then have="$IPA"; label=iOS; store=TestFlight; else have="$AAB"; label=Android; store=Play; fi
    [ -n "$have" ] && [ -f "$(marker_path "$NEXT" "$p")" ] && [ "$REUPLOAD" = 0 ] || continue
    again=0
    if [ -t 0 ] && [ "$DRY" = 0 ]; then
      choose "$label $NEXT was uploaded on $(marker_date "$NEXT" "$p"). Upload it again?" 0 \
        "No, skip $label" \
        "Yes, it never showed up in $store"
      again="$CHOICE"
    fi
    if [ "$again" = 0 ]; then
      ALREADY="$ALREADY $p"
      if [ "$p" = ios ]; then IPA=""; else AAB=""; fi
    fi
  done
  if [ -z "$IPA$AAB" ] && [ -n "$ALREADY" ]; then
    echo "already uploaded:$ALREADY"
    echo "if it never showed up in the store, send it again with:"
    for p in $ALREADY; do echo "  release upload --$p --reupload"; done
    exit 0
  fi
  for p in $ALREADY; do echo "skipping $p: already uploaded (to send it again: release upload --$p --reupload)"; done
  REUPLOAD=1   # whatever is left was chosen on purpose
  [ -n "$IPA$AAB" ] || die "nothing to upload in $OUT_DIR for $CURRENT"
fi

PLATFORMS=""
[ "$DO_IOS" = 1 ] && PLATFORMS="$PLATFORMS ios"
[ "$DO_ANDROID" = 1 ] && PLATFORMS="$PLATFORMS android"
echo "platforms:$PLATFORMS | upload: $UPLOAD | commit: $COMMIT | tag: $TAG | artifacts: $OUT_DIR"
if [ "$MODE" != "upload" ]; then
  if [ "$KIND" = xcode ]; then
    [ ! -f ci_scripts/ci_post_clone.sh ] || echo "  checks: ci_scripts/ci_post_clone.sh"
    if [ "$SKIP_TESTS" = 1 ]; then echo "  tests:  skipped"
    else echo "  tests:  xcodebuild test -scheme $XCODE_SCHEME -destination '$(xcode_test_destination)'"; fi
    echo "  build:  xcodebuild archive -scheme $XCODE_SCHEME -configuration Release, then export for App Store Connect"
  else
    [ "$SKIP_TESTS" = 0 ] || echo "  tests:  skipped"
    if [ "$DO_IOS" = 1 ]; then echo "  $(show_build ipa)"; fi
    if [ "$DO_ANDROID" = 1 ]; then echo "  $(show_build appbundle)"; fi
  fi
fi

if [ "$DRY" = 1 ]; then
  [ -z "$IPA" ] || echo "would upload: $IPA"
  [ -z "$AAB" ] || echo "would upload: $AAB"
  echo; echo "dry run, nothing changed."
  exit 0
fi

if [ "$MODE" != "upload" ]; then
  # ---- quality gate -----------------------------------------------------------
  if [ "$KIND" = flutter ]; then
    step "flutter analyze"
    flutter analyze
    if [ "$SKIP_TESTS" = 1 ]; then echo "tests skipped (--skip-tests)"; else
      step "flutter test"
      flutter test
    fi
  else
    # Xcode Cloud's checks run here too. CI_TAG is set because this build is for the App Store.
    if [ -f ci_scripts/ci_post_clone.sh ]; then
      step "ci_scripts/ci_post_clone.sh"
      # Like Xcode Cloud: from inside ci_scripts/, with the script's own interpreter when it is executable.
      ( cd ci_scripts
        export CI_PRIMARY_REPOSITORY_PATH="$ROOT" CI_WORKSPACE="$ROOT" CI_TAG="$TAG_NAME"
        if [ -x ci_post_clone.sh ]; then ./ci_post_clone.sh; else sh ci_post_clone.sh; fi ) \
        || die "ci_scripts/ci_post_clone.sh failed (see above); nothing was built or changed"
    fi
    if [ "$SKIP_TESTS" = 1 ]; then echo "tests skipped (--skip-tests)"; else
      DEST="$(xcode_test_destination)"
      [ -n "$DEST" ] || die "no iPhone simulator found; set IOS_TEST_DESTINATION in release.config"
      step "xcodebuild test ($XCODE_SCHEME on $DEST)"
      xcodebuild test "${CONTAINER[@]}" -scheme "$XCODE_SCHEME" -destination "$DEST" -skipMacroValidation -quiet
    fi
  fi

  # ---- bump (restored if anything below fails before the commit) --------------
  BACKUP="$(mktemp)"
  cp "$VERSION_FILE" "$BACKUP"
  COMMITTED=0
  cleanup() {
    status=$?
    if [ "$status" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
      cp "$BACKUP" "$VERSION_FILE"
      echo "build failed, $VERSION_FILE restored to $CURRENT" >&2
    fi
    rm -f "$BACKUP"
  }
  trap cleanup EXIT

  if [ "$MODE" != "current" ]; then
    step "Set version $NEXT"
    set_version "$NEXT"
  fi
  [ "$KIND" != flutter ] || flutter pub get >/dev/null

  mkdir -p "$OUT_DIR"

  # Remember how this version was built, so the other platform later gets the same options.
  if [ "$KIND" = flutter ]; then
  OPTS_FILE="$OUT_DIR/build-options.txt"
  OPTS_NOW="$(show_build x | sed -e 's/^flutter build x --release//' -e 's/^ //')"
  if [ -f "$OPTS_FILE" ] && [ "$(cat "$OPTS_FILE")" != "$OPTS_NOW" ]; then
    echo "warning: $CURRENT was built before with different options: ${OPTS_FILE##*/} says '$(cat "$OPTS_FILE")', now '$OPTS_NOW'" >&2
  fi
  printf '%s\n' "$OPTS_NOW" >"$OPTS_FILE"
  fi

  # ---- build ------------------------------------------------------------------

  if [ "$KIND" = xcode ]; then
    step "Build iOS (archive)"
    ARCHIVE="$ROOT/$OUT_DIR/$XCODE_SCHEME.xcarchive"
    rm -rf "$ARCHIVE"
    # One read of the key settings, so an array keeps paths with spaces whole.
    AUTH=(); while IFS= read -r line; do [ -z "$line" ] || AUTH+=("$line"); done <<EOF4
$(xcode_auth_args)
EOF4
    xcodebuild archive "${CONTAINER[@]}" -scheme "$XCODE_SCHEME" -configuration Release \
      -destination generic/platform=iOS -archivePath "$ARCHIVE" -skipMacroValidation \
      -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} -quiet
    step "Export iOS (ipa)"
    export_ipa "$ARCHIVE" "$XCODE_TEAM"
    IPA="$(ls -t "$OUT_DIR"/*.ipa 2>/dev/null | head -n 1 || true)"
    [ -n "$IPA" ] || die "no .ipa exported to $OUT_DIR"
    IPA="$ROOT/$IPA"
  elif [ "$DO_IOS" = 1 ]; then
    step "Build iOS (ipa)"
    AUTH=(); while IFS= read -r line; do [ -z "$line" ] || AUTH+=("$line"); done <<EOF4
$(xcode_auth_args)
EOF4
    if [ "${#AUTH[@]}" -gt 0 ]; then
      # flutter build ipa exports with the Xcode account only; with the API key, archive and export separately.
      flutter build xcarchive --release ${BUILD_OPTS[@]+"${BUILD_OPTS[@]}"}
      ARCHIVE="$(ls -dt build/ios/archive/*.xcarchive 2>/dev/null | head -n 1 || true)"
      [ -n "$ARCHIVE" ] || die "no .xcarchive produced in build/ios/archive"
      step "Export iOS (ipa)"
      export_ipa "$ROOT/$ARCHIVE" "$(sed -nE 's/.*DEVELOPMENT_TEAM = ([A-Z0-9]+);.*/\1/p' ios/Runner.xcodeproj/project.pbxproj | head -n 1)"
      IPA="$(ls -t "$OUT_DIR"/*.ipa 2>/dev/null | head -n 1 || true)"
      [ -n "$IPA" ] || die "no .ipa exported to $OUT_DIR"
    else
      flutter build ipa --release ${BUILD_OPTS[@]+"${BUILD_OPTS[@]}"}
      IPA="$(ls -t build/ios/ipa/*.ipa 2>/dev/null | head -n 1 || true)"
      [ -n "$IPA" ] || die "no .ipa produced in build/ios/ipa"
      cp "$IPA" "$OUT_DIR/"
      IPA="$OUT_DIR/$(basename "$IPA")"
    fi
    IPA="$ROOT/$IPA"
  fi

  if [ "$DO_ANDROID" = 1 ]; then
    step "Build Android (aab)"
    flutter build appbundle --release ${BUILD_OPTS[@]+"${BUILD_OPTS[@]}"}
    if [ -n "$FLAVOR" ]; then
      AAB="$(ls -t build/app/outputs/bundle/*/*.aab 2>/dev/null | head -n 1 || true)"
    else
      AAB="build/app/outputs/bundle/release/app-release.aab"
    fi
    [ -f "$AAB" ] || die "no .aab produced under build/app/outputs/bundle"
    cp "$AAB" "$OUT_DIR/$APP_NAME-$NEXT.aab"
    AAB="$ROOT/$OUT_DIR/$APP_NAME-$NEXT.aab"
  fi

fi

# ---- commit + tag -----------------------------------------------------------
if [ "$COMMIT" = 1 ]; then
  step "Commit $NEXT"
  git add "$VERSION_FILE"
  git commit -m "release: $APP_NAME $NEXT" -- "$VERSION_FILE"
  RELEASE_COMMIT="$(git rev-parse HEAD)"
  if [ "$TAG" = 1 ]; then
    git tag "$TAG_NAME"
    TAG_MADE=1
    echo "tagged $TAG_NAME"
  fi
fi
COMMITTED=1

# ---- upload -----------------------------------------------------------------
# fastlane reads fastlane/Fastfile and fastlane/.env from the directory it runs in, so run it in this repo.
run_lane() {
  (cd "$TOOLS_DIR" && FASTLANE_SKIP_UPDATE_CHECK=1 FASTLANE_HIDE_CHANGELOG=1 FASTLANE_SKIP_DOCS=1 fastlane "$@")
}

# Bytes this Mac has sent on an interface so far (macOS netstat). Empty when it cannot be read.
net_sent_bytes() { netstat -ib -I "$1" 2>/dev/null | awk '$3 ~ /^<Link/ { print $(NF-1); exit }'; }
file_size() { stat -f %z "$1" 2>/dev/null || stat -c %s "$1" 2>/dev/null || echo 0; }
clock() { printf '%d:%02d' $(($1 / 60)) $(($1 % 60)); }

# Runs an upload lane and shows an estimated progress line. Neither store reports progress to fastlane, so the
# estimate is the bytes this Mac has sent on its default network interface since the upload began, against the
# file size: it can run a little high (other traffic and protocol overhead count too), so it stops at 99% until
# fastlane finishes. fastlane's own output goes to a log that is shown only when the upload fails.
# Usage: [ENV=...] upload_with_progress "Android" /path/file.aab lane
upload_with_progress() {
  local label="$1" file="$2" lane="$3"
  if [ "$VERBOSE" = 1 ] || [ ! -t 1 ]; then run_lane "$lane"; return; fi

  local log pid rc=0 iface total start now elapsed sent0 now_sent sent prev=0 rate=0 pct fill bar="" i
  log="$(mktemp "${TMPDIR:-/tmp}/release-tools-$lane.XXXXXX")"
  total="$(file_size "$file")"
  iface="$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }' || true)"
  sent0=""; [ -z "$iface" ] || sent0="$(net_sent_bytes "$iface")"

  run_lane "$lane" >"$log" 2>&1 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null; rm -f "$log"; printf "\r\033[2K"; echo "  interrupted; the build is kept (retry the upload with: release upload)"; exit 130' INT TERM
  start="$(date +%s)"
  while kill -0 "$pid" 2>/dev/null; do
    now="$(date +%s)"; elapsed=$((now - start))
    now_sent=""; [ -z "$sent0" ] || now_sent="$(net_sent_bytes "$iface")"
    if [ -n "$now_sent" ] && [ "$total" -gt 0 ]; then
      sent=$((now_sent - sent0)); [ "$sent" -ge 0 ] || sent=0
      pct=$((sent * 100 / total)); [ "$pct" -le 99 ] || pct=99
      rate=$(( (rate * 2 + (sent - prev)) / 3 )); [ "$rate" -ge 0 ] || rate=0; prev=$sent        # smoothed bytes per second
      fill=$((pct * 20 / 100)); bar=""
      for ((i = 0; i < 20; i++)); do if [ "$i" -lt "$fill" ]; then bar="${bar}▓"; else bar="${bar}░"; fi; done
      printf '\r\033[2K  Uploading %s  %s ~%d%%  %d of %d MB  %d.%d MB/s  %s' "$label" "$bar" "$pct" \
        "$((sent / 1048576 > total / 1048576 ? total / 1048576 : sent / 1048576))" "$((total / 1048576))" \
        "$((rate / 1048576))" "$((rate * 10 / 1048576 % 10))" "$(clock "$elapsed")"
    else
      printf '\r\033[2K  Uploading %s…  %s' "$label" "$(clock "$elapsed")"
    fi
    sleep 1
  done
  wait "$pid" && rc=0 || rc=$?
  trap - INT TERM
  elapsed=$(( $(date +%s) - start ))
  printf '\r\033[2K'
  if [ "$rc" = 0 ]; then
    echo "  ✔ $label uploaded in $(clock "$elapsed")"
    rm -f "$log"
  else
    echo "  ✗ $label upload failed after $(clock "$elapsed")" >&2
    tail -n 40 "$log" >&2
    echo "  (full fastlane log: $log)" >&2
  fi
  return "$rc"
}

UPLOAD_FAILED=0; UPLOADED=0; FAILED=""
if [ "$UPLOAD" = 1 ]; then
  if [ -n "$IPA" ]; then
    if [ "$REUPLOAD" = 0 ] && [ -f "$(marker_path "$NEXT" ios)" ]; then
      echo "iOS $NEXT was already uploaded; skipping (to send it again: release upload --ios --reupload)"
    else
      step "Upload iOS to TestFlight"
      if IPA_PATH="$IPA" upload_with_progress iOS "$IPA" ios_upload; then
        mark_uploaded "$NEXT" ios; UPLOADED=$((UPLOADED + 1))
        echo "  TestFlight lists it after Apple processes it (often 5-30 min). If it never shows, check the"
        echo "  App Store Connect email for an invalid-binary notice, then: release upload --ios --reupload"
      else UPLOAD_FAILED=1; FAILED="$FAILED ios"; fi
    fi
  fi
  if [ -n "$AAB" ]; then
    if [ "$REUPLOAD" = 0 ] && [ -f "$(marker_path "$NEXT" android)" ]; then
      echo "Android $NEXT was already uploaded; skipping (to send it again: release upload --android --reupload)"
    else
      step "Upload Android to Play"
      if AAB_PATH="$AAB" ANDROID_PACKAGE="$ANDROID_PACKAGE" upload_with_progress Android "$AAB" android_upload; then
        mark_uploaded "$NEXT" android; UPLOADED=$((UPLOADED + 1))
        echo "  Play Console lists it in the $(grep -s '^PLAY_TRACK=' "$TOOLS_DIR/fastlane/.env" | cut -d= -f2- | grep . || echo internal) track. If it is not there:"
        echo "  release upload --android --reupload"
      else UPLOAD_FAILED=1; FAILED="$FAILED android"; fi
    fi
  fi
fi

if [ "$UPLOAD_FAILED" = 1 ]; then
  # A failed upload is usually a store-side problem (a console declaration, an agreement), and the build is
  # fine. So the build, commit and tag are kept by default. --rollback-on-failure undoes them, but only when
  # nothing reached a store: an uploaded build number is taken and must not be reused.
  taken=0; [ -z "$(uploaded_platforms "$NEXT")" ] || taken=1
  if [ "$ROLLBACK_ON_FAIL" = 1 ] && [ "$taken" = 0 ] && [ "$NEXT" != "$CURRENT" ] \
     && { [ -z "$RELEASE_COMMIT" ] || [ "$(git rev-parse HEAD)" = "$RELEASE_COMMIT" ]; }; then
    step "Upload failed: undoing release $NEXT"
    if [ -n "$RELEASE_COMMIT" ]; then
      revert_release commit "$NEXT" "$([ "$TAG_MADE" = 1 ] && echo "$TAG_NAME")" "$CURRENT"
    else
      revert_release worktree "$NEXT" "" "$CURRENT"
    fi
    exit 1
  fi
  echo >&2
  echo "Upload failed for:$FAILED. The build is fine and is kept in $OUT_DIR." >&2
  echo "Fix the problem on the store side, then retry with:" >&2
  for p in $FAILED; do echo "  release upload --$p" >&2; done
  echo "To take the release back instead: release undo" >&2
fi

# ---- summary ----------------------------------------------------------------
step "Done: $NEXT"
[ -n "$IPA" ] && echo "ipa: $IPA"
[ -n "$AAB" ] && echo "aab: $AAB"
[ "$COMMIT" = 1 ] && echo "push when ready: git push --follow-tags"
exit "$UPLOAD_FAILED"
