#!/usr/bin/env bash
# Commit one local file into the docs repo through the GitHub API.
# No clone, nothing written on this machine.
#
#   ./push-doc.sh 25-plans.md guide/25-plans.md
#   ./push-doc.sh 25-plans.md guide/25-plans.md "docs: plan table markers"
#
# The token is read key by key with no echo, exactly like set-docs-token.sh.
# Inside the orchestrator container it is taken from the mounted secret
# instead, so it never has to be retyped:
#
#   docker exec $(docker ps -qf name=orchestrator_orchestrator) \
#     sh -c 'cat /run/secrets/docs_github_token'   # if you prefer to paste it

set -euo pipefail

LOCAL="${1:?usage: push-doc.sh <local file> <path in repo> [message]}"
REMOTE="${2:?usage: push-doc.sh <local file> <path in repo> [message]}"
MESSAGE="${3:-docs: update ${REMOTE##*/}}"
REPO="${REPO:-liorg/scenariobot-docs}"
BRANCH="${BRANCH:-main}"

[ -f "$LOCAL" ] || { echo "✗ no such file: $LOCAL" >&2; exit 1; }

TOKEN="${DOCS_TOKEN:-}"
cleanup() { TOKEN=""; unset TOKEN; stty echo 2>/dev/null || true; }
trap cleanup EXIT INT TERM

if [ -z "$TOKEN" ]; then
  printf 'GitHub token (not shown):\n> ' >&2
  while IFS= read -rsn1 k; do
    case "$k" in
      '') break ;;
      $'\177'|$'\b') [ -n "$TOKEN" ] && { TOKEN="${TOKEN%?}"; printf '\b \b' >&2; } ;;
      $'\e') ;;
      *) TOKEN="$TOKEN$k"; printf '.' >&2 ;;
    esac
  done
  printf '\n' >&2
  TOKEN="$(printf '%s' "$TOKEN" | tr -d '[:space:]')"
fi
[ -n "$TOKEN" ] || { echo "✗ no token" >&2; exit 1; }

gh() {  # gh <method> <url-path> [body-file]
  local m="$1" p="$2" f="${3:-}"
  set -- -sS --max-time 30 -X "$m" \
      -H "Authorization: Bearer $TOKEN" \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      -H 'User-Agent: push-doc' \
      -w '\n%{http_code}'
  [ -n "$f" ] && set -- "$@" -H 'Content-Type: application/json' --data-binary "@$f"
  curl "$@" "https://api.github.com/$p"
}

# ── current sha, if the file is already there ───────────────────────────────
res="$(gh GET "repos/$REPO/contents/$REMOTE?ref=$BRANCH")"
code="${res##*$'\n'}"
case "$code" in
  200) SHA="$(printf '%s' "${res%$'\n'*}" | tr ',' '\n' | sed -n 's/.*"sha":[[:space:]]*"\([0-9a-f]\{7,\}\)".*/\1/p' | head -1)"
       printf '· replacing %s (sha %.7s)\n' "$REMOTE" "$SHA" >&2 ;;
  404) SHA=""; printf '· creating %s\n' "$REMOTE" >&2 ;;
  401) echo "✗ 401 — token wrong or expired" >&2; exit 1 ;;
  403) echo "✗ 403 — no write access, or an org token awaiting approval" >&2; exit 1 ;;
  *)   echo "✗ unexpected $code reading the file" >&2; exit 1 ;;
esac

# ── commit ─────────────────────────────────────────────────────────────────
# base64 is quote-free and the message is ours, so the JSON needs no escaping.
body="$(mktemp)"; trap 'rm -f "$body"; cleanup' EXIT
{
  printf '{"message":"%s","branch":"%s","content":"%s"' \
         "$MESSAGE" "$BRANCH" "$(base64 -w0 < "$LOCAL")"
  [ -n "$SHA" ] && printf ',"sha":"%s"' "$SHA"
  printf ',"committer":{"name":"grossman.bot docs bot","email":"contact@grossman.bot"}}'
} > "$body"

res="$(gh PUT "repos/$REPO/contents/$REMOTE" "$body")"
code="${res##*$'\n'}"
case "$code" in
  200|201)
    printf '✓ committed %s to %s@%s\n' "$REMOTE" "$REPO" "$BRANCH" >&2
    printf '%s' "${res%$'\n'*}" | tr ',' '\n' \
      | sed -n 's/.*"html_url":[[:space:]]*"\(.*\)".*/  \1/p' | head -1 >&2 ;;
  409) echo "✗ 409 — the file changed since the read. Run it again." >&2; exit 1 ;;
  422) echo "✗ 422 — GitHub rejected the commit (bad sha or empty content)." >&2; exit 1 ;;
  *)   echo "✗ unexpected $code committing" >&2
       printf '%s\n' "${res%$'\n'*}" | head -c 300 >&2; exit 1 ;;
esac
