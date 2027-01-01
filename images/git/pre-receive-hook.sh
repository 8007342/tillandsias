#!/bin/sh
# @trace spec:git-mirror-service, spec:cross-platform
# Pre-receive hook for git mirrors managed by Tillandsias.
# Installed into each mirror's hooks/pre-receive directory.
#
# Validates ledger YAML, then synchronously relays the proposed ref transaction
# upstream before accepting it locally. A client success therefore means the
# configured upstream has durably accepted the same atomic ref set.
#
# Branch policy (rung 2, order 500) is CONFIG-DRIVEN and convention-neutral:
# see the "config-supplied branch policy" section below. When that config is
# absent (e.g. a non-Tillandsias end-user mirror) this hook behaves exactly as
# before: no grammar warnings, no gate exemptions.
#
# Validator fallback order:
#   1. tillandsias-policy validate-yaml (if available)
#   2. ruby -ryaml (Alpine package)
#   3. reject ledger-YAML updates (if neither is available)
#
# Exit codes:
#   0 - push accepted (policy valid and upstream relay verified)
#   1 - push rejected (policy or upstream relay failed)

# --- Logging (shared with post-receive hook pattern) ---
LOG_CANDIDATES="/var/log/tillandsias/git-push.log $HOME/.cache/tillandsias/git-push.log /tmp/git-push.log"
LOG_FILE=""
for candidate in $LOG_CANDIDATES; do
    dir="$(dirname "$candidate")"
    if [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null; then
        if : > "$candidate" 2>/dev/null || [ -w "$candidate" ]; then
            LOG_FILE="$candidate"
            break
        fi
    fi
done

log_msg() {
    timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')"
    if [ -n "$LOG_FILE" ]; then
        echo "$timestamp [pre-receive] $1" >> "$LOG_FILE" 2>/dev/null
    fi
    echo "[pre-receive] $1" >&2
}

# --- Discover validator ---
VALIDATOR=""
if command -v tillandsias-policy >/dev/null 2>&1; then
    VALIDATOR="tillandsias-policy"
elif command -v ruby >/dev/null 2>&1; then
    VALIDATOR="ruby"
else
    VALIDATOR="none"
    log_msg "WARNING: no YAML validator found (tillandsias-policy or ruby)"
fi

RUBY_YAML_LOAD='YAML.safe_load_file(ARGV[0], permitted_classes: [Date, Time, Symbol], aliases: true)'

# --- Validate a single YAML file content ---
# Args: $1 = file path (for logging), $2 = temp file path with content
validate_yaml_file() {
    local label="$1"
    local tmpfile="$2"

    case "$VALIDATOR" in
        tillandsias-policy)
            if tillandsias-policy validate-yaml "$tmpfile" >/dev/null 2>&1; then
                return 0
            else
                log_msg "REJECT: $label failed YAML validation"
                tillandsias-policy validate-yaml "$tmpfile" 2>&1 | while IFS= read -r line; do
                    log_msg "  $line"
                done
                return 1
            fi
            ;;
        ruby)
            # 1863-mqiw: Psych 4 makes load_file a safe load that refuses Date, so
            # the plain `created: 2026-10-25` openspec writes rejected the push.
            # Permit what yq loads: dates, times, symbols and aliases.
            if ruby -rdate -ryaml -e "$RUBY_YAML_LOAD" "$tmpfile" 2>/dev/null; then
                return 0
            else
                log_msg "REJECT: $label failed YAML validation (ruby)"
                ruby -rdate -ryaml -e "$RUBY_YAML_LOAD" "$tmpfile" 2>&1 | while IFS= read -r line; do
                    log_msg "  $line"
                done
                return 1
            fi
            ;;
        none)
            log_msg "REJECT: $label cannot be validated because no YAML validator is installed"
            return 1
            ;;
    esac
}

# --- Check if a path is a YAML file we care about ---
is_ledger_yaml() {
    local path="$1"
    case "$path" in
        plan.yaml) return 0 ;;
        plan/*.yaml) return 0 ;;
        plan/**/*.yaml) return 0 ;;
        openspec/*.yaml) return 0 ;;
        openspec/**/*.yaml) return 0 ;;
    esac
    return 1
}

