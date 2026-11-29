#!/usr/bin/env bash
# Put the GitHub docs token into Swarm, typed by hand and never echoed.
#
#   sudo ./set-docs-token.sh                      # prompt, verify, install, restart
#   sudo ./set-docs-token.sh --service other_app  # a different service name
#   sudo ./set-docs-token.sh --check              # only verify the token, change nothing
#
# The token is read key by key with no echo, kept in one shell variable, and
# passed to `docker secret create` on stdin. It is never written to a file,
# never an argument to any command (so it cannot show up in `ps`), and never
# in your shell history.
#
# Docker secrets are immutable, so rotating means a NEW secret. This script
# creates docs_github_token_v<n+1> and mounts it at the fixed target
# docs_github_token, which is the path Program.cs reads. The old version is
# detached from the service and left in place; remove it once the new one works.

set -euo pipefail

# Swarm prefixes the service with the stack name, so find it rather than
# guess it: the stack calls the service "orchestrator".
SERVICE="${SERVICE:-}"
TARGET="docs_github_token"          # /run/secrets/<TARGET> — must match Program.cs
REPO="${REPO:-liorg/scenariobot-docs}"
PATH_IN_REPO="${PATH_IN_REPO:-guide/25-plans.md}"
BRANCH="${BRANCH:-main}"
CHECK_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --service) SERVICE="$2"; shift 2 ;;
    --repo)    REPO="$2";    shift 2 ;;
    --branch)  BRANCH="$2";  shift 2 ;;
    --check)   CHECK_ONLY=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

TOKEN=""
cleanup() { TOKEN=""; unset TOKEN; stty echo 2>/dev/null || true; }
trap cleanup EXIT INT TERM

# ── read the token, one key at a time, echoing a dot ─────────────────────────
read_token() {
  local key
  printf 'GitHub token (not shown, Enter to finish, Ctrl-C to abort):\n> ' >&2
  while IFS= read -rsn1 key; do
    case "$key" in
      '') break ;;                                  # Enter
      $'\177'|$'\b')                                # Backspace
        if [ -n "$TOKEN" ]; then
          TOKEN="${TOKEN%?}"
          printf '\b \b' >&2
        fi
        ;;
      $'\e') ;;                                     # swallow escape sequences
      *) TOKEN="$TOKEN$key"; printf '.' >&2 ;;
    esac
  done
  printf '\n' >&2
  # a paste can carry spaces or a newline; GitHub tokens contain neither
  TOKEN="$(printf '%s' "$TOKEN" | tr -d '[:space:]')"
}

# ── checks ───────────────────────────────────────────────────────────────────
die() { printf '✗ %s\n' "$1" >&2; exit 1; }

check_shape() {
  [ -n "$TOKEN" ] || die "nothing entered."
  case "$TOKEN" in
    github_pat_*) : ;;                              # fine-grained
    ghp_*) printf '! classic token — a fine-grained one scoped to %s is safer.\n' "$REPO" >&2 ;;
    *) die "that does not look like a GitHub token (expected github_pat_… or ghp_…).";;
  esac
  [ "${#TOKEN}" -ge 40 ] || die "too short (${#TOKEN} characters) — probably truncated."
}

# Reads: can it see the file at all? Writes: does it hold Contents: write?
check_github() {
  local body code perm
  body="$(curl -sS --max-time 20 -w '\n%{http_code}' \
            -H "Authorization: Bearer $TOKEN" \
            -H 'Accept: application/vnd.github+json' \
            -H 'X-GitHub-Api-Version: 2022-11-28' \
            -H 'User-Agent: set-docs-token' \
            "https://api.github.com/repos/$REPO/contents/$PATH_IN_REPO?ref=$BRANCH")" \
    || die "could not reach api.github.com."
  code="${body##*$'\n'}"

  case "$code" in
    200) printf '✓ %s is readable on %s\n' "$PATH_IN_REPO" "$BRANCH" >&2 ;;
    401) die "401 — the token is wrong or has expired." ;;
    403) die "403 — forbidden. An org token pending admin approval gives this." ;;
    404) die "404 — the token cannot see $REPO. Repository access is probably still \"Public repositories\" instead of that repo." ;;
    *)   die "unexpected $code from GitHub." ;;
  esac

  # Contents: write shows up as push=true on the repo itself
  perm="$(curl -sS --max-time 20 \
            -H "Authorization: Bearer $TOKEN" \
            -H 'Accept: application/vnd.github+json' \
            -H 'User-Agent: set-docs-token' \
            "https://api.github.com/repos/$REPO" \
          | tr -d ' \n' | grep -o '"push":[a-z]*' | head -1 | cut -d: -f2)" || true
  if [ "$perm" = "true" ]; then
    printf '✓ Contents: read & write\n' >&2
  else
    printf '! could not confirm write access — the commit may fail with 403.\n' >&2
    printf '  Check Permissions → Contents = Read and write on the token.\n' >&2
  fi
}

