# varve -- local agent-session record lake (Parquet + SQL).
# Data home: ~/.local/share/varve (never in this repo; VARVE_DATA overrides).
# Zero resident processes: every target is invoke-and-exit. Every SQL run goes
# through bin/duck, which bounds it and serializes writers.

# Recipe args reach recipes as "$@" with quoting intact ({{ARGS}} interpolation
# would re-split quoted SQL at the shell).
set positional-arguments

data_home := env_var_or_default("VARVE_DATA", env_var("HOME") + "/.local/share/varve")
repo      := justfile_directory()
lake      := env_var_or_default("VARVE_LAKE", data_home + "/lake")
state     := data_home + "/state"

default:
    @just --list

# Retain runtime sources in the mirror: Parquet lines, nice 19, under the lock.
sync:
    {{repo}}/bin/sync

# Rebuild the lake from the mirror: one process per runtime into lake.new, the
# checks, a swap by rename, then the mines. A failed runtime keeps its last good
# partitions. Needs runtimes.toml, attribution.toml and pricing.toml in the data
# home (copy the *.example.toml files and edit).
build:
    {{repo}}/bin/duck locked {{repo}}/bin/build

# Run every check (checks/ in the repo, then checks/ in the data home) against
# the published lake. Each failure line names the next action.
check:
    {{repo}}/bin/check

# Drop a session from the mirror and the lake for good, then rebuild. The one
# way a session leaves the record.
forget id:
    {{repo}}/bin/duck locked {{repo}}/bin/forget "$1"

# List source sessions older than --days (30) that the mirror holds byte for
# byte; --apply deletes them (ADR-0012). Run `just sync` first.
evict *ARGS:
    {{repo}}/bin/evict "$@"

# Write an evicted session back to its source paths, so its runtime can resume it.
restore id:
    {{repo}}/bin/duck locked {{repo}}/bin/restore "$1"

# Run the mines in the data home's mining/ in filename order, then the checks.
# Each mine saves one table under the lake. A failing mine keeps its last good
# file and the rest still run. No mining/ files, no mining. `build` calls this
# after the swap.
mine:
    {{repo}}/bin/duck locked {{repo}}/bin/mine

# Adjudication review document. Renders the review sitting to
# <data_home>/review_round1.md (override with `out=`): one section per flagged
# correction candidate with the full prior draft, the full corrective message and
# the advisory suggestion from adjudication_worksheet.jsonl, then the recall-floor
# sample of unflagged operator messages. Loci already in adjudications.jsonl are
# skipped, so the document shrinks as the operator works through it. The only
# output is the markdown under the data home; nothing is printed.
review out=(data_home + "/review_round1.md"):
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -z "$(find "{{lake}}/correction_candidates" -name '*.parquet' -print -quit 2>/dev/null)" ]; then
      echo "varve: skip review -- no correction_candidates at {{lake}} (run just mine first)" >&2; exit 0
    fi
    mkdir -p "$(dirname "{{out}}")"
    {{repo}}/bin/duck review \
      -f "{{repo}}/mining/review.sql" \
      -c "COPY (SELECT md FROM review_document ORDER BY part, ord2, ord3) TO '{{out}}' (FORMAT csv, HEADER false, QUOTE '', ESCAPE '', DELIMITER E'\t');"
    echo "varve: wrote review -> {{out}}" >&2

# Intervention timeline for "does baking a correction into a rule stop it recurring",
# recovered from a rulebook's own git history, no new capture surface. GENERIC:
# rulebook_dir is any git repo the operator points this at; nothing here names a real path.
# Read-only -- shells `git log`, never writes to rulebook_dir; safe against a dirty
# working tree. Idempotent -- full rewrite of interventions.csv every run.
# Writes <data_home>/state/interventions.csv:
#   intervention_ref : commit sha            bake_date : ISO committer date (%cI)
#   rule_path        : one row per file touched (one row per commit x file)
#   subject          : commit subject line
# Usage: just interventions ~/path/to/rulebook-repo
interventions rulebook_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "{{state}}"
    out="{{state}}/interventions.csv"
    tmp="$(mktemp -t varve_interventions.XXXXXX)"
    printf 'intervention_ref,bake_date,rule_path,subject\n' > "$tmp"
    git -C "$1" log --format='%H%x09%cI%x09%s' --name-only --reverse | awk -F'\t' '
      NF == 3 { href = $1; date = $2; subj = $3; next }
      NF == 1 && $1 != "" {
        s = subj; gsub(/"/, "\"\"", s)
        p = $1;   gsub(/"/, "\"\"", p)
        printf "%s,%s,\"%s\",\"%s\"\n", href, date, p, s
      }
    ' >> "$tmp"
    mv "$tmp" "$out"
    echo "varve: wrote $(($(wc -l < "$out") - 1)) row(s) -> $out" >&2

# Open the engine with a view per lake folder. Pass args, e.g.
#   just sql -c "SELECT count(*) FROM api_calls;"
#   just sql -f queries/burn_by_day.sql
sql *ARGS:
    {{repo}}/bin/duck sql "$@"

