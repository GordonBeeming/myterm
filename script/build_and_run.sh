#!/usr/bin/env bash
set -euo pipefail

CHANNEL="development"
MODE="run"
LOCAL_RUST_TERMINAL=0
RUST_WORKSPACES=0
ISOLATED_RUST_WORKSPACES=0
RUST_RELEASE_REHEARSAL=0

usage() {
  echo "usage: $0 [--prod|--local-rust-terminal|--local-rust-workspaces|--rust-release-rehearsal] [--bundle|--debug|--logs|--telemetry|--verify|--print-plan]" >&2
}

while (($#)); do
  case "$1" in
    --prod)
      CHANNEL="production"
      ;;
    --local-rust-terminal)
      LOCAL_RUST_TERMINAL=1
      ;;
    --local-rust-workspaces)
      LOCAL_RUST_TERMINAL=1
      RUST_WORKSPACES=1
      ISOLATED_RUST_WORKSPACES=1
      ;;
    --rust-release-rehearsal)
      RUST_RELEASE_REHEARSAL=1
      ;;
    --bundle|--debug|--logs|--telemetry|--verify|--print-plan)
      if [[ "$MODE" != "run" ]]; then
        usage
        exit 2
      fi
      MODE="$1"
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage
      exit 2
      ;;
  esac
  shift
done

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
MIN_SYSTEM_VERSION="14.0"
VERSION="${MYTERM_VERSION:-1.0.0}"
BUILD_NUMBER="${MYTERM_BUILD:-1}"
DISTRIBUTION="${MYTERM_DISTRIBUTION:-0}"
SHIP_RUST_WORKSPACES="${MYTERM_SHIP_RUST_WORKSPACES:-0}"
RELEASE_CHANNEL="${MYTERM_RELEASE_CHANNEL:-stable}"
ENTITLEMENTS_PATH="${MYTERM_ENTITLEMENTS_PATH:-$ROOT_DIR/Packaging/MyTerm.entitlements}"

if [[ "$SHIP_RUST_WORKSPACES" != "0" && "$SHIP_RUST_WORKSPACES" != "1" ]]; then
  echo "MYTERM_SHIP_RUST_WORKSPACES must be 0 or 1" >&2
  exit 2
