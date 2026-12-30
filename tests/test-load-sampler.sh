#!/usr/bin/env bash
# test-load-sampler.sh — checks for the machine-load sampler (DefDiff-bench#2).
#
# Usage: bash tests/test-load-sampler.sh     (needs Rscript + jsonlite; under a minute)
#
# Runs on macOS and Linux without the real DefDiff package: the load tools are stub commands
# placed first on PATH, and the harness loads stub R packages from a temporary library.

set -u

cd "$(dirname "$0")/.." || exit 1
TMP=$(mktemp -d) || exit 1
trap 'pkill -f "sampler.sh .*$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
FAILED=0

ok() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok   - $what"; else echo "FAIL - $what"; FAILED=1; fi
}

# <jsonl or run-log> <R expression on x>; x is the parsed file (a list of lines for .jsonl).
json_check() {
  Rscript -e 'a <- commandArgs(TRUE)
    p <- function(s) jsonlite::fromJSON(s, simplifyVector = FALSE)
    x <- if (grepl("jsonl$", a[1])) lapply(readLines(a[1]), p) else p(a[1])
    ok <- isTRUE(eval(parse(text = a[2])))
    if (!ok) str(if (is.null(x$meta)) x[[1]] else x$meta$load$summary)
    quit(status = !ok)' "$1" "$2"
}

# Poll for up to 6 s: a stopped sampler ends after its current sleep.
no_sampler_left() { # <pattern in the sampler's command line>
  local i
  for i in 1 2 3 4 5 6; do
    pgrep -f "$1" >/dev/null || return 0
    sleep 1
  done
  ! pgrep -f "$1" >/dev/null
}

# --- Stub load tools ----------------------------------------------------------

mkdir -p "$TMP/tools" "$TMP/no-tools" "$TMP/no-sysctl"
cat > "$TMP/tools/sysctl" <<'EOF'
#!/bin/sh
case "$2" in
  hw.pagesize) echo 16384 ;;
  vm.loadavg)  echo "{ 1.50 2.50 3.50 }" ;;
  *) exit 1 ;;
