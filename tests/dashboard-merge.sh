#!/bin/bash
# DASHBOARD_MODE=merge: several configs feeding one mirror share one dashboard.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

base="$(mktemp -d)"
trap 'rm -rf "$base"' EXIT
# Git Bash: use the native path form so every URL git rewrites or reports matches.
if native="$(cd "$base" && pwd -W 2>/dev/null)" && [[ -n "$native" ]]; then base="$native"; fi
mkdir -p "$base/home" "$base/bin" "$base/github-alias"
# PATH entries must stay POSIX: a "C:/..." entry splits at the colon.
pbin="$(cygpath -u "$base/bin" 2>/dev/null || printf "%s" "$base/bin")"

# gh stub: the visibility query is answered from a state file.
cat > "$base/bin/gh" <<EOF
#!/bin/bash
case "\${1:-}" in
  auth) [[ "\${2:-}" != token ]] || echo fixture-token; exit 0 ;;
  repo) cat "$base/vis.state" 2>/dev/null; exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$base/bin/gh"
echo PRIVATE > "$base/vis.state"

# Real-looking remotes (a GitHub mirror, SSH-style work remotes), with the
# transport rewritten to local fixtures. GIT_CONFIG_GLOBAL rather than HOME:
# Git for Windows ignores HOME for global config.
cat > "$base/home/.gitconfig" <<EOF
[user]
	name = T
	email = t@t.com
[init]
	defaultBranch = main
[url "$base/github-alias/"]
	insteadOf = https://github.com/fixture/
[url "$base/remote-a/"]
	insteadOf = git@work-a.test:org/
[url "$base/remote-b/"]
	insteadOf = git@work-b.test:org/
EOF
export GIT_CONFIG_GLOBAL="$base/home/.gitconfig"

new_mirror() { # name
  git init --bare --quiet "$base/github-alias/$1.git"
  git -C "$base/github-alias/$1.git" symbolic-ref HEAD refs/heads/main
  git init --quiet "$base/$1"
  git -C "$base/$1" remote add origin "https://github.com/fixture/$1.git"
}

work_commit() { # name email date message
  GIT_AUTHOR_NAME=W GIT_AUTHOR_EMAIL="$2" GIT_COMMITTER_NAME=W GIT_COMMITTER_EMAIL="$2" \
  GIT_AUTHOR_DATE="$3" GIT_COMMITTER_DATE="$3" \
    git -C "$base/work-$1/repo-$1" commit --allow-empty -qm "$4"
  git -C "$base/work-$1/repo-$1" push -q origin HEAD:main
}

new_work() { # name email date -> $base/work-<name>/repo-<name>, org remote git@work-<name>.test:org/
  mkdir -p "$base/work-$1" "$base/remote-$1"
  git init --bare --quiet "$base/remote-$1/repo-$1.git"
  git -C "$base/remote-$1/repo-$1.git" symbolic-ref HEAD refs/heads/main
  git init --quiet "$base/work-$1/repo-$1"
  git -C "$base/work-$1/repo-$1" remote add origin "git@work-$1.test:org/repo-$1.git"
  work_commit "$1" "$2" "$3" "work $1"
}

write_cfg() { # file name email mirror [extra line]
  cat > "$1" <<EOF
WORK_DIR="$base/work-$2"
EMAILS="$3"
REMOTE_PREFIX="$base/remote-$2/"
MIRROR_DIR="$base/$4"
MIRROR_EMAIL="personal@test.com"
ACTIVITY_TYPES="commits"
CACHE_DIR="$base/cache-$2"
LOG_DIR="$base/logs-$2"
${5:-}
EOF
}

run() { # config [args...]
  local cfg="$1"; shift
  # sync.sh resolves the config path as POSIX (a "C:/..." path reads as relative).
  cfg="$(cygpath -u "$cfg" 2>/dev/null || printf "%s" "$cfg")"
  CONTRIB_MIRROR_CONFIG="$cfg" HOME="$base/home" PATH="$pbin:$PATH" FORCE=1 \
    bash "$ROOT/sync.sh" "$@" </dev/null
}
readme() { git -C "$base/$1" show HEAD:README.md; }
status_commits() { git -C "$base/$1" log --format=%an | grep -c '^greens-status$' || true; }

new_mirror mirror
new_work a a@corp.test "2026-04-05 12:00:00 +0530"
new_work b b@corp.test "2026-04-06 12:00:00 +0530"
write_cfg "$base/cfg-a" a a@corp.test mirror 'DASHBOARD_MODE="merge"'
write_cfg "$base/cfg-b" b b@corp.test mirror 'DASHBOARD_MODE="merge"'

# 1. First merge-mode config: dashboard has its repo.
run "$base/cfg-a" >/dev/null
readme mirror | grep -q 'repo-a' || fail "repo-a missing after the first config"
if readme mirror | grep -q 'repo-b'; then fail "repo-b present before its config ran"; fi
pass "first config writes its own repos"

