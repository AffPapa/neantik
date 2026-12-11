#!/bin/zsh

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEVELOPMENT_ROOT="$PROJECT_DIR/.build/neantik-local"
# Hold the same cache lease as the fast test runner through build and packaging.
# The inherited descriptor makes wrapper re-entry explicit without a second lock.
if ! python3 -B "$PROJECT_DIR/scripts/native_cache_lock.py" --root "$DEVELOPMENT_ROOT" --is-held; then
  exec python3 -B "$PROJECT_DIR/scripts/native_cache_lock.py" --root "$DEVELOPMENT_ROOT" -- "$0" "$@"
fi
SOURCE_APP="${NEANTIK_DEV_SOURCE_APP:-$PROJECT_DIR/dist/NeAntik.app}"
if [[ -n "${NEANTIK_DEV_APP_PATH:-}" ]]; then
  DEVELOPMENT_APP="$NEANTIK_DEV_APP_PATH"
  if [[ ! "$DEVELOPMENT_APP" =~ '^/private/tmp/neantik-[A-Za-z0-9_-]+/NeAntik-Dev\.app$' ]]; then
    echo "NEANTIK_DEV_APP_PATH must be a fresh NeAntik-Dev.app directly inside an owner-only /private/tmp/neantik-* directory." >&2
    exit 64
  fi
  DEVELOPMENT_APP_ROOT="${DEVELOPMENT_APP:h}"
  if [[ -L "$DEVELOPMENT_APP_ROOT" || ! -d "$DEVELOPMENT_APP_ROOT" || \
        "$(/usr/bin/stat -f '%u' "$DEVELOPMENT_APP_ROOT")" != "$EUID" || \
        "$(/usr/bin/stat -f '%Lp' "$DEVELOPMENT_APP_ROOT")" != "700" || \
        -e "$DEVELOPMENT_APP" || -L "$DEVELOPMENT_APP" ]]; then
    echo "NEANTIK_DEV_APP_PATH must name an absent app in an owner-only directory owned by this user." >&2
    exit 65
  fi
else
  DEVELOPMENT_APP="$DEVELOPMENT_ROOT/NeAntik-Dev.app"
fi
SWIFT_SCRATCH="$DEVELOPMENT_ROOT/swift"
SWIFT_CACHE="$DEVELOPMENT_ROOT/cache"
SWIFT_CONFIG="$DEVELOPMENT_ROOT/config"
SWIFT_SECURITY="$DEVELOPMENT_ROOT/security"
CLANG_CACHE="$DEVELOPMENT_ROOT/clang-module-cache"
SHOULD_OPEN=1
REFRESH_RUNTIME=0
USE_FRESH_FIXTURE=0
WITHOUT_BUNDLED_CHROMIUM=0

# A `.command` file is launched by Terminal with the user's home directory as
# the working directory. Keep every SwiftPM operation anchored to the project
# so double-click and command-line launches behave identically.
cd "$PROJECT_DIR"

export DEVELOPER_DIR="$(
  "$PROJECT_DIR/scripts/resolve-compatible-developer-dir.sh"
)"
source "$PROJECT_DIR/scripts/resolve-webkit-proxy-build-mode.sh"
case "${NEANTIK_WEBKIT_PROXY_BUILD_MODE:-disabled}" in
  disabled|qualification) ;;
  *)
    echo "The local Dev builder permits only disabled or private QA qualification mode." >&2
    exit 64
    ;;
esac

usage() {
  echo "Использование: ./Develop-NeAntik.command [--no-open] [--refresh-runtime] [--fixture] [--without-bundled-chromium]"
  echo
  echo "  --no-open          собрать и проверить Dev.app, но не открывать"
  echo "  --refresh-runtime  заново клонировать встроенный runtime из dist/NeAntik.app"
  echo "  --fixture          новый временный стенд для проверки, без чтения старых Dev-данных"
  echo "  --without-bundled-chromium  отдельный временный Dev.app для системного WebKit, установленного Chrome и Firefox"
  echo "  NEANTIK_DEV_SOURCE_APP=/path/NeAntik.app  выбрать готовый локальный runtime app без изменения исходного bundle"
  echo "  NEANTIK_DEV_APP_PATH=/private/tmp/neantik-*/NeAntik-Dev.app  вывести новую копию в отдельный QA-каталог"
  echo "  NEANTIK_WEBKIT_PROXY_BUILD_MODE=qualification  включить только private Dev QA gate; owned host упаковывается отдельно"
}