esac
EOF
cat > "$TMP/tools/vm_stat" <<'EOF'
#!/bin/sh
echo "Mach Virtual Memory Statistics: (page size of 16384 bytes)"
echo "Pages free:                               640."
echo "Pages active:                            1280."
echo "Pages wired down:                        1920."
echo "Pages occupied by compressor:            2560."
EOF
printf '#!/bin/sh\necho " CPU_Speed_Limit \t= 80"\n' > "$TMP/tools/pmset"
for t in sysctl vm_stat pmset; do printf '#!/bin/sh\nexit 127\n' > "$TMP/no-tools/$t"; done
# Keep the harness runs short: no PyTorch / JAX.
for d in tools no-tools; do printf '#!/bin/sh\nexit 1\n' > "$TMP/$d/python3"; done
cp "$TMP/tools/vm_stat" "$TMP/tools/pmset" "$TMP/no-tools/sysctl" "$TMP/no-sysctl/"
chmod +x "$TMP"/tools/* "$TMP"/no-tools/* "$TMP"/no-sysctl/*

# --- sampler.sh on its own ----------------------------------------------------

sample() { # <tool dir> <output>: sample for about 2 s, then stop
  PATH="$1:$PATH" bash sampler.sh "$2" 1 & local pid=$!
  sleep 2; kill "$pid"; wait "$pid"
}

sample "$TMP/tools" "$TMP/numbers.jsonl"
ok "readings are recorded as numbers" json_check "$TMP/numbers.jsonl" \
  'identical(unlist(x[[1]][-1]), c(loadavg_1m = 1.5, loadavg_5m = 2.5, loadavg_15m = 3.5,
     free_mb = 10, active_mb = 20, wired_mb = 30, compressed_mb = 40, cpu_speed_limit = 80))'

sample "$TMP/no-tools" "$TMP/nulls.jsonl"
ok "readings of unavailable tools are null, not 0" json_check "$TMP/nulls.jsonl" \
  'length(x[[1]]) == 9L && all(vapply(x[[1]][-1], is.null, NA))'

sample "$TMP/no-sysctl" "$TMP/no-sysctl.jsonl"
ok "memory is null when the page size is unknown" json_check "$TMP/no-sysctl.jsonl" \
  'is.null(x[[1]]$free_mb) && is.null(x[[1]]$compressed_mb) && x[[1]]$cpu_speed_limit == 80'

sleep 1 & parent=$!
bash sampler.sh "$TMP/orphan.jsonl" 1 "$parent" &
wait "$parent"
ok "the sampler ends when its parent process is gone" no_sampler_left "$TMP/orphan.jsonl"

# --- The harness with stub packages -------------------------------------------

# One stub source under three names: DefDiff (macOS only), and numDeriv + bench to keep the grid
# short. bench has no mark(), so the harness times with its own fallback.
mkdir -p "$TMP/lib"
for p in DefDiff numDeriv bench; do
  mkdir -p "$TMP/src/$p/R"
  printf 'Package: %s\nVersion: 0.0.1\nTitle: Stub\nDescription: Stub.\nLicense: MIT\n' "$p" \
    > "$TMP/src/$p/DESCRIPTION"
  echo 'export(grad, hessian)' > "$TMP/src/$p/NAMESPACE"
  cat > "$TMP/src/$p/R/stub.R" <<'EOF'
grad <- hessian <- function(f) {
  Sys.sleep(0.5)
  if (nzchar(Sys.getenv("STUB_FAIL"))) { Sys.sleep(1); stop("stub failure in the grid") }
  function(v) v
}
grad.default <- hessian.default <- function(f, v) v
EOF
done
R CMD INSTALL --library="$TMP/lib" "$TMP"/src/* > "$TMP/install.txt" 2>&1 ||
  { cat "$TMP/install.txt"; exit 1; }

# <name> <tool dir> [Rscript arguments, default: the harness script]
# The run's temp files go to $TMP/<name>, its log to $TMP/<name>-out.
harness() {
  local name="$1" tools="$2"; shift 2
  [ $# -gt 0 ] || set -- run-community-benchmark.R
  mkdir -p "$TMP/$name"
  TMPDIR="$TMP/$name" PATH="$tools:$PATH" R_LIBS="$TMP/lib${R_LIBS:+:$R_LIBS}" \
    Rscript "$@" --quick --reps 5 --out "$TMP/$name-out" > "$TMP/$name.txt" 2>&1
}

ok "the harness completes" harness run "$TMP/tools"
ok "no sampler is left after a normal run" no_sampler_left "sampler.sh .*$TMP/run/"
ok "the run-log has the load readings" json_check "$(echo "$TMP"/run-out/*.json)" \
  'length(x$meta$load$samples) >= 1L && x$meta$load$summary$loadavg_1m_median == 1.5 &&
     x$meta$load$summary$free_mb_min == 10 && x$meta$load$summary$throttled_ever'

# Here the R session outlives the run, so the sampler cannot end because its parent is gone: only
# the kill by PID stops it. pgrep returns 1 when nothing matches.
ok "the run stops its sampler and deletes the temp file" harness live "$TMP/tools" -e '
  source("run-community-benchmark.R")
  Sys.sleep(4)
  pattern <- paste0("sampler[.]sh .*", basename(load_tmp))
  left <- system2("pgrep", c("-f", shQuote(pattern)), stdout = FALSE)
  quit(status = left != 1L || file.exists(load_tmp))'

ok "the harness completes without the load tools" harness bare "$TMP/no-tools"
ok "unavailable readings are null in the run-log" json_check "$(echo "$TMP"/bare-out/*.json)" \
  'all(vapply(x$meta$load$samples[[1]][-1], is.null, NA)) &&
     is.null(x$meta$load$summary$loadavg_1m_median) && is.null(x$meta$load$summary$free_mb_min) &&
     !x$meta$load$summary$throttled_ever && x$meta$load$summary$n_samples >= 1L'

STUB_FAIL=1 harness broken "$TMP/tools"
ok "the failing run stopped in the grid" grep -q "stub failure in the grid" "$TMP/broken.txt"
ok "no sampler is left after a run that fails" no_sampler_left "sampler.sh .*$TMP/broken/"

exit "$FAILED"