# Year in review: a local-time activity heatmap plus year totals (ADR-0007).
#   just stats [--year N] [--runtime claude|pi|opencode|all] [--metric prompts|steps|tokens]
# VARVE_TODAY (YYYY-MM-DD) pins "today" for the current-year cut.
stats *ARGS:
    #!/usr/bin/env bash
    set -euo pipefail
    year="$(date +%Y)"; runtime=all; metric=prompts
    while [ $# -gt 0 ]; do
      case "$1" in
        --year|--runtime|--metric)
          [ $# -ge 2 ] || { echo "varve stats: $1 needs a value" >&2; exit 2; }
          printf -v "${1#--}" '%s' "$2"; shift 2 ;;
        --year=*|--runtime=*|--metric=*)
          key="${1%%=*}"; printf -v "${key#--}" '%s' "${1#*=}"; shift ;;
        *) echo "varve stats: unknown argument $1" >&2; exit 2 ;;
      esac
    done
    [[ "$year" =~ ^[0-9]{4}$ ]] || { echo "varve stats: --year takes a four-digit year" >&2; exit 2; }
    case "$runtime" in claude|pi|opencode|all) ;; *) echo "varve stats: --runtime takes claude|pi|opencode|all" >&2; exit 2 ;; esac
    case "$metric" in prompts|steps|tokens) ;; *) echo "varve stats: --metric takes prompts|steps|tokens" >&2; exit 2 ;; esac
    today="${VARVE_TODAY:-$(date +%F)}"
    if [ -z "$(find "{{lake}}/operator_messages" -name '*.parquet' -print -quit 2>/dev/null)" ]; then
      echo "varve stats: no operator_messages at {{lake}}; run just mine (prompt counts come from it)" >&2; exit 2
    fi
    {{repo}}/bin/duck stats -noheader -list \
      -c "SET VARIABLE year=$year; SET VARIABLE runtime='$runtime'; SET VARIABLE metric='$metric'; SET VARIABLE today=DATE '$today';" \
      -c ".output /dev/null" -f "{{repo}}/mining/queries/stats_year.sql" \
      -c ".output" -f "{{repo}}/mining/stats_render.sql"

# Report lake size; tripwire at ~100 GB (ADR-0003: keep-everything is cheap
# at this scale, the watch is the control).
disk:
    @du -sh {{data_home}} 2>/dev/null || echo "no lake yet at {{data_home}}"
    @du -sh {{data_home}}/mirror 2>/dev/null | sed 's/\t.*/  mirror/' || true
    @du -sh {{lake}} 2>/dev/null | sed 's/\t.*/  lake/' || true
    @kb="$(du -sk {{data_home}} 2>/dev/null | cut -f1)"; if [ "${kb:-0}" -ge 104857600 ]; then echo "varve disk: TRIPWIRE -- data home exceeds ~100 GB (ADR-0003 disk watch)"; fi