# 2. Second config adds its repos instead of replacing the first's.
run "$base/cfg-b" >/dev/null
readme mirror | grep -q 'repo-a' || fail "repo-a dropped by the second config"
readme mirror | grep -q 'repo-b' || fail "repo-b missing"
readme mirror | grep -q 'Total Commits | \*\*2\*\*' || fail "merged total is not 2"
readme mirror | grep -q 'cfg-a, cfg-b' || fail "sources not listed"
pass "second config extends the dashboard"

# 3. Re-running changes nothing: no new status commit, clean tree, both repos kept.
before="$(status_commits mirror)"
run "$base/cfg-a" >/dev/null
[[ "$(status_commits mirror)" == "$before" ]] || fail "idle run created a status commit"
[[ -z "$(git -C "$base/mirror" status --porcelain)" ]] || fail "idle run left the mirror dirty"
readme mirror | grep -q 'repo-b' || fail "idle run lost repo-b"
pass "idle rerun is a no-op and keeps both configs"

# 4. The store lives in .git: never committed, never pushed.
[[ "$(git -C "$base/mirror" ls-files)" == README.md ]] || fail "unexpected tracked files: $(git -C "$base/mirror" ls-files)"
[[ "$(git -C "$base/github-alias/mirror.git" ls-tree -r --name-only main)" == README.md ]] || fail "unexpected files pushed"
[[ -f "$base/mirror/.git/greens-dashboard/cfg-a.tsv" ]] || fail "store file missing"
pass "store stays inside .git"

# 5. --dashboard-clear forgets the stores; the next run rebuilds from its own repos.
run "$base/cfg-a" --dashboard-clear --yes | grep -q 'cleared' || fail "clear did not report success"
[[ ! -d "$base/mirror/.git/greens-dashboard" ]] || fail "clear left the store"
work_commit a a@corp.test "2026-04-07 12:00:00 +0530" "more work a"
run "$base/cfg-a" >/dev/null
readme mirror | grep -q 'repo-a' || fail "repo-a missing after clear"
if readme mirror | grep -q 'repo-b'; then fail "repo-b survived the clear"; fi
pass "--dashboard-clear empties the merged data"

# 6. Replace mode (the default) is unchanged: own repos only, no store.
new_mirror mirror3
write_cfg "$base/cfg-c" b b@corp.test mirror3
run "$base/cfg-c" >/dev/null
readme mirror3 | grep -q 'Total Commits' || fail "replace-mode dashboard format changed"
[[ ! -d "$base/mirror3/.git/greens-dashboard" ]] || fail "replace mode created a store"
pass "replace mode is untouched"

# 7. Merge mode on a mirror that is not verified private writes nothing.
echo PUBLIC > "$base/vis.state"
new_mirror mirror2
write_cfg "$base/cfg-d" b b@corp.test mirror2 'DASHBOARD_MODE="merge"'
run "$base/cfg-d" >/dev/null
[[ ! -f "$base/mirror2/README.md" ]] || fail "dashboard written on a public mirror"
[[ ! -d "$base/mirror2/.git/greens-dashboard" ]] || fail "store created on a public mirror"
pass "public mirror: no dashboard, no store"
echo PRIVATE > "$base/vis.state"

# 8. A bad mode is refused.
write_cfg "$base/cfg-e" a a@corp.test mirror 'DASHBOARD_MODE="sideways"'
rc=0; run "$base/cfg-e" >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "bad DASHBOARD_MODE exited $rc, expected 2"
pass "invalid DASHBOARD_MODE exits 2"

# 9. The same repo seen by two configs counts once (second slot, same commits).
run "$base/cfg-b" >/dev/null
write_cfg "$base/cfg-a2" a a@corp.test mirror 'DASHBOARD_MODE="merge"
DASHBOARD_SOURCE="second-slot"'
run "$base/cfg-a2" >/dev/null
readme mirror | grep -q 'Total Commits | \*\*3\*\*' || fail "shared commits were double counted: $(readme mirror | grep 'Total Commits')"
readme mirror | grep -q 'second-slot' || fail "explicit DASHBOARD_SOURCE not used"
pass "shared commits dedupe across slots; DASHBOARD_SOURCE names the slot"

# 10. LOCAL_ONLY merges too, and never touches the (now unreachable) remote.
mv "$base/remote-b" "$base/remote-b.off"
write_cfg "$base/cfg-l" b b@corp.test mirror 'LOCAL_ONLY=1
DASHBOARD_MODE="merge"
DASHBOARD_SOURCE="local-slot"'
run "$base/cfg-l" >/dev/null
mv "$base/remote-b.off" "$base/remote-b"
readme mirror | grep -q 'local-slot' || fail "local-only run did not join the dashboard"
readme mirror | grep -q 'repo-a' || fail "local-only run dropped repo-a"
[[ -z "$(git -C "$base/mirror" status --porcelain)" ]] || fail "local-only run left the mirror dirty"
pass "LOCAL_ONLY joins the merged dashboard without fetching"

echo "All dashboard-merge tests passed."