# --- Check if a path is in the frozen legacy archive (exempt from validation) ---
is_legacy_archive() {
    local path="$1"
    case "$path" in
        openspec/changes/archive/*) return 0 ;;
    esac
    return 1
}

# --- Config-supplied branch policy (rung 2, order 500) ---
# @trace spec:git-mirror-service
# Branch-name grammar and YAML-gate ref exemptions reach this hook ONLY via
# the environment, supplied by the service entrypoint (or a test fixture).
# Hook CODE stays convention-neutral (the order-462 leak class): no project
# branch names or namespace enums are hard-coded here. On a mirror where
# these variables are absent or empty — e.g. a non-Tillandsias end-user
# repo — the hook emits no grammar warnings and exempts no refs, which is
# byte-identical to its pre-rung-2 behavior.
#
#   TILLANDSIAS_BRANCH_CREATION_REGEX  ERE matched against the full refname
#                                      of NEW branch creations (zero oldsha,
#                                      refs/heads/* only). A non-matching
#                                      name WARNS and is ACCEPTED: rung 2 is
#                                      warn-only; rejection is a later rung.
#   TILLANDSIAS_BRANCH_GRAMMAR_HINT    Optional human-readable summary of the
#                                      expected namespaces, used in the
#                                      warning instead of the raw regex.
#   TILLANDSIAS_YAML_GATE_EXEMPT_REFS  Space-separated shell glob(s); a full
#                                      refname matching one skips the
#                                      ledger-YAML gate for that ref so a
#                                      blocked agent can land a half-edited
#                                      tree for triage. Content is
#                                      re-validated at graduation/merge.
warn_if_outside_branch_grammar() {
    local refname="$1"
    # A seed decides for itself (1443-uit6): its grammar includes work/ and
    # salvage/ refs, advised is silent, and enforced was applied pre-relay.
    if [ "${DISC_PRESENT:-0}" -eq 1 ]; then
        [ "$DISC_ENF_GRAMMAR" = warn ] || return 0
        discipline_ref_in_grammar "$refname" && return 0
        log_msg "WARNING: new branch '$refname' is outside this project's branch grammar"
        log_msg "WARNING: expected $DISC_INTEGRATION, work/<order>${TILLANDSIAS_RESCUE_REF_HINT:+ or $TILLANDSIAS_RESCUE_REF_HINT}; accepted (the grammar rule is warn)"
        return 0
    fi
    [ -n "${TILLANDSIAS_BRANCH_CREATION_REGEX:-}" ] || return 0
    case "$refname" in
        refs/heads/*) ;;
        *) return 0 ;;
    esac
    if printf '%s\n' "$refname" | grep -Eq -e "$TILLANDSIAS_BRANCH_CREATION_REGEX"; then
        return 0
    fi
    log_msg "WARNING: new branch '$refname' does not match the configured branch-creation grammar"
    if [ -n "${TILLANDSIAS_BRANCH_GRAMMAR_HINT:-}" ]; then
        log_msg "WARNING: expected namespaces: $TILLANDSIAS_BRANCH_GRAMMAR_HINT"
    else
        log_msg "WARNING: expected pattern: $TILLANDSIAS_BRANCH_CREATION_REGEX"
    fi
    log_msg "WARNING: push accepted anyway — the branch-name grammar is warn-only at this rung"
    return 0
}

# --- Seeded branch discipline (order 1443-uit6) ---
# @trace spec:git-mirror-service, spec:branch-discipline
# The project's .tillandsias/branch-discipline.yaml (1443-w79y) is read from
# the INTEGRATION branch's tree: the seed at the mirror's HEAD names the
# integration branch (integration.forge), and the seed on that branch is the
# one applied. No branch name is a constant here; they all come from the seed.
#
# Each rule applies at ITS OWN enforcement word:
#   advised   silent
#   warn      the push is accepted with a warning
#   enforced  the push is rejected BEFORE the relay, so nothing reaches upstream
#
# ABSOLUTE FLOOR (1363-xp2v, 2026-09-22): a project with NO seed is level 0,
# advised, and nothing is refused or warned about. A seed that is present but
# cannot be parsed (no ruby, or invalid YAML) is reported and applies NOTHING:
# discipline never blocks on a missing parser.
#
# The seed is parsed with ruby's YAML loader, never grepped (1459-mqvd class 5).
DISC_PRESENT=0
DISC_LEVEL=0
DISC_ENF_DEFAULT=advised
DISC_ENF_GRAMMAR=advised
DISC_DEFAULT=""
DISC_INTEGRATION=""
DISC_WORK_RE=""
DISC_MESSAGE=""
DISC_SEED_PATH=".tillandsias/branch-discipline.yaml"

discipline_parse() {   # <seed file>; prints key=value lines, rc 1 when unparseable
    # ORDER 1597-rrku: probe ruby by RUNNING it, never by `command -v`. In a
    # forge, `ruby` on PATH is the Homebrew lazy-install shim, which exits 127,
    # so a presence check passed, the parse below failed with its stderr
    # discarded, and the warning read "present but unreadable ()". AUTOINSTALL=0
    # keeps a shim from attempting a network install; a real ruby ignores it.
    TILLANDSIAS_BREW_AUTOINSTALL=0 ruby -e 'exit 0' >/dev/null 2>&1 || { echo "reason=no-ruby"; return 1; }
    ruby -ryaml -e '
        d = YAML.safe_load(File.read(ARGV[0])) rescue (puts "reason=invalid-yaml"; exit 1)
        (puts "reason=not-a-mapping"; exit 1) unless d.is_a?(Hash)
        e = d["enforcement"].is_a?(Hash) ? d["enforcement"] : {}
        i = d["integration"].is_a?(Hash) ? d["integration"] : {}
        m = d["messages"].is_a?(Hash) ? d["messages"] : {}
        one = lambda { |v| v.to_s.gsub(/[\r\n]+/, " ") }
        puts "level=#{one.(d["level"] || 0)}"
        puts "enf_default=#{one.(e["default_branch"] || "advised")}"
        puts "enf_grammar=#{one.(e["ref_grammar"] || "advised")}"
        puts "default=#{one.(d["default_branch"])}"
        puts "integration=#{one.(i["forge"] || i["linux"])}"
        puts "work_ref=#{one.(d["work_ref"])}"
        puts "message=#{one.(m["default_branch_denied"])}"
    ' "$1"
}

discipline_load_from() {   # <ref>; rc 0 when a seed was found at that ref
    local ref="$1" seed="$TMPDIR_WORK/discipline-seed.yaml" out k v
    git cat-file -e "$ref:$DISC_SEED_PATH" 2>/dev/null || return 1
    git show "$ref:$DISC_SEED_PATH" > "$seed" 2>/dev/null || return 1
    DISC_PRESENT=1
    if ! out="$(discipline_parse "$seed" 2>/dev/null)"; then
        log_msg "WARNING: $DISC_SEED_PATH at $ref is present but unreadable (${out#reason=}); no discipline rule is applied"
        DISC_PRESENT=2
        return 0
    fi
    while IFS='=' read -r k v; do
        case "$k" in
            level) DISC_LEVEL="$v" ;;
            enf_default) DISC_ENF_DEFAULT="$v" ;;
            enf_grammar) DISC_ENF_GRAMMAR="$v" ;;
            default) DISC_DEFAULT="$v" ;;
            integration) DISC_INTEGRATION="$v" ;;
            work_ref) DISC_WORK_RE="$v" ;;
            message) DISC_MESSAGE="$v" ;;
        esac
    done <<DISC_EOF
$out
DISC_EOF
    return 0
}

discipline_load() {
    # 1490-zw87: the configured seed refs first (the integration branch carries
    # the seed before the default branch does), then HEAD. The FIRST ref that
    # holds a seed wins; refs this mirror does not have are skipped.
    local r
    for r in ${TILLANDSIAS_DISCIPLINE_SEED_REFS:-} HEAD; do
        git rev-parse --verify --quiet "$r" >/dev/null 2>&1 || continue
        discipline_load_from "$r" && break
    done
    [ "$DISC_PRESENT" -eq 1 ] || return 0
    if [ -n "$DISC_INTEGRATION" ] && git rev-parse --verify --quiet "refs/heads/$DISC_INTEGRATION" >/dev/null; then
        discipline_load_from "refs/heads/$DISC_INTEGRATION" || true
    fi
}

discipline_message() {
    # 1788-qlwq: the default is assigned on its own line. Inside ${VAR:-word}
    # the first `}` (after {default) closed the expansion, so the unset-seed
    # message ended in a stray "for work}".
    local msg="$DISC_MESSAGE"
    [ -n "$msg" ] || msg='push to {default} denied: use {integration} for integration and {work_ref} for work'
    msg="$(printf '%s' "$msg" | sed -e "s|{default}|$DISC_DEFAULT|g" -e "s|{integration}|$DISC_INTEGRATION|g" -e "s|{work_ref}|work/<order>|g")"
    printf '%s' "$msg"
}

# rc 1 = refuse this update; warnings are printed and return 0.
discipline_check_update() {   # <oldsha> <refname> <newsha>
    local old="$1" ref="$2" new="${3:-}" tip
    [ "$DISC_PRESENT" -eq 1 ] || return 0
    if [ -n "$DISC_DEFAULT" ] && [ "$ref" = "refs/heads/$DISC_DEFAULT" ]; then
        case "$DISC_ENF_DEFAULT" in
            enforced)
                # 1788-qlwq: a forge has no pull-request path, so promotion
                # is the one admitted move: a fast-forward of the default
                # branch to exactly the integration branch's current tip.
                tip="$(git rev-parse --verify --quiet "refs/heads/$DISC_INTEGRATION" 2>/dev/null || true)"
                if [ -n "$DISC_INTEGRATION" ] && [ -n "$tip" ] && [ "$new" = "$tip" ] \
                   && { [ "$old" = "$ZERO_SHA" ] || git merge-base --is-ancestor "$old" "$new" 2>/dev/null; }; then
                    log_msg "ok:branch-discipline:default-branch:$DISC_DEFAULT:promoted-from:$DISC_INTEGRATION"
                    return 0
                fi
                log_msg "REJECT: $(discipline_message)"
                log_msg "blocked:branch-discipline:default-branch:$DISC_DEFAULT:level=$DISC_LEVEL"
                return 1 ;;
            warn) log_msg "WARNING: $(discipline_message) (warn only: accepted)" ;;
        esac
        return 0
    fi
    [ "$old" = "$ZERO_SHA" ] || return 0
    case "$ref" in refs/heads/*) ;; *) return 0 ;; esac
    discipline_ref_in_grammar "$ref" && return 0
    case "$DISC_ENF_GRAMMAR" in
        enforced)
            log_msg "REJECT: new branch '$ref' is outside this project's branch grammar"
            log_msg "REJECT: use $DISC_INTEGRATION, work/<order> ($DISC_WORK_RE)${TILLANDSIAS_RESCUE_REF_HINT:+ or $TILLANDSIAS_RESCUE_REF_HINT}"
            log_msg "blocked:branch-discipline:ref-grammar:${ref#refs/heads/}"
            return 1 ;;
    esac
    return 0
}

discipline_ref_in_grammar() {   # <refname>
    local b="${1#refs/heads/}"
    [ "$b" = "$DISC_DEFAULT" ] && return 0
    [ "$b" = "$DISC_INTEGRATION" ] && return 0
    if [ -n "$DISC_WORK_RE" ] && printf '%s\n' "$b" | grep -Eqx -e "$DISC_WORK_RE"; then return 0; fi
    # shellcheck disable=SC2254  # the glob comes from config on purpose
    if [ -n "${TILLANDSIAS_RESCUE_REF_GLOB:-}" ]; then case "$b" in $TILLANDSIAS_RESCUE_REF_GLOB) return 0 ;; esac; fi
    if [ -n "${TILLANDSIAS_BRANCH_CREATION_REGEX:-}" ] && printf '%s\n' "$1" | grep -Eq -e "$TILLANDSIAS_BRANCH_CREATION_REGEX"; then return 0; fi
    return 1
}

# --- CI workflow budget (order 598, operator directive 2026-08-03) ---
# @trace spec:git-mirror-service
#
# "ONLY the actual release needs to run in the cloud, since it uses github
# secrets for signing some binaries, everything else runs locally."
#
# CONFIG-DRIVEN and convention-neutral, like the branch grammar above: the hook
# hard-codes no filenames. Absent config = no gate, which is byte-identical to
# this hook's prior behavior and correct for an end-user repo that legitimately
# runs its own CI.
#
#   TILLANDSIAS_CI_WORKFLOW_ALLOWLIST  Space-separated shell glob(s) matched
#                                      against the BASENAME of any changed file
#                                      under .github/workflows/. A file whose
#                                      basename matches none of them is
#                                      REJECTED.
#
# Rejection, not a warning — unlike the branch grammar. A warning here would be
# indistinguishable from no gate: the push would still land, the workflow would
# still fire, and the minutes would still be spent. The failure this prevents
# already happened once (nix-cache-warm.yml kept firing from the default branch
# for two days after it was "removed").
#
# Returns 0 when the path is fine (not a workflow, or an allowed one).
workflow_path_is_allowed() {
    local path="$1"
    local base pattern

    [ -n "${TILLANDSIAS_CI_WORKFLOW_ALLOWLIST:-}" ] || return 0

    case "$path" in
        .github/workflows/*) ;;
        *) return 0 ;;
    esac

    # TOP-LEVEL ONLY. A shell `case` glob matches `/`, so a naive
    # `.github/workflows/*.yml` also catches `.github/workflows/nested/x.yml`.
    # GitHub only executes workflow files at the top level of that directory, so
    # a nested file consumes no minutes and rejecting it would be a false
    # positive against legitimate content.
    base="${path#.github/workflows/}"
    case "$base" in
        */*) return 0 ;;
    esac

    case "$base" in
        *.yml|*.yaml) ;;
        *) return 0 ;;
    esac
    for pattern in $TILLANDSIAS_CI_WORKFLOW_ALLOWLIST; do
        # shellcheck disable=SC2254
        # Unquoted on purpose: the config supplies shell glob patterns.
        case "$base" in
            $pattern) return 0 ;;
        esac
    done
    return 1
}

