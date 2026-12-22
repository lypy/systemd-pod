#!/usr/bin/env bash
# run-tlc.sh - SANY syntax/semantic checker and TLC model checker runner for systemd-pod TLA+ specs.
#
# Usage:
#   ./run-tlc.sh [options] <Spec.tla> <Config.cfg>
#   ./run-tlc.sh [options] <Spec.tla>              (uses <Spec>.cfg)
#   ./run-tlc.sh [options] --all                   (SANY on all *.tla, TLC on all *.cfg in target dir)
#
# Options:
#   --all                Check all *.tla (SANY) and run all *.cfg (TLC) in --dir (default: script dir)
#   --sany-only          Run SANY syntax/semantic checking only (skip TLC)
#   --dir <path>         Directory to scan in --all mode (default: directory containing run-tlc.sh)
#   --workers <N|auto>   Number of TLC workers (default: $TLC_WORKERS or "auto")
#   --heap <size>        JVM max heap size, e.g. 4g, 6g (default: $TLC_HEAP_MAX or "6g")
#   --heap-min <size>    JVM initial heap size (default: $TLC_HEAP_MIN or "512m")
#   --no-deadlock        Disable deadlock checking (passes -deadlock to TLC)
#   -deadlock            Alias for --no-deadlock
#   --deadlock           Explicitly enable deadlock checking (default; respects CHECK_DEADLOCK in .cfg)
#   --keep-states [dir]  Keep TLC states/ directory instead of using a cleaned temp metadir
#   --generate-te        Allow TLC to generate *_TTrace_* trace-exploration files on error
#   --                   Pass all remaining arguments directly to TLC (e.g. -- -coverage 1 -difftrace)
#   -h, --help           Show this help message
#
# Environment variables:
#   TLA2TOOLS_JAR         Path to tla2tools.jar (default: ~/.local/share/tla/tla2tools.jar)
#   COMMUNITY_MODULES_JAR Optional path to CommunityModules-deps.jar
#                         (default: ~/.local/share/tla/CommunityModules-deps.jar if present)
#   TLC_WORKERS           Default worker count (default: auto)
#   TLC_HEAP_MIN          Default JVM -Xms (default: 512m)
#   TLC_HEAP_MAX          Default JVM -Xmx (default: 6g)
#   TLC_DEADLOCK          Set to "false" or "0" to pass -deadlock by default
#   TLC_JAVA_OPTS         Extra JVM options (space-separated)
#   TLC_EXTRA_ARGS        Extra TLC CLI arguments (space-separated)
#
# Config-to-spec matching in --all mode (for <Name>.cfg):
#   1. Explicit header comment in .cfg:  \* SPEC: SomeSpec.tla
#   2. Exact basename match:             <Name>.tla
#   3. Longest '_'/'-' prefix match:     e.g. PodMesh_Safety.cfg -> PodMesh.tla, MC_Liveness.cfg -> MC.tla
#   4. Symbol match:                     unique *.tla defining the SPECIFICATION/INIT operator in .cfg
#   5. Fallback:                         MC.tla (for MC_*.cfg) or the sole *.tla in the directory

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

TLA2TOOLS_JAR="${TLA2TOOLS_JAR:-$HOME/.local/share/tla/tla2tools.jar}"
COMMUNITY_MODULES_JAR="${COMMUNITY_MODULES_JAR:-$HOME/.local/share/tla/CommunityModules-deps.jar}"
WORKERS="${TLC_WORKERS:-auto}"
HEAP_MIN="${TLC_HEAP_MIN:-512m}"
HEAP_MAX="${TLC_HEAP_MAX:-6g}"
DISABLE_DEADLOCK=0
if [[ "${TLC_DEADLOCK:-true}" == "false" || "${TLC_DEADLOCK:-true}" == "0" ]]; then
  DISABLE_DEADLOCK=1
fi

MODE=""
SANY_ONLY=0
TARGET_DIR="$SCRIPT_DIR"
KEEP_STATES=0
KEEP_STATES_DIR=""
NO_GENERATE_TE=1
POSITIONAL=()
EXTRA_TLC_ARGS=()

