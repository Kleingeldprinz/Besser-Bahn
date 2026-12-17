#!/bin/bash
# Update from upstream, test, build the iOS app and upload it to App Store
# Connect. Usage: see --help. Notes: BUILDING.md, section "iOS".
set -euo pipefail

BRANCH="feat/ios-design"
UPSTREAM_BUNDLE_ID="dev.chuk.betterbahn"
BUNDLE_ID="${IOS_BUNDLE_ID:-cc.kolberg.besserbahn}"
TEAM_ID="${IOS_TEAM_ID:-MZ78Z8F5ZH}"
FLUTTER_DIR="${FLUTTER_DIR:-$HOME/development/flutter}"
# Last used build number, stored in this clone's git config.
COUNTER_KEY="besserbahn.iosbuildnumber"

usage() {
  cat <<'USAGE'
ios-release.sh [Optionen]

Holt Updates vom Original, testet, baut die IPA und lädt sie nach
Rückfrage zu App Store Connect hoch.

  --no-update        kein Merge von upstream/main
  --no-upload        nur bauen, nicht hochladen
  --skip-tests       flutter analyze/test überspringen
  --build-number N   Build-Nummer selbst setzen (sonst letzte + 1)
  -h, --help         diese Hilfe
USAGE
}

step() { printf '\n==> %s\n' "$*"; }
die() { printf '\nAbbruch: %s\n' "$*" >&2; exit 1; }

plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

# Highest number known from the counter, the last archive and pubspec.yaml.
last_build_number() {
  local max=0 n
  for n in "$(git config --get "$COUNTER_KEY" || true)" \
           "$(plist_value "$ARCHIVE/Info.plist" ApplicationProperties:CFBundleVersion)" \
           "$(sed -n 's/^version:.*+\([0-9][0-9]*\).*/\1/p' pubspec.yaml)"; do
    if [[ "$n" =~ ^[0-9]+$ ]] && (( n > max )); then max=$n; fi
  done
  echo "$max"
}

TMP=""
PATCHED=0
# The tree was clean at the start, so this only drops what the build changed.
cleanup() {
  if (( PATCHED )); then
    git restore ios/Runner.xcodeproj macos
    git clean -fdq macos
  fi
  if [[ -n "$TMP" ]]; then rm -rf "$TMP"; fi
}

run_tests() {
  flutter analyze --no-pub
  if flutter test --no-pub 2>&1 | tee "$TMP/test.log"; then return; fi
  # Known runner flake on parallel runs, see CLAUDE.md.
  grep -q "Unable to connect to flutter_tester" "$TMP/test.log" || die "Tests fehlgeschlagen."
  step "Test-Runner-Aussetzer, zweiter Lauf ohne Parallelität"
  flutter test --no-pub --concurrency=1 || die "Tests fehlgeschlagen."
}

# A function, so that a merge that changes this file cannot disturb the run.
main() {
  local update=1 upload=1 tests=1 build=""
  while (( $# )); do
    case "$1" in
      --no-update) update=0 ;;
      --no-upload) upload=0 ;;
      --skip-tests) tests=0 ;;
      --build-number) build="${2:-}"; [[ "$build" =~ ^[1-9][0-9]*$ ]] || die "--build-number braucht eine Zahl."; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unbekannte Option: $1" ;;
    esac
    shift
  done

  cd "$(dirname "${BASH_SOURCE[0]}")/.."
  ARCHIVE="$PWD/build/ios/archive/Runner.xcarchive"
  export PATH="$FLUTTER_DIR/bin:$PATH" LANG=en_US.UTF-8
  TMP="$(mktemp -d)"
  trap cleanup EXIT

  step "Voraussetzungen prüfen"
  command -v flutter >/dev/null || die "Flutter nicht gefunden. Pfad mit FLUTTER_DIR=… setzen."
  command -v pod >/dev/null || die "CocoaPods (pod) nicht gefunden."
  [[ "$(git branch --show-current)" == "$BRANCH" ]] || die "Bitte zuerst: git switch $BRANCH"
  [[ -z "$(git status --porcelain)" ]] || { git status --short; die "Es gibt nicht committete Änderungen."; }

  if (( update )); then
    step "Updates vom Original holen"
    git fetch upstream
    if ! git merge --no-edit upstream/main; then
      local conflicts
      conflicts="$(git diff --name-only --diff-filter=U)"
      git merge --abort || true
      die "Merge fehlgeschlagen und zurückgenommen. Konflikte in:
$conflicts
Von Hand lösen mit: git merge upstream/main"
    fi
  fi

  # After the merge: upstream may have raised the pin.
  local want have
  want="$(sed -n 's/^  flutter: *\([0-9][0-9.]*\).*/\1/p' pubspec.yaml)"
  have="$(flutter --version --machine | sed -n 's/.*"frameworkVersion": *"\([^"]*\)".*/\1/p')"
  [[ -n "$want" && "$want" == "$have" ]] || die "pubspec.yaml verlangt Flutter $want, installiert ist $have.
Umstellen mit: git -C \"$FLUTTER_DIR\" fetch --tags && git -C \"$FLUTTER_DIR\" checkout $want"

  local last
  last="$(last_build_number)"
  build="${build:-$((last + 1))}"

  step "Pakete laden"
  flutter pub get --enforce-lockfile
  if (( tests )); then step "Analyse und Tests"; run_tests; fi

  step "Build $build für $BUNDLE_ID bauen"
  PATCHED=1
  sed -i '' "s/PRODUCT_BUNDLE_IDENTIFIER = ${UPSTREAM_BUNDLE_ID//./\\.}/PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID/" \
    ios/Runner.xcodeproj/project.pbxproj
  rm -rf "$ARCHIVE"
  FLUTTER_XCODE_DEVELOPMENT_TEAM="$TEAM_ID" \
    flutter build ipa --release --build-number "$build" --export-method app-store || die "Build fehlgeschlagen, siehe Ausgabe oben."

  # flutter can exit 0 although only the IPA export failed; check the archive.
  local info="$ARCHIVE/Info.plist" version
  [[ "$(plist_value "$info" ApplicationProperties:CFBundleIdentifier)" == "$BUNDLE_ID" ]] || die "Falsche Bundle-ID im Archiv."
  [[ "$(plist_value "$info" ApplicationProperties:CFBundleVersion)" == "$build" ]] || die "Falsche Build-Nummer im Archiv."
  version="$(plist_value "$info" ApplicationProperties:CFBundleShortVersionString)"
  if (( build > last )); then git config "$COUNTER_KEY" "$build"; fi
  step "Fertig gebaut: $version ($build)"

  if (( upload )); then
    local answer=""
    read -r -p "$version ($build) jetzt zu App Store Connect hochladen? [j/N] " answer || true
    if [[ "$answer" == [jJyY]* ]]; then
      cat > "$TMP/upload.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST
      xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$TMP/upload.plist" \
        -exportPath "$TMP/upload" -allowProvisioningUpdates || die "Upload fehlgeschlagen. Das Archiv bleibt liegen:
open \"$ARCHIVE\""
      step "Hochgeladen. Nach der Verarbeitung erscheint der Build in TestFlight."
    else
      echo "Nicht hochgeladen. Später über Xcode: open \"$ARCHIVE\""
    fi
  fi

  cleanup; PATCHED=0; TMP=""
  if [[ -n "$(git status --porcelain)" ]]; then
    step "Der Build hat Dateien geändert (z. B. Podfile.lock). Bitte prüfen und committen:"
    git status --short
  fi
  if [[ -n "$(git log --oneline '@{upstream}..HEAD' 2>/dev/null)" ]]; then
    step "Noch nicht gepushte Commits. Sichern mit: git push"
  fi
}

main "$@"; exit