ref_is_gate_exempt() {
    local refname="$1"
    local pattern
    [ -n "${TILLANDSIAS_YAML_GATE_EXEMPT_REFS:-}" ] || return 1
    for pattern in $TILLANDSIAS_YAML_GATE_EXEMPT_REFS; do
        # shellcheck disable=SC2254
        # Unquoted on purpose: the config supplies shell glob patterns.
        case "$refname" in
            $pattern) return 0 ;;
        esac
    done
    return 1
}

# --- For a new branch, find the nearest existing ancestor ref to diff against ---
# This avoids validating the entire inherited tree (which includes frozen legacy
# archive files that intentionally have invalid YAML).
find_diff_base() {
    local newsra="$1"

    # Try the repository's default branch (HEAD symbolic ref)
    local default_ref
    if default_ref="$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null)"; then
        local base_sha
        if base_sha="$(git merge-base "$newsra" "$default_ref" 2>/dev/null)"; then
            echo "$base_sha"
            return 0
        fi
    fi

    # Fallback: try common branch names
    local candidate
    for candidate in origin/linux-next origin/main origin/master; do
        local base_sha
        if base_sha="$(git merge-base "$newsra" "$candidate" 2>/dev/null)"; then
            echo "$base_sha"
            return 0
        fi
    done

    return 1
}