while (( $# > 0 )); do
  case "$1" in
    --no-open)
      SHOULD_OPEN=0
      ;;
    --fixture)
      USE_FRESH_FIXTURE=1
      ;;
    --refresh-runtime)
      REFRESH_RUNTIME=1
      ;;
    --without-bundled-chromium)
      WITHOUT_BUNDLED_CHROMIUM=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Неизвестный параметр: $1" >&2
      usage >&2
      exit 64
      ;;
  esac
  shift
done

case "${NEANTIK_WEBKIT_HOST_ENABLED:-0}" in
  0) ;;
  1) echo "Owned WebKit is not enabled in the Dev launcher: production source/notice coverage and native runtime qualification remain open. The fail-closed launcher is unchanged; see docs/NEXT_1_0_SLICES.md." >&2; exit 78 ;;
  *) echo "NEANTIK_WEBKIT_HOST_ENABLED must be 0 or 1" >&2; exit 64 ;;
esac

if (( WITHOUT_BUNDLED_CHROMIUM == 1 )); then
  if (( REFRESH_RUNTIME == 1 )) || [[ "${NEANTIK_CHROMIUM_ONLY:-0}" == "1" ]] ||
     { [[ "${NEANTIK_WEBKIT_PROXY_BUILD_MODE:-disabled}" == "qualification" ]] && (( SHOULD_OPEN == 1 )); }; then
    echo "Режим без встроенного Chromium использует системный WebKit и отдельный временный стенд." >&2
    exit 64
  fi
  USE_FRESH_FIXTURE=1
fi

if (( WITHOUT_BUNDLED_CHROMIUM == 0 )); then
  if [[ -L "$SOURCE_APP" || ! -d "$SOURCE_APP" || \
        ! -d "$SOURCE_APP/Contents/Resources/NeAntik Browser.app" ]]; then
    echo "Не найден встроенный Chromium в $SOURCE_APP" >&2
    echo "Укажи готовый локальный NeAntik.app через NEANTIK_DEV_SOURCE_APP либо подготовь Direct-кандидат." >&2
    exit 66
  fi

  # This launcher uses system WebKit. Keep owned WebKit and its trust pins
  # out of the ad-hoc signed Dev copy.
  for input_app in "$SOURCE_APP" "$DEVELOPMENT_APP"; do
    [[ -d "$input_app" ]] || continue
    owned_payload="$input_app/Contents/Helpers/webkit-v1"
    if [[ -e "$owned_payload" || -L "$owned_payload" ]] ||
       /usr/libexec/PlistBuddy -c 'Print :NeAntikWebKitHostV1' "$input_app/Contents/Info.plist" >/dev/null 2>&1 ||
       /usr/libexec/PlistBuddy -c 'Print :NeAntikWebKitRuntimeV1' "$input_app/Contents/Info.plist" >/dev/null 2>&1 ||
       /usr/libexec/PlistBuddy -c 'Print :NeAntikWebKitNetworkProcessV1' "$input_app/Contents/Info.plist" >/dev/null 2>&1; then
      echo "Dev launcher requires a source and destination without a preexisting owned WebKit host." >&2
      exit 78
    fi
  done
fi

mkdir -p \
  "$DEVELOPMENT_ROOT" \
  "$SWIFT_CACHE" \
  "$SWIFT_CONFIG" \
  "$SWIFT_SECURITY" \
  "$CLANG_CACHE"

# SwiftPM also compiles the manifest for --show-bin-path. Keep every invocation
# on the same project-owned caches, including commands that do not build code.
export CLANG_MODULE_CACHE_PATH="$CLANG_CACHE"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_CACHE"
export TMPDIR="$DEVELOPMENT_ROOT"