# CI/local lint. `just --evaluate` parses every recipe body and evaluates the
# top-level assignments, so a broken interpolation or recipe declaration fails
# here. Scripts under bin/ must parse. The engine's name appears nowhere
# outside the runner, the toolchain pin and docs: every run goes through
# bin/duck, which owns the bounds.
lint:
    #!/usr/bin/env bash
    set -euo pipefail
    just --evaluate > /dev/null
    for s in bin/* tests/*.sh; do bash -n "$s"; done
    word="duck""db"
    hits="$(find . -type f -not -path './.git/*' -not -path './docs/*' -not -path './golden-out/*' -not -path './bin/duck' -not -path './mise.toml' -not -name '*.md' -not -name '*.svg' -not -name '*.png' -exec grep -Ilwi "$word" {} + || true)"
    if [ -n "$hits" ]; then
      echo "varve lint: the engine is named outside bin/duck:" >&2
      echo "$hits" >&2
      exit 1
    fi
    echo "varve lint: OK"

# CI/local test: a build over fixtures. The source fixtures go through the real
# build under a scratch VARVE_DATA, so the operator's lake is never touched.
# Assertions are checks. Then every query and the review run against the result,
# outputs are diffed against tests/golden and tests/snapshots, and the behavior
# tests break things on purpose: a failing adapter, a bound hit, a lost session.
test:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp="$(mktemp -d -t varve_test.XXXXXX)"
    trap 'rm -rf "$tmp"' EXIT
    export VARVE_DATA="$tmp/data"
    export VARVE_MIRROR="$tmp/mirror"
    export VARVE_LOCK="$tmp/lock"
    export TZ=UTC
    unset VARVE_LAKE VARVE_PUBLISHED VARVE_LOCK_PID
    lake="$VARVE_DATA/lake"

    mkdir -p "$VARVE_DATA/checks" "$VARVE_DATA/mining" "$VARVE_MIRROR" "$tmp/src/opencode"
    cp -R "{{repo}}/tests/fixtures/source/." "$tmp/src/"
    zstd="$(command -v zstd)" || { echo "varve: zstd is not on PATH (install zstd)" >&2; exit 2; }
    echo "varve test: seeding synthetic opencode fixture db" >&2
    {{repo}}/bin/duck seed \
      -c "INSTALL sqlite; LOAD sqlite; ATTACH '$tmp/src/opencode/opencode.db' AS oc (TYPE sqlite);" \
      -f "{{repo}}/tests/fixtures/opencode_seed.sql"
    for f in "{{repo}}"/adapters/*.example.toml "{{repo}}"/mining/*.example.toml; do
      cp "$f" "$VARVE_DATA/$(basename "$f" .example.toml).toml"
    done
    sed "s|@SRC@|$tmp/src|" "{{repo}}/tests/fixtures/runtimes.toml" > "$VARVE_DATA/runtimes.toml"
    cp "{{repo}}"/tests/checks/build/*.sql "$VARVE_DATA/checks/"
    cp "{{repo}}"/mining/[0-9]*.sql "$VARVE_DATA/mining/"

    echo "varve test: sync the fixtures into the mirror, then build" >&2
    {{repo}}/bin/sync 2>/dev/null
    just build
    cp "{{repo}}"/tests/checks/mined/*.sql "$VARVE_DATA/checks/"
    just check

    echo "varve test: executing every queries/*.sql and mining/queries/*.sql against the fixture" >&2
    # Output of each query, each lake table and the review document is written to
    # golden-out/ (a CI artifact) and diffed against tests/golden/. Lines are sorted
    # so a query without ORDER BY cannot flake the comparison.
    gold="{{repo}}/golden-out"
    rm -rf "$gold"; mkdir -p "$gold"
    fail=0
    for f in "{{repo}}"/queries/*.sql "{{repo}}"/mining/queries/*.sql; do
      echo "  -- $f" >&2
      case "$f" in
        "{{repo}}"/mining/*) name="mining_$(basename "$f" .sql).csv" ;;
        *) name="query_$(basename "$f" .sql).csv" ;;
      esac
      if ! just sql -csv -c "SET VARIABLE repo='{{repo}}'; SET VARIABLE today=DATE '2026-11-07';" -f "$f" | LC_ALL=C sort > "$gold/$name"; then
        echo "FAIL: $f did not execute cleanly" >&2
        fail=1
      fi
    done
    for t in sessions messages api_calls tool_calls correction_candidates operator_messages; do
      if ! just sql -csv -c "SELECT * FROM $t ORDER BY ALL;" | LC_ALL=C sort > "$gold/table_$t.csv"; then
        echo "FAIL: could not dump table $t" >&2
        fail=1
      fi
    done

    echo "varve test: just review (mining/review.sql)" >&2
    just review "$tmp/review.md" > /dev/null
    sed -E 's/_Generated [0-9: -]+\./_Generated <ts>./' "$tmp/review.md" > "$gold/review.md"

    echo "varve test: just stats (snapshot, year-boundary streak, empty year, runtime filter)" >&2
    export VARVE_TODAY=2026-10-13
    if ! just stats --year 2026 | diff -u "{{repo}}/tests/snapshots/stats_2026.txt" - >&2; then
      echo "FAIL: just stats --year 2026 differs from tests/snapshots/stats_2026.txt" >&2
      fail=1
    fi
    stats_tail() {
      local want="$1"; shift
      local got; got="$(just stats "$@" | tail -3)"
      if [ "$got" != "$want" ]; then
        echo "FAIL: just stats $* ended with:" >&2; printf '%s\n' "$got" >&2
        fail=1
      fi
    }
    stats_tail $'1 session · 0 subagents\n2 prompts · 3 steps · 4.7k tokens · $0.00\n100.0% tool success · 2 active days · best streak 2 days' --year 2025
    stats_tail $'0 sessions · 0 subagents\n0 prompts · 0 steps · 0 tokens · $0.00\nn/a tool success · 0 active days · best streak 0 days' --year 2024
    stats_tail $'1 session · 0 subagents\n1 prompt · 1 step · 150 tokens · $0.00\n100.0% tool success · 1 active day · best streak 1 day' --year 2026 --runtime pi

    echo "varve test: golden outputs (tests/golden)" >&2
    if [ -n "${VARVE_GOLDEN_CAPTURE:-}" ]; then
      echo "  capture mode: golden-out/ is the artifact, no comparison" >&2
    elif [ ! -d "{{repo}}/tests/golden" ]; then
      echo "FAIL: tests/golden is missing; capture golden-out/ from a CI run" >&2
      fail=1
    elif ! diff -ru "{{repo}}/tests/golden" "$gold" > "$tmp/golden.diff"; then
      echo "FAIL: output differs from tests/golden (first 60 lines of the diff):" >&2
      head -60 "$tmp/golden.diff" >&2
      fail=1
    fi

    echo "varve test: runner caps, startup views and sync" >&2
    {{repo}}/tests/caps.sh || fail=1
    {{repo}}/tests/views.sh || fail=1
    {{repo}}/tests/cc_lines.sh || fail=1
    {{repo}}/tests/sync.sh || fail=1
    {{repo}}/tests/retain.sh || fail=1

    echo "varve test: build behavior" >&2
    sums() { (cd "$1" && find . -type f | LC_ALL=C sort | xargs cksum); }
    rm -f "$VARVE_DATA/checks/"{candidates_present,copy_owner,detectors,operator_scope}.sql

    # A runtime whose adapter fails keeps its published partitions; the others rebuild.
    mkdir -p "$VARVE_DATA/adapters"
    echo "SELECT * FROM no_such_table;" > "$VARVE_DATA/adapters/pi.sql"
    pi_before="$(sums "$lake/messages/runtime=pi")"
    rm -rf "$lake/messages/runtime=opencode"
    rc=0; just build 2>"$tmp/build.err" || rc=$?
    if [ "$rc" -ne 1 ]; then echo "FAIL: a failing adapter should exit the build 1, got $rc" >&2; fail=1; fi
    if [ "$(sums "$lake/messages/runtime=pi")" != "$pi_before" ]; then
      echo "FAIL: the failed runtime's published partitions changed" >&2; fail=1
    fi
    if [ ! -d "$lake/messages/runtime=opencode" ]; then
      echo "FAIL: the other runtimes were not rebuilt around the failure" >&2; fail=1
    fi
    rm -rf "$VARVE_DATA/adapters"
    if [ ! -d "$lake.old" ]; then echo "FAIL: the previous lake was not kept as lake.old after a swap" >&2; fail=1; fi

    # A bound hit abandons the build and leaves the lake alone.
    before="$(sums "$lake")"
    rc=0; VARVE_MEMORY_LIMIT=1MB just build 2>"$tmp/build.err" || rc=$?
    if [ "$rc" -ne 1 ]; then echo "FAIL: a bound hit should exit the build 1, got $rc" >&2; tail -5 "$tmp/build.err" >&2; fail=1; fi
    if [ -e "$lake.new" ] || [ "$(sums "$lake")" != "$before" ]; then
      echo "FAIL: a bound hit left lake.new behind or changed the lake" >&2; fail=1
    fi

    # A build that drops messages inside a surviving session fails row_counts and leaves the lake alone.
    cp -R "$VARVE_MIRROR/pi" "$tmp/pi-mirror"
    pi_file="$(find "$VARVE_MIRROR/pi/lines" -name '*.parquet' -print -quit)"
    {{repo}}/bin/duck tamper -c "COPY (SELECT * FROM read_parquet('$pi_file') WHERE line_no < (SELECT max(line_no) FROM read_parquet('$pi_file'))) TO '$pi_file.new' (FORMAT parquet);"
    mv "$pi_file.new" "$pi_file"
    rc=0; just build 2>"$tmp/build.err" || rc=$?
    if [ "$rc" -ne 1 ] || ! grep -q 'check row_counts: messages rows for pi fell' "$tmp/build.err"; then
      echo "FAIL: a build that loses messages should fail row_counts, got exit $rc" >&2; tail -5 "$tmp/build.err" >&2; fail=1
    fi
    if [ -e "$lake.new" ] || [ "$(sums "$lake")" != "$before" ]; then
      echo "FAIL: a failed row_counts left lake.new behind or changed the lake" >&2; fail=1
    fi
    rm -rf "$VARVE_MIRROR/pi"; mv "$tmp/pi-mirror" "$VARVE_MIRROR/pi"

    # A lost session fails the build and leaves the lake alone; forget then passes.
    noise_bucket="$({{repo}}/bin/duck noise -noheader -list -c "SELECT DISTINCT bucket FROM read_parquet('$VARVE_MIRROR/claude-code/manifest.parquet') WHERE contains(rel_path, 'session-noise');")"
    {{repo}}/bin/lines compact "$VARVE_MIRROR/claude-code" --drop session-noise "$noise_bucket"
    rc=0; just build 2>"$tmp/build.err" || rc=$?
    if [ "$rc" -ne 1 ] || ! grep -q 'check no_lost_sessions' "$tmp/build.err"; then
      echo "FAIL: a lost session should fail no_lost_sessions, got exit $rc" >&2; tail -5 "$tmp/build.err" >&2; fail=1
    fi
    if [ -e "$lake.new" ] || [ "$(sums "$lake")" != "$before" ]; then
      echo "FAIL: a failed check left lake.new behind or changed the lake" >&2; fail=1
    fi
    if ! just forget test-session-noise 2>"$tmp/forget.err"; then
      echo "FAIL: just forget did not clear the lost session" >&2; tail -5 "$tmp/forget.err" >&2; fail=1
    fi
    n="$(just sql -noheader -list -c "SELECT count(*) FROM sessions WHERE session_id = 'test-session-noise';")"
    if [ "$n" != "0" ]; then echo "FAIL: the forgotten session is still in the lake" >&2; fail=1; fi

    # A mine's version is the hash of its file, and an empty result still saves a table.
    lex="$VARVE_DATA/mining/22-correction_candidates.lexical.sql"
    bad_versions="$(just sql -noheader -list -c "SELECT count(*) FROM correction_candidates WHERE detector = 'lexical' AND detector_version <> (SELECT md5(content) FROM read_text('$lex'));")"
    all_lexical="$(just sql -noheader -list -c "SELECT count(*) FROM correction_candidates WHERE detector = 'lexical';")"
    if [ "$bad_versions" != "0" ] || [ "$all_lexical" = "0" ]; then
      echo "FAIL: detector_version is not the hash of the mine file ($bad_versions of $all_lexical differ)" >&2; fail=1
    fi
    empty="$(just sql -noheader -list -c "SELECT count(*) FROM correction_events;" 2>/dev/null || true)"
    if [ "$empty" != "0" ]; then echo "FAIL: an empty mine did not save a readable table: $empty" >&2; fail=1; fi

    # A failing mine keeps its last good file; the mines after it still run.
    cp "$lex" "$tmp/lexical.sql"
    echo "SELECT * FROM no_such_table;" > "$lex"
    lex_before="$(sums "$lake/correction_candidates" | grep lexical)"
    rm -f "$lake/operator_messages/part.parquet"
    rc=0; just mine 2>"$tmp/mine.err" || rc=$?
    if [ "$rc" -ne 1 ] || ! grep -q 'mine 22-correction_candidates.lexical failed' "$tmp/mine.err"; then
      echo "FAIL: a failing mine should exit 1 and name itself, got exit $rc" >&2; tail -5 "$tmp/mine.err" >&2; fail=1
    fi
    if [ "$(sums "$lake/correction_candidates" | grep lexical)" != "$lex_before" ]; then
      echo "FAIL: the failing mine's last good file changed" >&2; fail=1
    fi
    if [ ! -f "$lake/operator_messages/part.parquet" ]; then
      echo "FAIL: the mines after the failing one did not run" >&2; fail=1
    fi
    cp "$tmp/lexical.sql" "$lex"
    if ! just mine 2>"$tmp/mine.err"; then echo "FAIL: just mine did not pass once the mine was restored" >&2; tail -5 "$tmp/mine.err" >&2; fail=1; fi

    # A mine named for a core table is refused, so it cannot write into the published record.
    echo "CREATE TABLE mine_out AS SELECT 1 AS x;" > "$VARVE_DATA/mining/99-messages.sql"
    rc=0; just mine 2>"$tmp/mine.err" || rc=$?
    if [ "$rc" -ne 1 ] || ! grep -q 'mine 99-messages refused' "$tmp/mine.err" || [ -e "$lake/messages/part.parquet" ]; then
      echo "FAIL: a mine named for a core table should be refused and write nothing, got exit $rc" >&2; fail=1
    fi
    rm -f "$VARVE_DATA/mining/99-messages.sql" "$lake/messages/part.parquet"

    # The record checks have teeth: a retired column and a value outside a closed set fail.
    bad="$tmp/badlake"
    mkdir -p "$bad/messages" "$bad/tool_calls"
    {{repo}}/bin/duck bad \
      -c "COPY (SELECT 'm1' AS message_id, 's1' AS session_id, 'rt' AS runtime, 'x' AS content, 'bogus' AS origin) TO '$bad/messages/part.parquet' (FORMAT parquet);" \
      -c "COPY (SELECT 't1' AS tool_use_id, 's1' AS session_id, 'rt' AS runtime, 'maybe' AS outcome) TO '$bad/tool_calls/part.parquet' (FORMAT parquet);"
    rc=0; VARVE_LAKE="$bad" {{repo}}/bin/check 2>"$tmp/bad.err" || rc=$?
    if [ "$rc" -ne 1 ]; then echo "FAIL: the record checks should fail a bad lake, got exit $rc" >&2; fail=1; fi
    for want in 'messages.content is not in sql/record.sql' 'messages.origin has 1 row' 'tool_calls.outcome has 1 row'; do
      if ! grep -q "$want" "$tmp/bad.err"; then echo "FAIL: no record check line for: $want" >&2; fail=1; fi
    done

    # The key, orphan and date checks have teeth: a repeated key, a child with no session and a row dated in the future each fail, one line per table.
    key="$tmp/keylake"
    mkdir -p "$key/sessions" "$key/messages" "$key/api_calls" "$key/tool_calls"
    {{repo}}/bin/duck key \
      -c "COPY (SELECT * FROM (VALUES ('s1', 'rt', DATE '2026-08-01'), ('s1', 'rt', DATE '2026-08-01'), ('s2', 'rt', DATE '2999-01-01')) t(session_id, runtime, date)) TO '$key/sessions/part.parquet' (FORMAT parquet);" \
      -c "COPY (SELECT * FROM (VALUES ('m1', 's1', 'rt', DATE '2026-08-01'), ('m1', 's1', 'rt', DATE '2026-08-01'), ('m2', 's1', 'rt', DATE '2999-01-01'), ('m9', 'ghost', 'rt', DATE '2026-08-01')) t(message_id, session_id, runtime, date)) TO '$key/messages/part.parquet' (FORMAT parquet);" \
      -c "COPY (SELECT * FROM (VALUES ('a1', 's1', 'rt', DATE '2026-08-01'), ('a1', 's1', 'rt', DATE '2026-08-01'), ('a2', 's1', 'rt', DATE '2999-01-01'), ('a9', 'ghost', 'rt', DATE '2026-08-01')) t(message_id, session_id, runtime, date)) TO '$key/api_calls/part.parquet' (FORMAT parquet);" \
      -c "COPY (SELECT * FROM (VALUES ('t1', 's1', 'rt', DATE '2026-08-01'), ('t1', 's1', 'rt', DATE '2026-08-01'), ('t2', 's1', 'rt', DATE '2999-01-01'), ('t9', 'ghost', 'rt', DATE '2026-08-01')) t(tool_use_id, session_id, runtime, date)) TO '$key/tool_calls/part.parquet' (FORMAT parquet);"
    rc=0; VARVE_LAKE="$key" {{repo}}/bin/check 2>"$tmp/key.err" || rc=$?
    if [ "$rc" -ne 1 ]; then echo "FAIL: the key, orphan and date checks should fail a bad lake, got exit $rc" >&2; fail=1; fi
    for want in 'check primary_keys: sessions has 1 repeated' 'check primary_keys: messages has 1 repeated' 'check primary_keys: api_calls has 1 repeated' 'check primary_keys: tool_calls has 1 repeated' \
                'check orphans: messages has 1 row' 'check orphans: api_calls has 1 row' 'check orphans: tool_calls has 1 row' \
                'check future_dates: sessions has 1 row' 'check future_dates: messages has 1 row' 'check future_dates: api_calls has 1 row' 'check future_dates: tool_calls has 1 row'; do
      if ! grep -q "$want" "$tmp/key.err"; then echo "FAIL: no check line for: $want" >&2; fail=1; fi
    done

    # A runtime whose recent calls all carry no tokens fires usage_present and names the action; a runtime with tokens, one with too few calls, and one whose newest few calls failed after older calls with tokens, do not.
    use="$tmp/uselake"
    mkdir -p "$use/api_calls"
    {{repo}}/bin/duck use \
      -c "COPY (SELECT * FROM (VALUES ('zero', DATE '2026-08-01', 0, 0, 0, 0), ('zero', DATE '2026-08-02', 0, 0, 0, 0), ('zero', DATE '2026-08-03', NULL, NULL, NULL, NULL), ('ctl', DATE '2026-08-01', 0, 0, 0, 0), ('ctl', DATE '2026-08-02', 0, 0, 0, 0), ('ctl', DATE '2026-08-03', 10, 5, 0, 0), ('few', DATE '2026-08-01', 0, 0, 0, 0), ('few', DATE '2026-08-02', 0, 0, 0, 0), ('burst', DATE '2026-05-01', 10, 5, 0, 0), ('burst', DATE '2026-08-01', 0, 0, 0, 0), ('burst', DATE '2026-08-02', 0, 0, 0, 0), ('burst', DATE '2026-08-03', 0, 0, 0, 0)) AS t(runtime, date, input, output, cache_read, cache_write)) TO '$use/api_calls/part.parquet' (FORMAT parquet);"
    out="$(VARVE_LAKE="$use" {{repo}}/bin/duck use -noheader -list -f "{{repo}}/sql/record.sql" -f "{{repo}}/checks/usage_present.sql")"
    if [ "$out" != "api_calls for zero: 3 recent calls carry no tokens; a usage field moved, fix the adapter" ]; then
      echo "FAIL: usage_present should name only the runtime with no tokens, got: $out" >&2; fail=1
    fi

    # A runtime is added from the data home alone: an adapter the repo does not have, a runtimes.toml row and a mirror folder build into the lake, and the repo tree does not change.
    echo "varve test: a runtime added from the data home alone" >&2
    repo_sums() { (cd "{{repo}}" && find . -type f -not -path './.git/*' -not -path './golden-out/*' | LC_ALL=C sort | xargs cksum); }
    repo_before="$(repo_sums)"
    own="$tmp/own"
    mkdir -p "$own/data/adapters" "$own/src/scratch-rt"
    cp "{{repo}}"/adapters/*.example.toml "$own/data/"
    for f in attribution pricing; do mv "$own/data/$f.example.toml" "$own/data/$f.toml"; done
    sed "s/'claude-code'/'scratch-rt'/" "{{repo}}/adapters/claude_code.sql" > "$own/data/adapters/scratch_rt.sql"
    printf '[[row]]\nname = "scratch-rt"\nadapter = "scratch_rt.sql"\nsource = "%s"\ninclude = ["*.jsonl"]\n' "$own/src/scratch-rt" > "$own/data/runtimes.toml"
    cp -R "{{repo}}/tests/fixtures/source/claude-code/." "$own/src/scratch-rt/"
    VARVE_DATA="$own/data" VARVE_MIRROR="$own/mirror" {{repo}}/bin/sync 2>/dev/null
    rc=0; VARVE_DATA="$own/data" VARVE_MIRROR="$own/mirror" VARVE_LAKE="$own/data/lake" {{repo}}/bin/duck locked {{repo}}/bin/build 2>"$tmp/own.err" || rc=$?
    n="$(VARVE_DATA="$own/data" VARVE_LAKE="$own/data/lake" {{repo}}/bin/duck own -noheader -list -c "SELECT count(DISTINCT session_id) FROM sessions WHERE runtime = 'scratch-rt';")"
    if [ "$rc" -ne 0 ] || [ "$n" = "0" ]; then
      echo "FAIL: a runtime added from the data home should build and land its sessions, got exit $rc and $n sessions" >&2; tail -5 "$tmp/own.err" >&2; fail=1
    fi
    if [ "$(repo_sums)" != "$repo_before" ]; then
      echo "FAIL: adding a runtime from the data home changed the repo tree" >&2; fail=1
    fi

    # A runtime that built owns its partitions: a table it now builds empty fails row_counts instead of staying frozen.
    before="$(sums "$lake")"
    mkdir -p "$VARVE_DATA/adapters"
    { cat "{{repo}}/adapters/pi.sql"; echo "CREATE TABLE _no_tools AS SELECT * FROM stg_tool_calls WHERE false; DROP TABLE stg_tool_calls; ALTER TABLE _no_tools RENAME TO stg_tool_calls;"; } > "$VARVE_DATA/adapters/pi.sql"
    rc=0; just build 2>"$tmp/build.err" || rc=$?
    if [ "$rc" -ne 1 ] || ! grep -q 'check row_counts: tool_calls rows for pi fell' "$tmp/build.err"; then
      echo "FAIL: a built runtime with an empty table should fail row_counts, got exit $rc" >&2; tail -5 "$tmp/build.err" >&2; fail=1
    fi
    if [ -e "$lake.new" ] || [ "$(sums "$lake")" != "$before" ]; then
      echo "FAIL: the failed row_counts left lake.new behind or changed the lake" >&2; fail=1
    fi
    rm -rf "$VARVE_DATA/adapters"

    # A runtime with an empty mirror keeps its partitions; once every session it published is forgotten, the build completes without it.
    mv "$VARVE_MIRROR/opencode" "$tmp/opencode-mirror"
    rc=0; just build 2>"$tmp/build.err" || rc=$?
    n="$(just sql -noheader -list -c "SELECT count(*) FROM sessions WHERE runtime = 'opencode';")"
    if [ "$rc" -ne 0 ] || [ "$n" = "0" ]; then
      echo "FAIL: an empty mirror should keep the runtime's partitions, got exit $rc and $n sessions" >&2; tail -5 "$tmp/build.err" >&2; fail=1
    fi
    rm -f "$VARVE_DATA/checks/"{tool_pairing,record_columns,message_flags}.sql
    for id in $(just sql -noheader -list -c "SELECT session_id FROM sessions WHERE runtime = 'opencode';"); do
      printf '\n[[row]]\nsession_id = "%s"\nruntime = "opencode"\nat = "2026-01-01"\n' "$id" >> "$VARVE_DATA/forgotten.toml"
    done
    rc=0; just build 2>"$tmp/build.err" || rc=$?
    n="$(just sql -noheader -list -c "SELECT count(*) FROM sessions WHERE runtime = 'opencode';")"
    if [ "$rc" -ne 0 ] || [ "$n" != "0" ] || [ -d "$lake/messages/runtime=opencode" ]; then
      echo "FAIL: forgetting a runtime's last session should complete the build, got exit $rc and $n sessions" >&2; tail -5 "$tmp/build.err" >&2; fail=1
    fi
    mv "$tmp/opencode-mirror" "$VARVE_MIRROR/opencode"

    # Retention proofs over a source tree: a session deleted at the source stays queryable from its lines, the lake rebuilds from the retained lines alone, and forget removes a session's lines by id.
    echo "varve test: retention (source deleted, lake rebuilt from lines alone, forget removes a session)" >&2
    pr="$tmp/proof"; mkdir -p "$pr/data" "$pr/src/testproj"
    for f in attribution pricing; do cp "{{repo}}/adapters/$f.example.toml" "$pr/data/$f.toml"; done
    printf '[[row]]\nname = "claude-code"\nadapter = "claude_code.sql"\nsource = "%s"\ninclude = ["*.jsonl"]\n' "$pr/src" > "$pr/data/runtimes.toml"
    cp "{{repo}}/tests/fixtures/source/claude-code/testproj/session-scope.jsonl" "$pr/src/testproj/test-session-scope.jsonl"
    cp "{{repo}}/tests/fixtures/source/claude-code/testproj/session-2023.jsonl" "$pr/src/testproj/test-session-2023.jsonl"
    pr_env() { VARVE_DATA="$pr/data" VARVE_MIRROR="$pr/data/mirror" VARVE_LAKE="$pr/data/lake" "$@"; }
    pr_counts() { pr_env {{repo}}/bin/duck prc -noheader -list -c "SELECT (SELECT count(DISTINCT session_id) FROM sessions) || '/' || (SELECT count(*) FROM messages) || '/' || (SELECT count(*) FROM api_calls) || '/' || (SELECT count(*) FROM tool_calls);"; }
    pr_env {{repo}}/bin/sync 2>/dev/null
    if ! pr_env {{repo}}/bin/duck locked {{repo}}/bin/build 2>"$tmp/proof.err"; then echo "FAIL: the retention proof build failed" >&2; tail -5 "$tmp/proof.err" >&2; fail=1; fi
    c0="$(pr_counts)"

    # A uuid-shaped session id is the first forgotten row, so the view sniffs UUID; the build and its checks must still compare it to VARCHAR ids.
    uid="3f2b8c1e-5d4a-4e7b-9c6a-1a2b3c4d5e6f"
    sed "s/test-session-2023/$uid/g" "{{repo}}/tests/fixtures/source/claude-code/testproj/session-2023.jsonl" > "$pr/src/testproj/$uid.jsonl"
    pr_env {{repo}}/bin/sync 2>/dev/null
    if ! pr_env {{repo}}/bin/duck locked {{repo}}/bin/build 2>"$tmp/proof.err"; then echo "FAIL: the uuid session build failed" >&2; tail -5 "$tmp/proof.err" >&2; fail=1; fi
    n="$(pr_env {{repo}}/bin/duck prc -noheader -list -c "SELECT count(*) FROM sessions WHERE session_id = '$uid';")"
    if [ "$n" = "0" ]; then echo "FAIL: the uuid session never reached the lake" >&2; fail=1; fi
    if ! pr_env {{repo}}/bin/duck locked {{repo}}/bin/forget "$uid" 2>"$tmp/proof.err"; then echo "FAIL: forgetting a uuid session id failed" >&2; tail -5 "$tmp/proof.err" >&2; fail=1; fi
    n="$(pr_env {{repo}}/bin/duck prc -noheader -list -c "SELECT count(*) FROM sessions WHERE session_id = '$uid';")"
    if [ "$n" != "0" ]; then echo "FAIL: the forgotten uuid session is still in the lake: $n" >&2; fail=1; fi
    if [ "$(pr_counts)" != "$c0" ]; then echo "FAIL: forgetting the uuid session changed the counts to $(pr_counts), want $c0" >&2; fail=1; fi
    rm -f "$pr/src/testproj/$uid.jsonl"
    rm -rf "$pr/src"
    pr_env {{repo}}/bin/sync 2>/dev/null
    if [ -n "$(find "$pr/data/mirror" -name '*.jsonl' -print -quit)" ]; then echo "FAIL: the mirror holds a plain file" >&2; fail=1; fi
    if ! pr_env {{repo}}/bin/duck locked {{repo}}/bin/build 2>"$tmp/proof.err"; then echo "FAIL: a build after the source was deleted failed" >&2; tail -5 "$tmp/proof.err" >&2; fail=1; fi
    n="$(pr_env {{repo}}/bin/duck prc -noheader -list -c "SELECT count(*) FROM sessions WHERE session_id = 'test-session-scope';")"
    if [ "$n" != "1" ] || [ "$(pr_counts)" != "$c0" ]; then echo "FAIL: a session deleted at the source left the lake: $n, counts $(pr_counts) vs $c0" >&2; fail=1; fi
    rm -rf "$pr/data/lake" "$pr/data/lake.old"
    if ! pr_env {{repo}}/bin/duck locked {{repo}}/bin/build 2>"$tmp/proof.err"; then echo "FAIL: the lake did not rebuild from the retained lines alone" >&2; tail -5 "$tmp/proof.err" >&2; fail=1; fi
    if [ "$(pr_counts)" != "$c0" ] || [ "$c0" = "0/0/0/0" ]; then echo "FAIL: the rebuilt lake counts $(pr_counts), want $c0" >&2; fail=1; fi
    if ! pr_env {{repo}}/bin/duck locked {{repo}}/bin/forget test-session-scope 2>"$tmp/proof.err"; then echo "FAIL: forget did not complete" >&2; tail -5 "$tmp/proof.err" >&2; fail=1; fi
    pr_left() { pr_env {{repo}}/bin/duck prl -noheader -list -c "SELECT count(*) FROM read_parquet('$pr/data/mirror/claude-code/lines/*/*.parquet', hive_partitioning = false) WHERE contains(rel_path, '$1');"; }
    if [ "$(pr_left test-session-scope)" != "0" ]; then echo "FAIL: forget left the session's lines" >&2; fail=1; fi
    if [ "$(pr_left test-session-2023)" = "0" ]; then echo "FAIL: forget removed another session's lines" >&2; fail=1; fi
    if [ -n "$(find "$pr/data/state" -name 'unpack.*' -print -quit 2>/dev/null)" ]; then echo "FAIL: a build left an unpack directory" >&2; fail=1; fi

    # A real SQLite WAL, as the opencode adapter reads it: rows held only in the -wal of a live store reach the mirror as frames and read back through sqlite_scan on an unpacked copy, a clean close drops the -wal frame from the mirror, and the mirror's frames stay byte-identical across a read.
    echo "varve test: opencode store through a real WAL" >&2
    if ! command -v sqlite3 >/dev/null 2>&1; then
      echo "FAIL: the WAL test needs the sqlite3 command" >&2; fail=1
    else
      w="$tmp/wal"; mkdir -p "$w/data" "$w/src"
      printf '%s\n' '[[row]]' 'name = "oc"' 'adapter = "opencode.sql"' "source = \"$w/src\"" \
        'include = ["store.db", "store.db-wal"]' 'replace = ["store.db", "store.db-wal"]' > "$w/data/runtimes.toml"
      wal_sync() { VARVE_DATA="$w/data" VARVE_MIRROR="$w/mirror" {{repo}}/bin/sync 2>/dev/null; }
      wal_rows() {
        rm -rf "$w/unpack"; mkdir -p "$w/unpack"
        for z in store.db store.db-wal; do
          if [ -f "$w/mirror/oc/$z.zst" ]; then "$zstd" -q -d -c -- "$w/mirror/oc/$z.zst" > "$w/unpack/$z"; fi
        done
        {{repo}}/bin/duck walrows -noheader -list \
          -c "INSTALL sqlite; LOAD sqlite;" \
          -c "SELECT string_agg(id, ',' ORDER BY id) FROM sqlite_scan('$w/unpack/store.db', 'item');"
      }
      wal_sums() { cksum "$w/mirror/oc/store.db.zst"; if [ -s "$w/mirror/oc/store.db-wal.zst" ]; then cksum "$w/mirror/oc/store.db-wal.zst"; fi; }
      {
        printf '%s\n' 'PRAGMA journal_mode=WAL;' 'CREATE TABLE item(id TEXT);' "INSERT INTO item VALUES ('main-1');" \
          'PRAGMA wal_checkpoint(TRUNCATE);' 'PRAGMA wal_autocheckpoint=0;' "INSERT INTO item VALUES ('wal-1'), ('wal-2');"
        n=0; while [ ! -e "$w/release" ] && [ "$n" -lt 600 ]; do sleep 0.2; n=$((n + 1)); done
      } | sqlite3 "$w/src/store.db" > /dev/null &
      holder=$!
      n=0; while [ ! -s "$w/src/store.db-wal" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
      wal_sync
      if [ ! -s "$w/mirror/oc/store.db-wal.zst" ]; then
        echo "FAIL: the live store's -wal did not reach the mirror" >&2; fail=1
      fi
      sums0="$(wal_sums)"
      got="$(wal_rows)"
      if [ "$got" != "main-1,wal-1,wal-2" ]; then echo "FAIL: rows held only in the -wal did not read back, got: $got" >&2; fail=1; fi
      if [ "$(wal_sums)" != "$sums0" ]; then echo "FAIL: reading the live copy changed the mirror: before [$sums0] after [$(wal_sums)]" >&2; fail=1; fi

      touch "$w/release"; wait "$holder" || true
      if [ -s "$w/src/store.db-wal" ]; then echo "FAIL: a clean close left data in the source -wal" >&2; fail=1; fi
      wal_sync
      if [ -f "$w/mirror/oc/store.db-wal.zst" ] && [ -n "$("$zstd" -q -d -c -- "$w/mirror/oc/store.db-wal.zst" | head -c 1)" ]; then echo "FAIL: the mirror kept a -wal the source emptied" >&2; fail=1; fi
      sums0="$(wal_sums)"
      got="$(wal_rows)"
      if [ "$got" != "main-1,wal-1,wal-2" ]; then echo "FAIL: rows did not read back after a clean close, got: $got" >&2; fail=1; fi
      if [ "$(wal_sums)" != "$sums0" ]; then echo "FAIL: reading the closed copy changed the mirror: before [$sums0] after [$(wal_sums)] files [$(ls -l "$w/mirror/oc" | tr "\n" ";")]" >&2; fail=1; fi
    fi

    exit $fail
