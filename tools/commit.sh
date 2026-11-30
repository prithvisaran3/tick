#!/usr/bin/env bash
# Usage: tools/commit.sh "message"  -> secret-scan staged diff, commit, push.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# Never the signing team (project.pbxproj carries my DEVELOPMENT_TEAM lines locally) or my own untracked run script.
git add -A -- . ':!app/ios/Runner.xcodeproj/project.pbxproj' ':!tools/ios_run.sh'
if git diff --cached --name-only | grep -qE '(^|/)project\.pbxproj$|^tools/ios_run\.sh$'; then echo "refusing: a signing file is staged" >&2; exit 1; fi
python3 tools/secret_scan.py
git commit -q -m "$1

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
BR=$(git rev-parse --abbrev-ref HEAD)
for d in 0 2 4 8 16; do sleep $d; git push -u origin "$BR" && exit 0; done
echo "push failed" >&2; exit 1