echo "NeAntik — быстрый локальный запуск интерфейса"
echo "Публичный релиз, dist, notarization и сайт не изменяются."
echo "Xcode: $DEVELOPER_DIR"
echo

SECONDS=0
CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" \
SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_CACHE" \
TMPDIR="$DEVELOPMENT_ROOT" \
swift build \
  --build-system native \
  --jobs 2 \
  --disable-sandbox \
  --disable-dependency-cache \
  --manifest-cache local \
  --cache-path "$SWIFT_CACHE" \
  --config-path "$SWIFT_CONFIG" \
  --security-path "$SWIFT_SECURITY" \
  --scratch-path "$SWIFT_SCRATCH" \
  --configuration debug \
  --product NeAntik
BUILD_SECONDS=$SECONDS

BIN_PATH="$(
  swift build \
    --build-system native \
    --disable-sandbox \
    --disable-dependency-cache \
    --manifest-cache local \
    --cache-path "$SWIFT_CACHE" \
    --config-path "$SWIFT_CONFIG" \
    --security-path "$SWIFT_SECURITY" \
    --scratch-path "$SWIFT_SCRATCH" \
    --configuration debug \
    --show-bin-path
)"
MANAGER_BINARY="$BIN_PATH/NeAntik"
if [[ ! -x "$MANAGER_BINARY" ]]; then
  echo "Swift-бинарник не найден: $MANAGER_BINARY" >&2
  exit 70
fi

if (( WITHOUT_BUNDLED_CHROMIUM == 1 )); then
  if [[ -z "${NEANTIK_DEV_APP_PATH:-}" ]]; then
    DEVELOPMENT_APP="$(mktemp -d /private/tmp/neantik-manager-only-XXXXXXXX)/NeAntik-Dev.app"
  fi
  mkdir -m 700 "$DEVELOPMENT_APP"
  mkdir -p "$DEVELOPMENT_APP/Contents/MacOS" "$DEVELOPMENT_APP/Contents/Resources"
  /bin/cp "$PROJECT_DIR/Resources/Info.plist" "$DEVELOPMENT_APP/Contents/Info.plist"
  /bin/cp "$PROJECT_DIR/Resources/NeAntik.icns" "$PROJECT_DIR/Resources/PrivacyInfo.xcprivacy" \
    "$DEVELOPMENT_APP/Contents/Resources/"
elif (( REFRESH_RUNTIME == 1 )) || \
   [[ ! -d "$DEVELOPMENT_APP/Contents/Resources/NeAntik Browser.app" ]]; then
  echo "Один раз клонирую встроенный runtime для Dev.app…"
  if [[ -e "$DEVELOPMENT_APP" ]]; then
    /bin/rm -rf "$DEVELOPMENT_APP"
  fi
  /bin/cp -cR "$SOURCE_APP" "$DEVELOPMENT_APP"
fi
DEVELOPMENT_RUNTIME_APP="$DEVELOPMENT_APP/Contents/Resources/NeAntik Browser.app"

# The Dev copy uses an ad-hoc signature and its own bundle identifier.
/bin/rm -f "$DEVELOPMENT_APP/Contents/embedded.provisionprofile"

# A cached Dev.app may contain SiteProtection resources from an older manager.
# Refresh only the disposable app copy so the compiled manager and sealed
# policy payload always come from the same source checkout.
/bin/rm -rf "$DEVELOPMENT_APP/Contents/Resources/SiteProtection"
/usr/bin/ditto --norsrc \
  "$PROJECT_DIR/Resources/SiteProtection" \
  "$DEVELOPMENT_APP/Contents/Resources/SiteProtection"
python3 -B "$PROJECT_DIR/scripts/verify_site_protection_package.py" \
  --project-root "$PROJECT_DIR" --app "$DEVELOPMENT_APP"

INFO_PLIST="$DEVELOPMENT_APP/Contents/Info.plist"
# The copied release marker describes its original executable, not this build.
if (( WITHOUT_BUNDLED_CHROMIUM == 1 )); then
  engine_scope="external-browsers-system-webkit-dev"
  /usr/libexec/PlistBuddy -c 'Set :NeAntikUpdateChannelEnabled false' "$INFO_PLIST"