# --- Stale-base revert guard (order 1001-i5ux; client half is 1000-rqmx) ---
# @trace spec:git-mirror-service
#
# Refuse a push whose diff DELETES files its own commits never touched.
#
# THE CLIENT HALF CANNOT BIND A HOST. scripts/hooks/pre-push-no-stale-base-revert.sh
# applies exactly this set difference, but it is per-checkout and --no-verify
# skips it — and every attempt in the case that prompted it used --no-verify
# legitimately. The receiving end sees every push however it was invoked.
#
# WHAT THIS ACTUALLY ADDS HERE, measured 2026-09-04 rather than assumed, because
# it is NOT the shape the packet was filed for. The force-push case is ALREADY
# refused above by "non-fast-forward branch update is disabled", under
# --no-verify — so at the receiving end that shape was covered before this guard
# existed.
#
# The gap is the FAST-FORWARD one. A merge commit whose resolution DROPS the
# trunk's files deletes them relative to the remote tip while remaining a clean
# fast-forward: no force, and no rule above looks at it. Measured on the
# unpatched hook, such a push was accepted and relayed with two files silently
# reverted.
#
# It is also the shape this fleet is most exposed to, because every non-trunk
# host merges the trunk before every push by standing policy — so the dangerous
# operation is the routine one. A merge that drops the trunk's files matches its
# other parent on them, so `git log -c` does not list them: they appear in the
# diff and never in the touched set.
#
#   touched   = paths the OUTGOING COMMITS changed  (git log --no-renames -c)
#   deleted   = paths the PUSH'S DIFF removes       (git diff, status D)
#   violation = deleted MINUS touched
#
# A deletion a commit actually made appears in both sets and passes.
#
# Runs in the PRE-RELAY pass on purpose: it rejects while both repositories are
# still unchanged, so a reverting transaction never reaches upstream.
#
# Verdict token matches the client hook, so a reader sees the same message from
# either end: blocked:stale-base-revert:<ref>:<n> file(s)
stale_base_revert_violation() {
    local oldsha="$1"
    local newsha="$2"
    local refname="$3"
    local touched="$TMPDIR_WORK/sbr-touched"
    local deleted="$TMPDIR_WORK/sbr-deleted"
    local unexplained="$TMPDIR_WORK/sbr-unexplained"
    local n=0
    local reverted=""

    # Both flags as in the client hook. --no-renames: a rename lists only its NEW
    # path otherwise, so a file renamed in one commit and split in the next read as
    # a revert. -c: a merge explains only a deletion that no parent had made.
    git log --no-renames -c --format= --name-only "$oldsha..$newsha" 2>/dev/null | sort -u > "$touched"
    git diff --no-renames --name-status "$oldsha..$newsha" 2>/dev/null |
        awk '$1 == "D" { print $2 }' | sort -u > "$deleted"
    [ -s "$deleted" ] || return 0

    if [ -s "$touched" ]; then
        grep -Fxv -f "$touched" "$deleted" > "$unexplained" 2>/dev/null || true
    else
        # An empty pattern file is not portable across greps, and "no commit
        # touched anything" means the whole deleted set is unexplained.
        cp "$deleted" "$unexplained"
    fi
    n="$(grep -c . "$unexplained" 2>/dev/null || echo 0)"
    [ "${n:-0}" -gt 0 ] || return 0

    log_msg "blocked:stale-base-revert:${refname}:${n} file(s)"
    log_msg "This push would DELETE ${n} file(s) that none of its own commits touched."
    log_msg "That is what a stale base looks like: the branch is fine, and the DIFF"
    log_msg "against the current remote reverts whatever landed underneath it."
    log_msg "Files that would be reverted (first 20):"
    head -20 "$unexplained" | while IFS= read -r reverted; do
        [ -n "$reverted" ] || continue
        log_msg "    $reverted"
    done
    if [ "$n" -gt 20 ]; then
        log_msg "    ... and $((n - 20)) more"
    fi
    log_msg "Fix by merging the current remote and resolving in ITS favour for files"
    log_msg "your own commits never touched, then pushing again."
    log_msg "Unlike the client-side guard, --no-verify does not reach this one."
    return 1
}