fi
if [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  if [[ "$CHANNEL" != "production" || "$DISTRIBUTION" != "1" || "$RUST_RELEASE_REHEARSAL" == "1" || "$LOCAL_RUST_TERMINAL" == "1"
        || ( "$MODE" != "--bundle" && "$MODE" != "--print-plan" ) ]]; then
    echo "MYTERM_SHIP_RUST_WORKSPACES requires --prod, MYTERM_DISTRIBUTION=1 and --bundle or --print-plan." >&2
    exit 2
  fi
  LOCAL_RUST_TERMINAL=1
  RUST_WORKSPACES=1
  MIN_SYSTEM_VERSION="26.0"
fi

if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  if [[ "$CHANNEL" != "development" || "$LOCAL_RUST_TERMINAL" == "1" || "$DISTRIBUTION" != "0" ]]; then
    echo "The Rust release rehearsal is a standalone, local build mode." >&2
    exit 2
  fi
  CHANNEL="production"
  LOCAL_RUST_TERMINAL=1
  RUST_WORKSPACES=1
fi

# The normal signed dev app shares a session owner within its existing profile.
# The Rust server requires an Apple-issued signature for local peer authentication.
if [[ "$CHANNEL" == "development" && "$DISTRIBUTION" == "0" && "$LOCAL_RUST_TERMINAL" == "0"
      && "${CODESIGN_IDENTITY:-}" != "-" ]]; then
  LOCAL_RUST_TERMINAL=1
  RUST_WORKSPACES=1
fi

if [[ "$CHANNEL" == "production" ]]; then
  APP_NAME="myterm"
  BUNDLE_ID="com.gordonbeeming.myterm"
  BUILD_CONFIGURATION="release"
  BUILD_ARGS=(--configuration release -Xswiftc -DMYTERM_PRODUCTION)
else
  APP_NAME="myterm-dev"
  BUNDLE_ID="com.gordonbeeming.myterm.dev"
  BUILD_CONFIGURATION="debug"
  BUILD_ARGS=(--configuration debug)
fi

if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  BUNDLE_ID="com.gordonbeeming.myterm.rust-rehearsal"
  DIST_DIR="$DIST_DIR/rust-release-rehearsal"
  BUILD_ARGS+=(--scratch-path "$ROOT_DIR/.build/rust-release-rehearsal" -Xswiftc -DMYTERM_RUST_RELEASE_REHEARSAL)
elif [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  BUILD_ARGS+=(--scratch-path "$ROOT_DIR/.build/rust-production-workspaces")
elif [[ "$ISOLATED_RUST_WORKSPACES" == "1" ]]; then
  DIST_DIR="$DIST_DIR/rust-workspaces"
fi
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_BINARY="$APP_MACOS/$APP_NAME"
INFO_PLIST="$APP_CONTENTS/Info.plist"
APPLICATION_SUPPORT_DIRECTORY="${MYTERM_APPLICATION_SUPPORT_DIRECTORY:-$HOME/Library/Application Support}"
if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  APPLICATION_SUPPORT_DIRECTORY="${MYTERM_APPLICATION_SUPPORT_DIRECTORY:-}"
elif [[ "$ISOLATED_RUST_WORKSPACES" == "1" ]]; then
  APPLICATION_SUPPORT_DIRECTORY="$APPLICATION_SUPPORT_DIRECTORY/MyTerm Rust Workspaces Development"
fi
if [[ -n "$APPLICATION_SUPPORT_DIRECTORY" ]]; then
  WORKSPACE_STATE_PATH="$APPLICATION_SUPPORT_DIRECTORY/$APP_NAME/workspace-state.json"
else
  WORKSPACE_STATE_PATH="isolated-support-directory-required/$APP_NAME/workspace-state.json"
fi

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "MYTERM_VERSION must use major.minor or major.minor.patch format" >&2
  exit 2
fi

if [[ ! "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
  echo "MYTERM_BUILD must be a positive integer" >&2
  exit 2
fi

if [[ "$RELEASE_CHANNEL" != "stable" && "$RELEASE_CHANNEL" != "beta" ]]; then
  echo "MYTERM_RELEASE_CHANNEL must be stable or beta" >&2
  exit 2
fi

if [[ "$DISTRIBUTION" != "0" && "$DISTRIBUTION" != "1" ]]; then
  echo "MYTERM_DISTRIBUTION must be 0 or 1" >&2
  exit 2
fi

if [[ "$LOCAL_RUST_TERMINAL" == "1" && "$RUST_RELEASE_REHEARSAL" == "0" && "$SHIP_RUST_WORKSPACES" == "0" && ( "$CHANNEL" != "development" || "$DISTRIBUTION" != "0" ) ]]; then
  echo "The local Rust terminal is available only in development bundles." >&2
  exit 2
fi
if [[ "$LOCAL_RUST_TERMINAL" == "1" ]]; then
  BUILD_ARGS+=(-Xswiftc -DMYTERM_LOCAL_RUST_TERMINAL)
fi

if [[ "$RUST_WORKSPACES" == "1" ]]; then
  BUILD_ARGS+=(-Xswiftc -DMYTERM_RUST_WORKSPACES -Xswiftc -DMYTERM_WEZTERM_CHECKPOINT)
fi
if [[ "$ISOLATED_RUST_WORKSPACES" == "1" ]]; then
  BUILD_ARGS+=(-Xswiftc -DMYTERM_ISOLATED_RUST_WORKSPACES)
  # Only script/run_account_dev.sh asks for this: it points the app at a relay on this machine.
  if [[ "${MYTERM_BUILD_TEST_RELAY_HOOK:-0}" == "1" ]]; then
    BUILD_ARGS+=(-Xswiftc -DMYTERM_TEST_RELAY_HOOK)
  fi
fi

if [[ "$MODE" == "--print-plan" ]]; then
  printf 'channel=%s\n' "$CHANNEL"
  printf 'app_name=%s\n' "$APP_NAME"
  printf 'bundle_id=%s\n' "$BUNDLE_ID"
  printf 'app_bundle=%s\n' "$APP_BUNDLE"
  printf 'workspace_state_path=%s\n' "$WORKSPACE_STATE_PATH"
  printf 'instance_policy=focus-existing\n'
  printf 'build_configuration=%s\n' "$BUILD_CONFIGURATION"
  if [[ "$LOCAL_RUST_TERMINAL" == "1" ]]; then printf 'local_rust_terminal=1\n'; fi
  if [[ "$RUST_WORKSPACES" == "1" ]]; then printf 'local_rust_workspaces=1\n'; fi
  if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then printf 'rust_release_rehearsal=1\n'; fi
  if [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then printf 'ship_rust_workspaces=1\n'; fi
  if [[ "$LOCAL_RUST_TERMINAL" == "1" ]]; then printf 'rust_server=%s\n' "$APP_MACOS/myterm-server"; fi
  if [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
    printf 'server_manager=%s\n' "$APP_MACOS/MyTermServerManager"
    printf 'server_manifest=%s\n' "$APP_RESOURCES/MyTermServerManifest.json"
  fi
  exit 0
fi

if [[ "$LOCAL_RUST_TERMINAL" == "1" && ! -f "$ROOT_DIR/Services/terminal-state/dependencies/prepare.py" ]]; then
  echo "The Rust terminal build requires the pinned terminal-state engine preparation script." >&2
  exit 2
fi
if [[ "$RUST_WORKSPACES" == "1" && ! -f "$ROOT_DIR/Vendor/SwiftTerm/Sources/SwiftTerm/CheckpointBridge.swift" ]]; then
  echo "Rust workspaces require the native SwiftTerm checkpoint importer." >&2
  exit 2
fi

if [[ "$RUST_RELEASE_REHEARSAL" == "1" && "$MODE" != "--bundle" ]]; then
  if [[ "$MODE" != "run" ]]; then
    echo "Use --bundle for headless verification or omit the mode to launch the rehearsal." >&2
    exit 2
  fi
  if [[ "$APPLICATION_SUPPORT_DIRECTORY" != /* || ! -d "$APPLICATION_SUPPORT_DIRECTORY" ]]; then
    echo "Set MYTERM_APPLICATION_SUPPORT_DIRECTORY to an existing, private copy's absolute parent directory." >&2
    exit 2
  fi
fi

source "$ROOT_DIR/script/select_signing_identity.sh"
if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  SIGNING_IDENTITY="$(myterm_select_signing_identity 1)"
else
  SIGNING_IDENTITY="$(myterm_select_signing_identity "$DISTRIBUTION")"
fi
# Pull requests build the release bundle without the certificate. Version 0.0.0 is never released,
# so this can't produce an ad hoc build that anyone could ship.
if [[ "${MYTERM_AD_HOC_RELEASE_CHECK:-0}" == "1" && "$VERSION" != "0.0.0" ]]; then
  echo "MYTERM_AD_HOC_RELEASE_CHECK only builds version 0.0.0." >&2
  exit 2
fi
if [[ "$LOCAL_RUST_TERMINAL" == "1" && "$SIGNING_IDENTITY" == "-" && "${MYTERM_AD_HOC_RELEASE_CHECK:-0}" != "1" ]]; then
  echo "The local Rust terminal requires an Apple-issued signing identity." >&2
  exit 2
fi

cd "$ROOT_DIR"
python3 -B "$ROOT_DIR/Vendor/MyTermApproval/prepare.py" --swift-host
swift build --product MyTerm "${BUILD_ARGS[@]}"
swift build --product MyTermSessionHost "${BUILD_ARGS[@]}"
swift build --product MyTermUpdateAgent "${BUILD_ARGS[@]}"
if [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  swift build --product MyTermServerManager "${BUILD_ARGS[@]}"
fi
BUILD_BINARY="$(swift build --show-bin-path "${BUILD_ARGS[@]}")/MyTerm"
RESOURCE_BUNDLE="$(dirname "$BUILD_BINARY")/SwiftTerm_SwiftTerm.bundle"
if [[ ! -d "$RESOURCE_BUNDLE" ]]; then
  echo "SwiftTerm's compiled resource bundle is missing: $RESOURCE_BUNDLE" >&2
  exit 1
fi
if [[ "$LOCAL_RUST_TERMINAL" == "1" ]]; then
  RUST_TARGET_DIR="$ROOT_DIR/.build/local-rust-terminal"
  RUST_BUILD_ARGS=()
  if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
    RUST_TARGET_DIR="$ROOT_DIR/.build/rust-release-rehearsal-server"
    RUST_BUILD_ARGS+=(--features release-rehearsal)
  elif [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
    RUST_TARGET_DIR="$ROOT_DIR/.build/rust-production-workspaces-server"
    RUST_BUILD_ARGS+=(--features production)
  fi
  python3 "$ROOT_DIR/Services/terminal-state/dependencies/prepare.py"
  MACOSX_DEPLOYMENT_TARGET="$MIN_SYSTEM_VERSION" cargo +1.99.1 build --locked --release \
    --manifest-path "$ROOT_DIR/Services/local-terminal/Cargo.toml" --target-dir "$RUST_TARGET_DIR" \
    ${RUST_BUILD_ARGS[@]+"${RUST_BUILD_ARGS[@]}"}
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS" "$APP_RESOURCES"
cp "$BUILD_BINARY" "$APP_BINARY"
cp "$(dirname "$BUILD_BINARY")/MyTermSessionHost" "$APP_MACOS/MyTermSessionHost"
cp "$(dirname "$BUILD_BINARY")/MyTermUpdateAgent" "$APP_MACOS/MyTermUpdateAgent"
cp -R "$RESOURCE_BUNDLE" "$APP_RESOURCES/"
cp "$ROOT_DIR/Resources/MyTerm.icns" "$APP_RESOURCES/MyTerm.icns"
cp "$ROOT_DIR/Resources/myterm-browser" "$APP_RESOURCES/myterm-browser"
cp "$ROOT_DIR/Resources/open" "$APP_RESOURCES/open"
cp "$ROOT_DIR/Resources/myterm-bash-env" "$APP_RESOURCES/myterm-bash-env"
cp "$ROOT_DIR/Resources/myterm-agent-hook" "$APP_RESOURCES/myterm-agent-hook"
cp "$ROOT_DIR/Resources/myterm-agent-normalize.js" "$APP_RESOURCES/myterm-agent-normalize.js"
cp "$ROOT_DIR/Resources/myterm-antigravity-status" "$APP_RESOURCES/myterm-antigravity-status"
cp "$ROOT_DIR/Resources/myterm-bash-startup" "$APP_RESOURCES/myterm-bash-startup"
cp "$ROOT_DIR/Resources/myterm-fish-startup.fish" "$APP_RESOURCES/myterm-fish-startup.fish"
for launcher in agy codex codex-statusline myterm-codex myterm-claude; do
  cp "$ROOT_DIR/Resources/$launcher" "$APP_RESOURCES/$launcher"
  chmod +x "$APP_RESOURCES/$launcher"
done
cp -R "$ROOT_DIR/Resources/myterm-claude-activity" "$APP_RESOURCES/"
cp -R "$ROOT_DIR/Resources/Fonts" "$APP_RESOURCES/Fonts"
cp -R "$ROOT_DIR/Resources/zsh" "$APP_RESOURCES/"
chmod +x "$APP_BINARY"
chmod +x "$APP_RESOURCES/myterm-browser"
chmod +x "$APP_RESOURCES/open"

cp "$ROOT_DIR/Packaging/Info.plist" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $APP_NAME" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Add :MyTermReleaseChannel string $RELEASE_CHANNEL" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c 'Add :MyTermChannelConfigurationVersion integer 1' "$INFO_PLIST"
# Read before switching back to a release: one without it sees only one server's terminals.
/usr/libexec/PlistBuddy -c 'Add :MyTermSeveralServerOwners bool true' "$INFO_PLIST"
if [[ "$RUST_RELEASE_REHEARSAL" == "1" || "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  /usr/libexec/PlistBuddy -c 'Add :MyTermRustWorkspaces bool true' "$INFO_PLIST"
fi
if [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  /usr/libexec/PlistBuddy -c 'Add :MyTermServerManifestVersion integer 1' "$INFO_PLIST"
fi
if [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  bash "$ROOT_DIR/script/configure_url_handlers.sh" development "$BUNDLE_ID" "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 myterm-rust-rehearsal' "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c 'Delete :CFBundleDocumentTypes' "$INFO_PLIST"
  /usr/libexec/PlistBuddy -c 'Set :UTExportedTypeDeclarations:0:UTTypeIdentifier com.gordonbeeming.myterm.rust-rehearsal.sidebar-item' "$INFO_PLIST"
else
  bash "$ROOT_DIR/script/configure_url_handlers.sh" "$CHANNEL" "$BUNDLE_ID" "$INFO_PLIST"
fi
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $MIN_SYSTEM_VERSION" "$INFO_PLIST"


CODESIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID")
if [[ "$DISTRIBUTION" == "1" ]]; then
  CODESIGN_ARGS+=(--options runtime --timestamp)
elif [[ "$LOCAL_RUST_TERMINAL" == "1" ]]; then
  CODESIGN_ARGS+=(--options runtime)
fi
if [[ -f "$ENTITLEMENTS_PATH" ]]; then
  CODESIGN_ARGS+=(--entitlements "$ENTITLEMENTS_PATH")
fi
HOST_CODESIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID.session-host")
if [[ "$DISTRIBUTION" == "1" ]]; then
  HOST_CODESIGN_ARGS+=(--options runtime --timestamp)
elif [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  HOST_CODESIGN_ARGS+=(--options runtime)
fi
codesign "${HOST_CODESIGN_ARGS[@]}" "$APP_MACOS/MyTermSessionHost"
UPDATE_CODESIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID.update-agent")
if [[ "$DISTRIBUTION" == "1" ]]; then
  UPDATE_CODESIGN_ARGS+=(--options runtime --timestamp)
elif [[ "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
  UPDATE_CODESIGN_ARGS+=(--options runtime)
fi
codesign "${UPDATE_CODESIGN_ARGS[@]}" "$APP_MACOS/MyTermUpdateAgent"
if [[ "$LOCAL_RUST_TERMINAL" == "1" ]]; then
  cp "$RUST_TARGET_DIR/release/myterm-server" "$APP_MACOS/myterm-server"
  RUST_CODESIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID.local-terminal" --options runtime)
  if [[ "$DISTRIBUTION" == "1" ]]; then RUST_CODESIGN_ARGS+=(--timestamp); fi
  codesign "${RUST_CODESIGN_ARGS[@]}" "$APP_MACOS/myterm-server"
  if [[ "$DISTRIBUTION" == "1" || "$RUST_RELEASE_REHEARSAL" == "1" ]]; then
    # Installed updaters verify this exact path and require a regular signed file.
    cp "$APP_MACOS/myterm-server" "$APP_MACOS/myterm-local-terminal"
  fi
fi
if [[ "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  # Both helper bundles present as "MyTerm" and carry the usage strings macOS needs before it
  # prompts on behalf of the programs a pane runs.
  write_helper_info_plist() {
    python3 - "$INFO_PLIST" "$1" "$2" "$3" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as source:
    client = plistlib.load(source)
identity = {
    key: value for key, value in client.items()
    if key.endswith("UsageDescription") or key in {
        "NSBonjourServices", "CFBundleVersion", "CFBundleShortVersionString",
        "CFBundleIconFile", "LSMinimumSystemVersion",
    }
}
identity.update({
    "CFBundleIdentifier": sys.argv[3],
    "CFBundleExecutable": sys.argv[4],
    "CFBundlePackageType": "APPL",
    "CFBundleName": "MyTerm",
    "CFBundleDisplayName": "MyTerm",
    "LSBackgroundOnly": True,
})
with open(sys.argv[2], "wb") as target:
    plistlib.dump(identity, target)
PY
  }
  PERMISSION_APP="$APP_CONTENTS/Helpers/MyTerm.app"
  mkdir -p "$PERMISSION_APP/Contents/MacOS" "$PERMISSION_APP/Contents/Resources"
  cp "$ROOT_DIR/Resources/MyTerm.icns" "$PERMISSION_APP/Contents/Resources/MyTerm.icns"
  write_helper_info_plist "$PERMISSION_APP/Contents/Info.plist" \
    "com.gordonbeeming.myterm.server-permissions" MyTermServerPermissionIdentity
  xcrun clang -arch arm64 -mmacosx-version-min="$MIN_SYSTEM_VERSION" \
    "$ROOT_DIR/Packaging/MyTermServerPermissionIdentity.c" \
    -o "$PERMISSION_APP/Contents/MacOS/MyTermServerPermissionIdentity"
  PERMISSION_SIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID.server-permissions" --options runtime --timestamp)
  if [[ -f "$ENTITLEMENTS_PATH" ]]; then
    PERMISSION_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS_PATH")
  fi
  codesign "${PERMISSION_SIGN_ARGS[@]}" "$PERMISSION_APP"
  # The server runs from this bundle. macOS attributes the privacy requests of the server, its
  # session owner and every shell to the bundle identifier and signing team, which stay the same
  # across releases, so a grant made once survives each server update. The standalone
  # Contents/MacOS/myterm-server stays for releases whose updaters predate the bundle.
  SERVER_APP="$APP_CONTENTS/Helpers/MyTerm Server.app"
  mkdir -p "$SERVER_APP/Contents/MacOS" "$SERVER_APP/Contents/Resources"
  cp "$ROOT_DIR/Resources/MyTerm.icns" "$SERVER_APP/Contents/Resources/MyTerm.icns"
  write_helper_info_plist "$SERVER_APP/Contents/Info.plist" "$BUNDLE_ID.local-terminal" myterm-server
  cp "$RUST_TARGET_DIR/release/myterm-server" "$SERVER_APP/Contents/MacOS/myterm-server"
  SERVER_BUNDLE_SIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID.local-terminal" --options runtime --timestamp)
  if [[ -f "$ENTITLEMENTS_PATH" ]]; then
    SERVER_BUNDLE_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS_PATH")
  fi
  codesign "${SERVER_BUNDLE_SIGN_ARGS[@]}" "$SERVER_APP"
  cp "$(dirname "$BUILD_BINARY")/MyTermServerManager" "$APP_MACOS/MyTermServerManager"
  codesign --force --sign "$SIGNING_IDENTITY" --identifier "$BUNDLE_ID.server-manager" \
    --options runtime --timestamp "$APP_MACOS/MyTermServerManager"
  SERVER_SHA256="$(/usr/bin/shasum -a 256 "$APP_MACOS/myterm-server")"
  SERVER_SHA256="${SERVER_SHA256%% *}"
  MANAGER_SHA256="$(/usr/bin/shasum -a 256 "$APP_MACOS/MyTermServerManager")"
  MANAGER_SHA256="${MANAGER_SHA256%% *}"
  SERVER_BUNDLE_SHA256="$(/usr/bin/shasum -a 256 "$SERVER_APP/Contents/MacOS/myterm-server")"
  SERVER_BUNDLE_SHA256="${SERVER_BUNDLE_SHA256%% *}"
  printf '{"schema":1,"version":"%s","build":"%s","channel":"%s","serverSHA256":"%s","managerSHA256":"%s","serverBundleSHA256":"%s"}\n' \
    "$VERSION" "$BUILD_NUMBER" "$RELEASE_CHANNEL" "$SERVER_SHA256" "$MANAGER_SHA256" "$SERVER_BUNDLE_SHA256" > "$APP_RESOURCES/MyTermServerManifest.json"
fi
codesign "${CODESIGN_ARGS[@]}" "$APP_BUNDLE"

# Every packaged release, beta included, is built here.
if [[ "$BUILD_CONFIGURATION" == "release" ]]; then
  bash "$ROOT_DIR/script/check_no_test_hooks.sh" "$APP_BUNDLE"
fi

if [[ "$RUST_RELEASE_REHEARSAL" == "1" || "$SHIP_RUST_WORKSPACES" == "1" ]]; then
  bash "$ROOT_DIR/script/verify_rust_workspace_bundle.sh" "$APP_BUNDLE" "$BUNDLE_ID"
fi

open_app() {
  local open_args=(-n)
  if [[ -n "${MYTERM_APPLICATION_SUPPORT_DIRECTORY:-}" ]]; then
    open_args+=(--env "MYTERM_APPLICATION_SUPPORT_DIRECTORY=$MYTERM_APPLICATION_SUPPORT_DIRECTORY")
  fi
  if [[ -n "${MYTERM_USER_DEFAULTS_SUITE:-}" ]]; then
    open_args+=(--env "MYTERM_USER_DEFAULTS_SUITE=$MYTERM_USER_DEFAULTS_SUITE")
  fi
  /usr/bin/open "${open_args[@]}" "$APP_BUNDLE"
}

case "$MODE" in
  --bundle)
    ;;
  run)
    open_app
    ;;
  --debug)
    lldb -- "$APP_BINARY"
    ;;
  --logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --verify)
    open_app
    sleep 1
    pgrep -x "$APP_NAME" >/dev/null
    ;;
esac