elif [[ "${NEANTIK_CHROMIUM_ONLY:-0}" == "1" ]]; then
  engine_scope="chromium-only"
else
  engine_scope="chromium-system-webkit-dev"
fi
/usr/libexec/PlistBuddy -c 'Delete :NeAntikEngineScope' "$INFO_PLIST" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :NeAntikEngineScope string $engine_scope" "$INFO_PLIST"
DEVELOPMENT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PROJECT_DIR/Resources/Info.plist")"
DEVELOPMENT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PROJECT_DIR/Resources/Info.plist")"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $DEVELOPMENT_VERSION" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $DEVELOPMENT_BUILD" "$INFO_PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleIdentifier app.neantik.desktop.dev" \
  "$INFO_PLIST"
# A copied release bundle may carry the production-only BrowserData backup
# capability. The Dev identity must never inherit it: the backup composition
# correctly refuses that capability outside the production bundle ID.
/usr/libexec/PlistBuddy \
  -c 'Delete :NeAntikBrowserDataBackupEnabled' \
  "$INFO_PLIST" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy \
  -c 'Add :NeAntikBrowserDataBackupEnabled bool false' \
  "$INFO_PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleDisplayName NeAntik Dev" \
  "$INFO_PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleName NeAntik Dev" \
  "$INFO_PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleDevelopmentRegion ru" \
  "$INFO_PLIST"
if ! /usr/libexec/PlistBuddy \
    -c "Print :CFBundleLocalizations" \
    "$INFO_PLIST" >/dev/null 2>&1; then
  /usr/libexec/PlistBuddy \
    -c "Add :CFBundleLocalizations array" \
    "$INFO_PLIST"
fi
if ! /usr/libexec/PlistBuddy \
    -c "Print :CFBundleLocalizations:0" \
    "$INFO_PLIST" >/dev/null 2>&1; then
  /usr/libexec/PlistBuddy \
    -c "Add :CFBundleLocalizations:0 string ru" \
    "$INFO_PLIST"
else
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleLocalizations:0 ru" \
    "$INFO_PLIST"
fi
mkdir -p "$DEVELOPMENT_APP/Contents/Resources/ru.lproj"
/bin/cp \
  "$PROJECT_DIR/Resources/ru.lproj/InfoPlist.strings" \
  "$PROJECT_DIR/Resources/ru.lproj/Localizable.strings" \
  "$DEVELOPMENT_APP/Contents/Resources/ru.lproj/"
if ! /usr/libexec/PlistBuddy -c "Print :CFBundleLocalizations:1" "$INFO_PLIST" >/dev/null 2>&1; then
  /usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations:1 string en" "$INFO_PLIST"
else
  /usr/libexec/PlistBuddy -c "Set :CFBundleLocalizations:1 en" "$INFO_PLIST"
fi
mkdir -p "$DEVELOPMENT_APP/Contents/Resources/en.lproj"
/bin/cp \
  "$PROJECT_DIR/Resources/en.lproj/InfoPlist.strings" \
  "$PROJECT_DIR/Resources/en.lproj/Localizable.strings" \
  "$PROJECT_DIR/Resources/en.lproj/Help.strings" \
  "$PROJECT_DIR/Resources/en.lproj/Errors.strings" \
  "$PROJECT_DIR/Resources/en.lproj/Pages.strings" \
  "$PROJECT_DIR/Resources/en.lproj/Status.strings" \
  "$DEVELOPMENT_APP/Contents/Resources/en.lproj/"

# The localized production strings intentionally call the product "NeAntik".
# Keep the isolated engineering bundle visibly distinct after those resources
# are copied so testers never confuse Dev.app with a release installation.
DEVELOPMENT_INFO_STRINGS="$DEVELOPMENT_APP/Contents/Resources/ru.lproj/InfoPlist.strings"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleDisplayName NeAntik Dev" \
  "$DEVELOPMENT_INFO_STRINGS"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleName NeAntik Dev" \
  "$DEVELOPMENT_INFO_STRINGS"

/bin/cp "$MANAGER_BINARY" \
  "$DEVELOPMENT_APP/Contents/MacOS/NeAntik"

