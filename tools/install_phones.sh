#!/usr/bin/env bash
# Build Tick once and install it on every connected family iPhone.
#   tools/install_phones.sh            build the release once, install on each connected phone
#   DRY_RUN=1 tools/install_phones.sh  check the signing team and list the phones, without building or installing
# Never prints a secret: .env values only reach flutter as --dart-define, and build output is scrubbed of them.
# The signing team line is put into project.pbxproj for the build only; the file is restored afterwards so git stays clean.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/app"
PBX="$APP/ios/Runner.xcodeproj/project.pbxproj"
TEAM="3WZUXTYNHQ"
API_BASE_URL="https://tick-api-production.up.railway.app"
PHONES=("00008150-001C1DCE1102401C:Prithvi" "00008140-000C3CDA0C42801C:Sanjana" "00008120-000A03141409A01E:Roshini")
DRY_RUN="${DRY_RUN:-0}"

say() { printf '%s\n' "$*"; }
die() { say "Stopped: $*"; exit 1; }

# --- secrets -------------------------------------------------------------------------------------------------------------
[ -f "$ROOT/.env" ] || die "no .env in $ROOT"
set -a; # shellcheck disable=SC1091
source "$ROOT/.env" >/dev/null 2>&1; set +a
[ -n "${SUPABASE_URL:-}" ] || die "SUPABASE_URL is missing from .env"
[ -n "${SUPABASE_PUBLISHABLE_KEY:-}" ] || die "SUPABASE_PUBLISHABLE_KEY is missing from .env"
# Replace any secret value that shows up in tool output with ***.
scrub() { python3 -c 'import os,sys
vals=[v for v in (os.environ.get("SUPABASE_URL",""),os.environ.get("SUPABASE_PUBLISHABLE_KEY","")) if len(v)>6]
for line in sys.stdin:
    for v in vals: line=line.replace(v,"***")
    sys.stdout.write(line); sys.stdout.flush()'; }

# --- signing team ----------------------------------------------------------------------------------------------------------
restore_pbx() { git -C "$ROOT" checkout -- "$PBX" 2>/dev/null && say "Restored project.pbxproj (git is clean again)."; }
team_count() { grep -c "DEVELOPMENT_TEAM = $TEAM;" "$PBX" || true; }
add_team() {
  # once after each of the app's three PRODUCT_BUNDLE_IDENTIFIER lines (Debug, Release, Profile), same indentation; never the test target
  python3 - "$PBX" "$TEAM" <<'PY'
import re, sys
p, team = sys.argv[1], sys.argv[2]
s = open(p).read()
out, n = [], 0
for line in s.splitlines(keepends=True):
    out.append(line)
    m = re.match(r"^(\s*)PRODUCT_BUNDLE_IDENTIFIER = com\.prithvi\.tick;\s*$", line)
    if m:
        out.append(f"{m.group(1)}DEVELOPMENT_TEAM = {team};\n"); n += 1
open(p, "w").write("".join(out))
print(n)
PY
}
trap restore_pbx EXIT
if [ "$(team_count)" != "3" ]; then
  say "Signing team: found $(team_count) DEVELOPMENT_TEAM lines, resetting project.pbxproj and adding 3."
  git -C "$ROOT" checkout -- "$PBX" || die "couldn't reset project.pbxproj"
  added=$(add_team)
  [ "$added" = "3" ] && [ "$(team_count)" = "3" ] || die "expected 3 PRODUCT_BUNDLE_IDENTIFIER lines for com.prithvi.tick, found $added"
fi
say "Signing team: 3 lines, OK."

# --- phones --------------------------------------------------------------------------------------------------------------
export PATH="$PATH:$HOME/development/flutter/bin:/opt/tools/flutter/bin"
command -v flutter >/dev/null || die "flutter not found"
connected=$(flutter devices --machine 2>/dev/null | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
print(" ".join(x["id"] for x in d if str(x.get("targetPlatform","")).startswith("ios") and not x.get("emulator")))')
targets=()
for entry in "${PHONES[@]}"; do
  id="${entry%%:*}"; who="${entry##*:}"
  if [[ " $connected " == *" $id "* ]]; then targets+=("$entry"); else say "Skipping $who's iPhone ($id): not connected. Plug it in or join the same Wi-Fi with it unlocked."; fi
done
[ ${#targets[@]} -gt 0 ] || die "no family iPhone is connected"
if [ "$DRY_RUN" = "1" ]; then
  for entry in "${targets[@]}"; do say "Would install on ${entry##*:}'s iPhone (${entry%%:*})."; done
  exit 0
fi

# --- build once ----------------------------------------------------------------------------------------------------------
cd "$APP" || die "no app folder"
xattr -cr "$ROOT" 2>/dev/null || true
flutter pub get 2>&1 | scrub | tail -1
say "Building the release once…"
flutter build ios --release \
  --dart-define=SUPABASE_URL="$SUPABASE_URL" --dart-define=SUPABASE_PUBLISHABLE_KEY="$SUPABASE_PUBLISHABLE_KEY" --dart-define=API_BASE_URL="$API_BASE_URL" \
  2>&1 | scrub | grep -E "Built|error|Error|Failed|signing|Signing" | tail -8
[ -d "$APP/build/ios/iphoneos/Runner.app" ] || die "the build didn't produce Runner.app (see the lines above)"

# --- install on each -----------------------------------------------------------------------------------------------------
expires=$(date -v+7d "+%a %b %-d" 2>/dev/null || date -d "+7 days" "+%a %b %-d")
installed=(); failed=()
for entry in "${targets[@]}"; do
  id="${entry%%:*}"; who="${entry##*:}"
  say "Installing on $who's iPhone…"
  # devicectl installs the already-built app (works over cable or Wi-Fi). If it refuses, fall back to flutter run, which
  # rebuilds for that phone and refreshes its signing profile, then exits without staying attached.
  if out=$(xcrun devicectl device install app --device "$id" "$APP/build/ios/iphoneos/Runner.app" 2>&1); then
    installed+=("$who")
  else
    say "$out" | scrub | grep -vE '^\s*$' | tail -6
    say "  devicectl refused; trying flutter run for $who's iPhone…"
    fout=$(flutter run --release --no-resident -d "$id" \
        --dart-define=SUPABASE_URL="$SUPABASE_URL" --dart-define=SUPABASE_PUBLISHABLE_KEY="$SUPABASE_PUBLISHABLE_KEY" --dart-define=API_BASE_URL="$API_BASE_URL" 2>&1)
    rc=$?
    say "$fout" | scrub | grep -E "Installing|Error|error|Failed|failed|Could not" | tail -6 || true
    if [ $rc -eq 0 ]; then installed+=("$who"); else failed+=("$who"); fi
  fi
done

say ""
for who in "${installed[@]:-}"; do [ -n "$who" ] && say "Installed on $who's iPhone. Expires $expires (free Apple team: reinstall within 7 days)."; done
for who in "${failed[@]:-}"; do [ -n "$who" ] && say "Didn't install on $who's iPhone. Check it's unlocked and trusts this Mac (Settings > General > VPN & Device Management for the developer profile), then run this again."; done
[ ${#failed[@]} -eq 0 ]