if [[ -n "${TLC_EXTRA_ARGS:-}" ]]; then
  # shellcheck disable=SC2206
  EXTRA_TLC_ARGS+=(${TLC_EXTRA_ARGS})
fi

usage() {
  sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all)
      MODE="all"
      shift
      ;;
    --sany-only)
      SANY_ONLY=1
      shift
      ;;
    --dir)
      [[ $# -ge 2 ]] || die "--dir requires a path argument"
      TARGET_DIR="$2"
      shift 2
      ;;
    --workers)
      [[ $# -ge 2 ]] || die "--workers requires an argument (e.g. auto or 4)"
      WORKERS="$2"
      shift 2
      ;;
    --heap)
      [[ $# -ge 2 ]] || die "--heap requires a size argument (e.g. 4g)"
      HEAP_MAX="$2"
      shift 2
      ;;
    --heap-min)
      [[ $# -ge 2 ]] || die "--heap-min requires a size argument (e.g. 512m)"
      HEAP_MIN="$2"
      shift 2
      ;;
    --no-deadlock|-deadlock)
      DISABLE_DEADLOCK=1
      shift
      ;;
    --deadlock)
      DISABLE_DEADLOCK=0
      shift
      ;;
    --keep-states)
      KEEP_STATES=1
      if [[ $# -ge 2 && "$2" != -* && "$2" != *.tla && "$2" != *.cfg ]]; then
        KEEP_STATES_DIR="$2"
        shift 2
      else
        shift
      fi
      ;;
    --generate-te)
      NO_GENERATE_TE=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      EXTRA_TLC_ARGS+=("$@")
      break
      ;;
    -*)
      die "Unknown option: $1 (use --help for usage, or -- to pass flags directly to TLC)"
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

# Locate Java and TLA+ jars
command -v java >/dev/null 2>&1 || die "java not found in PATH"

if [[ ! -f "$TLA2TOOLS_JAR" ]]; then
  if [[ -f "/usr/local/share/tla/tla2tools.jar" ]]; then
    TLA2TOOLS_JAR="/usr/local/share/tla/tla2tools.jar"
  else
    die "tla2tools.jar not found at '$TLA2TOOLS_JAR'. Set TLA2TOOLS_JAR or install it to ~/.local/share/tla/tla2tools.jar"
  fi
fi

CLASSPATH="$TLA2TOOLS_JAR"
if [[ -f "$COMMUNITY_MODULES_JAR" ]]; then
  CLASSPATH="${CLASSPATH}:${COMMUNITY_MODULES_JAR}"
fi

# JVM flags tuned for TLC throughput on multi-core Linux
JAVA_OPTS=("-XX:+UseParallelGC" "-Xms${HEAP_MIN}" "-Xmx${HEAP_MAX}")
if [[ -n "${TLC_JAVA_OPTS:-}" ]]; then
  # shellcheck disable=SC2206
  JAVA_OPTS+=(${TLC_JAVA_OPTS})
fi

# Temporary state directory management so git stays clean
TEMP_META_ROOT=""
cleanup() {
  if [[ -n "$TEMP_META_ROOT" && -d "$TEMP_META_ROOT" ]]; then
    rm -rf "$TEMP_META_ROOT"
  fi
}
trap cleanup EXIT INT TERM

resolve_file() {
  local input="$1"
  if [[ -f "$input" ]]; then
    realpath "$input"
  elif [[ -f "$TARGET_DIR/$input" ]]; then
    realpath "$TARGET_DIR/$input"
  else
    die "File not found: $input (also checked $TARGET_DIR/$input)"
  fi
}

run_sany() {
  local spec_path="$1"
  local spec_dir
  spec_dir="$(dirname -- "$spec_path")"
  echo ">>> [SANY] $(basename -- "$spec_path")"
  (
    cd -- "$spec_dir"
    java -DTLA-Library="${spec_dir}:${TARGET_DIR}" -cp "$CLASSPATH" tla2sany.SANY "$(basename -- "$spec_path")"
  )
}

run_tlc() {
  local spec_path="$1"
  local cfg_path="$2"
  local spec_dir spec_base cfg_base metadir
  spec_dir="$(dirname -- "$spec_path")"
  spec_base="$(basename -- "$spec_path")"
  cfg_base="$(basename -- "$cfg_path")"

  local tlc_args=(
    -workers "$WORKERS"
    -config "$cfg_path"
  )

  if [[ "$KEEP_STATES" -eq 1 ]]; then
    metadir="${KEEP_STATES_DIR:-$spec_dir/states}"
    mkdir -p "$metadir"
    tlc_args+=(-metadir "$metadir")
  else
    if [[ -z "$TEMP_META_ROOT" ]]; then
      TEMP_META_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/tlc-states-XXXXXX")"
    fi
    metadir="$(mktemp -d "$TEMP_META_ROOT/run-XXXXXX")"
    tlc_args+=(-cleanup -metadir "$metadir")
  fi

  if [[ "$DISABLE_DEADLOCK" -eq 1 ]]; then
    tlc_args+=(-deadlock)
  fi

  if [[ "$NO_GENERATE_TE" -eq 1 ]]; then
    tlc_args+=(-noGenerateSpecTE)
  fi

  if [[ ${#EXTRA_TLC_ARGS[@]} -gt 0 ]]; then
    tlc_args+=("${EXTRA_TLC_ARGS[@]}")
  fi

  echo ">>> [TLC]  ${spec_base} (config: ${cfg_base}, workers: ${WORKERS}, heap: ${HEAP_MAX}, deadlock: $((1 - DISABLE_DEADLOCK)))"
  (
    cd -- "$spec_dir"
    java "${JAVA_OPTS[@]}" -DTLA-Library="${spec_dir}:${TARGET_DIR}" -cp "$CLASSPATH" \
      tlc2.TLC "${tlc_args[@]}" "$spec_base"
  )
  local rc=$?

  # Clean per-run temp metadir immediately (TLC -cleanup leaves empty dir)
  if [[ "$KEEP_STATES" -eq 0 && -d "$metadir" ]]; then
    rm -rf "$metadir"
  fi
  return "$rc"
}

match_spec_for_cfg() {
  local cfg_path="$1"
  local dir base candidate prefix
  dir="$(dirname -- "$cfg_path")"
  base="$(basename -- "$cfg_path" .cfg)"

  # 1. Explicit header comment: \* SPEC: Foo.tla
  local explicit
  explicit="$(grep -m1 -E '^[[:space:]]*\\\*[[:space:]]*SPEC:[[:space:]]*[^[:space:]]+' "$cfg_path" \
    | sed -E 's/^[[:space:]]*\\\*[[:space:]]*SPEC:[[:space:]]*([^[:space:]]+).*/\1/' || true)"
  if [[ -n "$explicit" ]]; then
    if [[ -f "$dir/$explicit" ]]; then
      realpath "$dir/$explicit"
      return 0
    elif [[ -f "$explicit" ]]; then
      realpath "$explicit"
      return 0
    else
      die "Config '$cfg_path' specifies SPEC '$explicit', but file does not exist"
    fi
  fi

  # 2. Exact match: <Name>.cfg -> <Name>.tla
  if [[ -f "$dir/${base}.tla" ]]; then
    realpath "$dir/${base}.tla"
    return 0
  fi

  # 3. Progressive prefix strip on '_' or '-' (e.g. PodMesh_Safety -> PodMesh.tla, MC_Safety -> MC.tla)
  prefix="$base"
  while [[ "$prefix" == *_* || "$prefix" == *-* ]]; do
    prefix="${prefix%[_-]*}"
    if [[ -n "$prefix" && -f "$dir/${prefix}.tla" ]]; then
      realpath "$dir/${prefix}.tla"
      return 0
    fi
  done

  # Collect non-TTrace *.tla files in dir
  local tla_files=()
  local f
  for f in "$dir"/*.tla; do
    [[ -f "$f" ]] || continue
    [[ "$(basename -- "$f")" == *_TTrace_* ]] && continue
    tla_files+=("$f")
  done

  # 4. Match unique *.tla defining the SPECIFICATION or INIT operator from the .cfg
  local sym
  sym="$(grep -m1 -E '^[[:space:]]*(SPECIFICATION|INIT)[[:space:]]+[A-Za-z0-9_]+' "$cfg_path" \
    | awk '{print $2}' || true)"
  if [[ -n "$sym" && ${#tla_files[@]} -gt 0 ]]; then
    local matches=()
    for f in "${tla_files[@]}"; do
      if grep -q -E "^[[:space:]]*${sym}[[:space:]]*==" "$f"; then
        matches+=("$f")
      fi
    done
    if [[ ${#matches[@]} -eq 1 ]]; then
      realpath "${matches[0]}"
      return 0
    fi
  fi

  # 5. Fallback: MC.tla for MC_* configs, or sole *.tla in directory
  if [[ "$base" == MC_* || "$base" == MC-* ]] && [[ -f "$dir/MC.tla" ]]; then
    realpath "$dir/MC.tla"
    return 0
  fi
  if [[ ${#tla_files[@]} -eq 1 ]]; then
    realpath "${tla_files[0]}"
    return 0
  fi

  die "Cannot match config '$(basename -- "$cfg_path")' to a .tla spec in '$dir'. Rename as <Spec>_<Variant>.cfg, add '\\* SPEC: <Spec>.tla' to the .cfg, or invoke with explicit <Spec.tla> <Config.cfg>."
}

# Validate arguments and dispatch
TARGET_DIR="$(realpath "$TARGET_DIR")"

if [[ "$MODE" == "all" ]]; then
  [[ ${#POSITIONAL[@]} -eq 0 ]] || die "Do not pass positional arguments together with --all"

  shopt -s nullglob
  TLA_FILES=()
  for f in "$TARGET_DIR"/*.tla; do
    [[ "$(basename -- "$f")" == *_TTrace_* ]] && continue
    TLA_FILES+=("$f")
  done
  CFG_FILES=("$TARGET_DIR"/*.cfg)
  shopt -u nullglob

  [[ ${#TLA_FILES[@]} -gt 0 ]] || die "No *.tla files found in $TARGET_DIR"

  echo "=== SANY check (${#TLA_FILES[@]} spec(s) in $TARGET_DIR) ==="
  for spec in "${TLA_FILES[@]}"; do
    run_sany "$spec"
  done

  if [[ "$SANY_ONLY" -eq 1 ]]; then
    echo "=== SANY-only check passed (${#TLA_FILES[@]} spec(s)) ==="
    exit 0
  fi

  [[ ${#CFG_FILES[@]} -gt 0 ]] || die "No *.cfg files found in $TARGET_DIR"

  echo "=== TLC model check (${#CFG_FILES[@]} config(s) in $TARGET_DIR) ==="
  for cfg in "${CFG_FILES[@]}"; do
    spec="$(match_spec_for_cfg "$cfg")"
    run_tlc "$spec" "$cfg"
  done

  echo "=== ALL CHECKS PASSED (${#TLA_FILES[@]} SANY, ${#CFG_FILES[@]} TLC) ==="
  exit 0
fi

# Explicit spec/config mode
if [[ ${#POSITIONAL[@]} -eq 0 ]]; then
  usage
  exit 2
elif [[ ${#POSITIONAL[@]} -eq 1 ]]; then
  SPEC_FILE="$(resolve_file "${POSITIONAL[0]}")"
  run_sany "$SPEC_FILE"
  if [[ "$SANY_ONLY" -eq 1 ]]; then
    exit 0
  fi
  CFG_DEFAULT="${SPEC_FILE%.tla}.cfg"
  [[ -f "$CFG_DEFAULT" ]] || die "Default config not found: $CFG_DEFAULT (pass explicit <Config.cfg> or --sany-only)"
  run_tlc "$SPEC_FILE" "$CFG_DEFAULT"
elif [[ ${#POSITIONAL[@]} -eq 2 ]]; then
  SPEC_FILE="$(resolve_file "${POSITIONAL[0]}")"
  CFG_FILE="$(resolve_file "${POSITIONAL[1]}")"
  run_sany "$SPEC_FILE"
  if [[ "$SANY_ONLY" -eq 1 ]]; then
    exit 0
  fi
  run_tlc "$SPEC_FILE" "$CFG_FILE"
else
  die "Expected at most 2 positional arguments (<Spec.tla> [Config.cfg]), got ${#POSITIONAL[@]}"
fi