# ── install ──────────────────────────────────────────────────────────────────
next_secret_name() {
  local n=0 existing
  existing="$(docker secret ls --format '{{.Name}}' | grep -E "^${TARGET}(_v[0-9]+)?$" || true)"
  while read -r s; do
    [ -n "$s" ] || continue
    case "$s" in
      "${TARGET}") [ "$n" -lt 1 ] && n=1 ;;
      "${TARGET}_v"*) [ "${s##*_v}" -gt "$n" ] && n="${s##*_v}" ;;
    esac
  done <<< "$existing"
  printf '%s_v%s' "$TARGET" "$((n + 1))"
}

find_service() {
  local hits
  [ -n "$SERVICE" ] && return 0
  hits="$(docker service ls --format '{{.Name}}' | grep -E '(^|_)orchestrator$' || true)"
  case "$(printf '%s' "$hits" | grep -c .)" in
    0) die "no service matching *_orchestrator. Pass --service <name>." ;;
    1) SERVICE="$hits"; printf '· service: %s\n' "$SERVICE" >&2 ;;
    *) printf 'More than one matches:\n%s\n' "$hits" >&2
       die "pass --service <name>." ;;
  esac
}

install_secret() {
  local name old
  command -v docker >/dev/null || die "docker not found — run this on the Swarm manager."
  docker node ls >/dev/null 2>&1 || die "not a Swarm manager."
  find_service

  name="$(next_secret_name)"
  printf '%s' "$TOKEN" | docker secret create "$name" - >/dev/null \
    || die "could not create the secret $name."
  printf '✓ secret %s created\n' "$name" >&2

  old="$(docker service inspect "$SERVICE" \
           --format '{{range .Spec.TaskTemplate.ContainerSpec.Secrets}}{{.SecretName}} {{end}}' 2>/dev/null \
         | tr ' ' '\n' | grep -E "^${TARGET}(_v[0-9]+)?$" || true)"

  set -- --secret-add "source=$name,target=$TARGET"
  for o in $old; do set -- "$@" --secret-rm "$o"; done

  docker service update --quiet "$@" "$SERVICE" >/dev/null \
    || die "service update failed. The secret exists — attach it by hand."
  printf '✓ %s restarted with /run/secrets/%s\n' "$SERVICE" "$TARGET" >&2
  [ -n "$old" ] && printf '  previous: %s (still stored — remove once this works)\n' "$(echo $old)" >&2
  printf '\n! This was a `service update`. The next `./deploy.sh` reverts it:\n' >&2
  printf '  put  source: %s, target: %s  in docker-compose.yml, then ./deploy.sh\n' "$name" "$TARGET" >&2
  printf '\nVerify:  docker service logs %s --tail 50 | grep DOCS\n' "$SERVICE" >&2
  printf 'Expected after the next plan save:  [DOCS] guide/25-plans.md updated\n' >&2
  printf 'If it says "[DOCS] no token", the secret is not mounted.\n' >&2
}

# ── run ──────────────────────────────────────────────────────────────────────
read_token
check_shape
check_github
if [ "$CHECK_ONLY" = 1 ]; then
  printf '\n--check only — nothing was changed.\n' >&2
  exit 0
fi
install_secret