# A cached or engineering runtime can have a valid main executable while one
# of its nested Chromium helpers or sealed resources is no longer valid. The
# manager process then fails at the real launch boundary even though a shallow
# signature inspection looks healthy. Repair only the isolated Dev.app copy
# with an ad-hoc signature; never mutate dist or invoke Developer ID,
# notarization or stapling from this fast path.
if (( WITHOUT_BUNDLED_CHROMIUM == 0 )) && ! /usr/bin/codesign \
    --verify \
    --deep \
    --strict \
    "$DEVELOPMENT_RUNTIME_APP" \
    >/dev/null 2>&1; then
  echo "Восстанавливаю локальную ad-hoc подпись Chromium для Dev.app…"
  /usr/bin/codesign \
    --force \
    --deep \
    --sign - \
    "$DEVELOPMENT_RUNTIME_APP"
fi

if (( USE_FRESH_FIXTURE == 1 )); then
  # Cached Dev bundles may predate this feature key. Recreate it as a bool
  # only in the disposable Dev copy; production bundle inputs stay unchanged.
  /usr/libexec/PlistBuddy -c 'Delete :NeAntikWebKitMediaPolicyEnabled' "$INFO_PLIST" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c 'Add :NeAntikWebKitMediaPolicyEnabled bool true' "$INFO_PLIST"
  DEVELOPMENT_FIXTURE_ROOT="$(mktemp -d /private/tmp/neantik-dev-fixture.XXXXXXXX)"
  /usr/libexec/PlistBuddy -c 'Delete :NeAntikDevelopmentFixtureRoot' "$INFO_PLIST" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :NeAntikDevelopmentFixtureRoot string $DEVELOPMENT_FIXTURE_ROOT" "$INFO_PLIST"
else
  /usr/libexec/PlistBuddy -c 'Delete :NeAntikDevelopmentFixtureRoot' "$INFO_PLIST" >/dev/null 2>&1 || true
fi

if (( WITHOUT_BUNDLED_CHROMIUM == 0 )); then
  /usr/bin/codesign \
    --verify \
    --deep \
    --strict \
    "$DEVELOPMENT_RUNTIME_APP"
fi
/usr/bin/codesign \
  --force \
  --deep \
  --sign - \
  "$DEVELOPMENT_APP"
if (( WITHOUT_BUNDLED_CHROMIUM == 0 )); then
  /usr/bin/codesign \
    --verify \
    --deep \
    --strict \
    "$DEVELOPMENT_RUNTIME_APP"
fi
/usr/bin/codesign \
  --verify \
  --deep \
  --strict \
  "$DEVELOPMENT_APP"

echo
echo "PASS: NeAntik Dev.app готов за ${BUILD_SECONDS} с."
echo "Приложение: $DEVELOPMENT_APP"
if (( USE_FRESH_FIXTURE == 1 )); then
  echo "Данные: $DEVELOPMENT_FIXTURE_ROOT (временный стенд)"
  echo "Пароли: изолированное тестовое хранилище"
else
  echo "Данные: ~/Library/Application Support/NeAntik Development"
  echo "Связка ключей: app.neantik.dev.proxy"
fi

if (( SHOULD_OPEN == 1 )); then
  if (( WITHOUT_BUNDLED_CHROMIUM == 0 )); then
    /usr/bin/osascript \
      -e 'tell application id "app.neantik.desktop.dev" to quit' \
      >/dev/null 2>&1 || true
  fi
  if (( USE_FRESH_FIXTURE == 1 )); then
    export NEANTIK_DEVELOPMENT_DATA_ROOT="$DEVELOPMENT_FIXTURE_ROOT"
    echo "Открываю новый временный Dev-стенд. Существующие Dev-данные сохранены."
  fi
  echo "Открываю изолированную локальную версию."
  # LaunchServices attaches app/scene command focus consistently with Finder.
  # The synthetic root is embedded in Dev Info.plist; no production data is read.
  exec /usr/bin/open -n "$DEVELOPMENT_APP"
else
  echo "Открытие пропущено (--no-open)."
fi