# --- Temp directory for extracted blobs ---
TMPDIR_WORK="$(mktemp -d 2>/dev/null || mktemp -d -t 'git-pre-receive')"
trap 'rm -rf "$TMPDIR_WORK"' EXIT
UPDATES_FILE="$TMPDIR_WORK/updates"
REJECT_MARKER="$TMPDIR_WORK/rejected"

# Preserve stdin because both policy validation and the relay helper need the
# exact receive-pack transaction.
cat > "$UPDATES_FILE"

REJECTED=0
OID_SAMPLE="$(git hash-object --stdin </dev/null 2>/dev/null)" || {
    log_msg "Push rejected: cannot determine repository object format"
    exit 1
}
OID_LENGTH="${#OID_SAMPLE}"
ZERO_SHA="$(printf '%*s' "$OID_LENGTH" '' | tr ' ' '0')"
SEEN_REFS="$TMPDIR_WORK/seen-refs"
: > "$SEEN_REFS"
discipline_load

# --- A BROKEN mirror refuses up front (order 1310-rec6 steps 3+4) ---
# @trace spec:git-mirror-service
# publish-relay-state (step 2) publishes refs/tillandsias/relay-state/broken/
# <class>/... only after TWO consecutive failing ticks. While it stands, every
# ref update is refused HERE, before any relay attempt, with the remedy for the
# failing LAYER and then for WHO is pushing (coordinator ruling 2026-09-30):
#   credential: the operator re-seeds the GitHub token, whoever pushes; a forge
#               rebuild would not help
#   transport:  a host restores connectivity; a forge cannot, so it stops and
#               asks for a tillandsias upgrade and a forge rebuild
# The pusher is known without a new flag: the host-push lane's sshd wrapper
# exports TILLANDSIAS_PUSH_PRINCIPAL=til:host-push:<host>; anything else is a
# forge. Reads stay open (the daemon keeps exporting) so the verdict refs are
# readable, and one ok tick replaces the broken ref, so service returns with
# no restart.
relay_state_refusal() {
    local st cls who remedy
    st="$(git for-each-ref --count=1 --format='%(refname)' refs/tillandsias/relay-state/broken 2>/dev/null)"
    [ -n "$st" ] || return 0
    cls="${st#refs/tillandsias/relay-state/broken/}"; cls="${cls%%/*}"
    case "${TILLANDSIAS_PUSH_PRINCIPAL:-}" in til:host-push:*) who=host ;; *) who=forge ;; esac
    case "$cls:$who" in
        credential:*) remedy="the operator re-seeds the GitHub token (tillandsias --github-login); nothing to rebuild. Service returns on the mirror's next ok tick, no restart" ;;
        transport:host) remedy="restore this host's connectivity to upstream (DNS, proxy, network); tillandsias --sync <project> shows when it answers. Service returns on the next ok tick, no restart" ;;
        transport:forge) remedy="stop and report: a forge cannot repair the mirror's upstream; ask the operator for a tillandsias upgrade and a forge rebuild" ;;
        *) remedy="read the mirror's [relay-state] log for the failing layer before retrying" ;;
    esac
    log_msg "REJECT: this mirror cannot relay to upstream (relay-state: broken/$cls), so nothing is accepted until it can"
    log_msg "  why: two consecutive reconcile ticks failed to relay at the $cls layer; accepting a push now would only fail at the relay"
    log_msg "  remedy: $remedy"
    log_msg "blocked:mirror-broken:$cls"
    return 1
}

# --- Validate transaction + enforce policy before privileged relay (order 579) ---
# @trace spec:git-mirror-service
# receive-pack runs pre-receive BEFORE it evaluates receive.denyDeletes and
# receive.denyNonFastForwards. Relying on repo config alone can therefore relay
# a destructive transaction upstream and reject it only afterwards locally.
# Validate the same load-bearing transaction facts receive-pack applies later:
# refname grammar, object-ID width/existence, uniqueness, and exact old-value
# match. Without this, a fabricated stale OLDSHA or invalid refname can reach
# upstream first and then fail local receive-pack validation, splitting refs.
# Apply the zero-trust containment policy here while both repositories are still
# unchanged: reject every ref deletion, plus non-fast-forward branch updates.
# Git's receive.denyDeletes is branch-scoped in practice, so the explicit hook
# check is what protects tag and custom namespaces. New ref creation remains
# allowed.
RECEIVE_POLICY_REJECTED=0
relay_state_refusal || exit 1
while read -r OLDSHA NEWSHA REFNAME EXTRA; do
    if [ -z "$OLDSHA" ] || [ -z "$NEWSHA" ] || [ -z "$REFNAME" ] || [ -n "${EXTRA:-}" ]; then
        log_msg "REJECT: malformed receive transaction record"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi

    if [ "${#OLDSHA}" -ne "$OID_LENGTH" ] || [ "${#NEWSHA}" -ne "$OID_LENGTH" ]; then
        log_msg "REJECT: object ID width does not match repository object format"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi
    case "$OLDSHA$NEWSHA" in
        *[!0-9a-f]*)
            log_msg "REJECT: object ID is not lowercase hexadecimal"
            RECEIVE_POLICY_REJECTED=1
            continue
            ;;
    esac

    case "$REFNAME" in
        refs/*) ;;
        *)
            log_msg "REJECT: refname is outside refs/*"
            RECEIVE_POLICY_REJECTED=1
            continue
            ;;
    esac
    if ! git check-ref-format "$REFNAME" >/dev/null 2>&1; then
        log_msg "REJECT: invalid refname in receive transaction"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi
    if grep -Fqx "$REFNAME" "$SEEN_REFS"; then
        log_msg "REJECT: duplicate ref in receive transaction: $REFNAME"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi
    printf '%s\n' "$REFNAME" >> "$SEEN_REFS"

    ACTUAL_SHA="$(git rev-parse --verify "$REFNAME" 2>/dev/null || true)"
    if [ "$OLDSHA" = "$ZERO_SHA" ]; then
        if [ -n "$ACTUAL_SHA" ]; then
            log_msg "REJECT: stale old object ID does not match current ref: $REFNAME"
            RECEIVE_POLICY_REJECTED=1
            continue
        fi
    elif [ "$ACTUAL_SHA" != "$OLDSHA" ]; then
        log_msg "REJECT: stale old object ID does not match current ref: $REFNAME"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi

    if [ "$NEWSHA" = "$ZERO_SHA" ]; then
        log_msg "REJECT: ref deletion is disabled: $REFNAME"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi

    if ! git cat-file -e "$NEWSHA" 2>/dev/null; then
        log_msg "REJECT: proposed object is unavailable: $REFNAME"
        RECEIVE_POLICY_REJECTED=1
        continue
    fi

    case "$REFNAME" in
        refs/heads/*)
            if [ "$(git cat-file -t "$NEWSHA" 2>/dev/null || true)" != "commit" ]; then
                log_msg "REJECT: proposed branch tip is not a commit: $REFNAME"
                RECEIVE_POLICY_REJECTED=1
                continue
            fi
            ;;
    esac

    case "$REFNAME" in
        refs/heads/*)
            if [ "$OLDSHA" != "$ZERO_SHA" ] \
               && ! git merge-base --is-ancestor "$OLDSHA" "$NEWSHA" 2>/dev/null; then
                log_msg "REJECT: non-fast-forward branch update is disabled: $REFNAME"
                RECEIVE_POLICY_REJECTED=1
            fi
            ;;
    esac

    # Stale-base revert guard (order 1001-i5ux). AFTER the fast-forward check
    # on purpose: a non-fast-forward update is already refused above, so what
    # reaches here is the fast-forward shape — a merge whose resolution drops
    # the trunk's files — which nothing before this looked at.
    case "$REFNAME" in
        refs/heads/*)
            if [ "$OLDSHA" != "$ZERO_SHA" ] \
               && ! stale_base_revert_violation "$OLDSHA" "$NEWSHA" "$REFNAME"; then
                RECEIVE_POLICY_REJECTED=1
            fi
            ;;
    esac

    # Seeded branch discipline (1443-uit6): pre-relay, so an enforced refusal
    # never reaches upstream.
    if ! discipline_check_update "$OLDSHA" "$REFNAME" "$NEWSHA"; then
        RECEIVE_POLICY_REJECTED=1
    fi
done < "$UPDATES_FILE"

if [ "$RECEIVE_POLICY_REJECTED" -eq 1 ]; then
    log_msg "Push rejected: transaction or receive hardening policy failed before upstream relay"
    exit 1
fi

# Read stdin: one line per ref as "<oldsha> <newsha> <refname>"
while read -r OLDSHA NEWSHA REFNAME; do
    [ -n "$REFNAME" ] || continue

    # Deletions were rejected in the pre-relay transaction pass above.
    [ "$NEWSHA" = "$ZERO_SHA" ] && continue

    # Rung 2 (order 500): warn-only name grammar applies to NEW branch
    # creations only (zero oldsha). Never rejects; no-op without config.
    if [ "$OLDSHA" = "$ZERO_SHA" ]; then
        warn_if_outside_branch_grammar "$REFNAME"
    fi

    # Rung 2 (order 500, repair B4): a ref matching a config-supplied exempt
    # pattern skips the ledger-YAML gate entirely — a blocked agent must be
    # able to land a half-edited tree for triage. The relay below still runs
    # for the full transaction, and content is re-validated when the ref
    # graduates via merge (rung-4 territory). Absent config = no exemptions.
    if ref_is_gate_exempt "$REFNAME"; then
        log_msg "NOTE: $REFNAME matches a configured YAML-gate exemption; ledger YAML validation skipped for this ref (re-validated at graduation)"
        continue
    fi

    # Determine the set of changed files to validate
    case "$OLDSHA" in
        "$ZERO_SHA")
            # New branch or tag: find a diff-base ancestor to avoid validating
            # the entire inherited tree (which includes frozen legacy archive
            # files that intentionally have invalid YAML).
            DIFF_BASE="$(find_diff_base "$NEWSHA" 2>/dev/null)"
            if [ -n "$DIFF_BASE" ]; then
                FILES="$(git diff --name-only "$DIFF_BASE" "$NEWSHA" 2>/dev/null)" || continue
            else
                # No ancestor found (true initial push): validate the whole tree
                FILES="$(git ls-tree -r --name-only "$NEWSHA" 2>/dev/null)" || continue
            fi
            ;;
        *)
            # Existing branch: diff between old and new trees.
            FILES="$(git diff --name-only "$OLDSHA" "$NEWSHA" 2>/dev/null)" || continue
            ;;
    esac

    [ -n "$FILES" ] || continue

    # Check each changed file (process substitution, not pipe, to avoid subshell)
    while IFS= read -r FILEPATH; do
        [ -n "$FILEPATH" ] || continue

        # CI workflow budget gate. Rejecting HERE is uniquely effective: the
        # mirror relays the transaction upstream only after accepting it
        # locally, so a workflow file stopped at this point never reaches the
        # forge host and therefore can never trigger a paid run. A local hook
        # can be --no-verify'd; this cannot.
        # A DELETION also appears in `git diff --name-only`, so gate only paths
        # that still EXIST in the new tree. Without this, removing a workflow
        # would be rejected — the gate would block the very cleanup it exists to
        # protect, and the only way to comply would be to bypass it.
        if git cat-file -e "$NEWSHA:$FILEPATH" 2>/dev/null; then
            if ! workflow_path_is_allowed "$FILEPATH"; then
                log_msg "REJECT: $FILEPATH is not an allowed CI workflow"
                log_msg "REJECT: allowed: ${TILLANDSIAS_CI_WORKFLOW_ALLOWLIST:-<none>}"
                : > "$REJECT_MARKER"
            fi
        fi

        is_ledger_yaml "$FILEPATH" || continue
        is_legacy_archive "$FILEPATH" && continue

        # Extract the file content from the new tree
        CONTENT="$(git show "$NEWSHA:$FILEPATH" 2>/dev/null)" || {
            log_msg "WARNING: could not extract $FILEPATH from $NEWSHA"
            continue
        }

        # Write to temp file for validation
        TMPFILE="$TMPDIR_WORK/$(echo "$FILEPATH" | tr '/' '_')"
        printf '%s\n' "$CONTENT" > "$TMPFILE"

        if ! validate_yaml_file "$FILEPATH" "$TMPFILE"; then
            : > "$REJECT_MARKER"
        fi
    done <<EOF
$FILES
EOF
done < "$UPDATES_FILE"

[ -e "$REJECT_MARKER" ] && REJECTED=1

if [ "$REJECTED" -eq 1 ]; then
    log_msg "Push rejected: YAML validation failed for ledger files"
    exit 1
fi

RELAY_HELPER="$(dirname "$0")/tillandsias-relay-refs"
if [ ! -x "$RELAY_HELPER" ]; then
    log_msg "Push rejected: relay helper is missing or not executable at $RELAY_HELPER"
    exit 1
fi

if ! "$RELAY_HELPER" < "$UPDATES_FILE"; then
    log_msg "Push rejected: configured upstream did not durably accept the ref transaction"
    exit 1
fi

log_msg "Relay verified: upstream durably accepted the ref transaction"

exit 0
