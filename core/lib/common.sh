#!/usr/bin/env bash
# Shared library for infra-host-modules (module installer & module scripts).
# Source this file; do not execute directly.

# --- Paths ---
_CORE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_REPO_ROOT="$(cd "${_CORE_LIB_DIR}/../.." && pwd)"
INFRA_CORE_DIR="${INFRA_REPO_ROOT}/core"
INFRA_MODULES_DIR="${INFRA_REPO_ROOT}/modules"

INFRA_LOCAL_ROOT="${INFRA_LOCAL_ROOT:-${HOME}/.local/infra}"
INFRA_VARCACHE_DIR="${INFRA_LOCAL_ROOT}/varcache"
INFRA_LOCAL_MODULES_DIR="${INFRA_LOCAL_ROOT}/modules"

infra_module_dir()          { printf '%s/%s\n' "$INFRA_MODULES_DIR" "$1"; }
infra_module_local_dir()    { printf '%s/%s\n' "$INFRA_LOCAL_MODULES_DIR" "$1"; }
infra_module_config_dir()   { printf '%s/%s/config\n' "$INFRA_LOCAL_MODULES_DIR" "$1"; }
infra_module_build_dir()    { printf '%s/%s/build\n' "$INFRA_LOCAL_MODULES_DIR" "$1"; }
infra_module_varcache()     { printf '%s/%s.env\n' "$INFRA_VARCACHE_DIR" "$1"; }
infra_global_varcache()     { printf '%s/global.env\n' "$INFRA_VARCACHE_DIR"; }

# --- Logging (always writes to stderr so stdout stays clean for command substitution) ---
if [[ -t 2 ]]; then
    _C_RESET=$'\033[0m'
    _C_BOLD=$'\033[1m'
    _C_BLUE=$'\033[34m'
    _C_GREEN=$'\033[32m'
    _C_YELLOW=$'\033[33m'
    _C_RED=$'\033[31m'
    _C_CYAN=$'\033[36m'
else
    _C_RESET="" _C_BOLD="" _C_BLUE="" _C_GREEN="" _C_YELLOW="" _C_RED="" _C_CYAN=""
fi

log_section() { printf '\n%s%s==> %s%s\n' "$_C_BOLD" "$_C_CYAN" "$*" "$_C_RESET" >&2; }
log_info()    { printf '%s[INFO]%s %s\n' "$_C_BLUE" "$_C_RESET" "$*" >&2; }
log_ok()      { printf '%s[OK]%s   %s\n' "$_C_GREEN" "$_C_RESET" "$*" >&2; }
log_warn()    { printf '%s[WARN]%s %s\n' "$_C_YELLOW" "$_C_RESET" "$*" >&2; }
log_error()   { printf '%s[ERR]%s  %s\n' "$_C_RED" "$_C_RESET" "$*" >&2; }

# --- Checks & Control ---
require_commands() {
    local missing=()
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        log_error "Missing required command(s): ${missing[*]}"
        return 1
    fi
}

require_files() {
    local missing=()
    local f
    for f in "$@"; do
        if [[ ! -f "$f" ]]; then
            missing+=("$f")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        log_error "Missing required file(s): ${missing[*]}"
        return 1
    fi
}

retry_cmd() {
    local max_attempts="$1"
    local delay="$2"
    shift 2
    local attempt=1
    while true; do
        if "$@"; then
            return 0
        fi
        if (( attempt >= max_attempts )); then
            log_error "Command failed after ${max_attempts} attempt(s): $*"
            return 1
        fi
        log_warn "Attempt ${attempt}/${max_attempts} failed; retrying in ${delay}s..."
        sleep "$delay"
        (( attempt++ ))
    done
}

# --- Prompts (write prompts to stderr; return answers via stdout or exit code) ---
prompt_confirm() {
    local msg="$1"
    local default="${2:-n}" # y or n
    if [[ "${INFRA_AUTO_CONFIRM:-0}" == "1" ]]; then
        log_info "Auto-confirming: ${msg}"
        return 0
    fi
    local hint="[y/N]"
    [[ "$default" == "y" || "$default" == "Y" ]] && hint="[Y/n]"
    local reply=""
    printf '%s %s ' "$msg" "$hint" >&2
    if ! IFS= read -r reply; then
        reply=""
    fi
    reply="${reply:-$default}"
    [[ "$reply" =~ ^[Yy]$ ]]
}

prompt_var() {
    local prompt_text="$1"
    local default_val="${2:-}"
    local reply=""
    if [[ -n "$default_val" ]]; then
        printf '%s [%s]: ' "$prompt_text" "$default_val" >&2
    else
        printf '%s: ' "$prompt_text" >&2
    fi
    IFS= read -r reply || true
    printf '%s\n' "${reply:-$default_val}"
}

prompt_select() {
    local title="$1"
    shift
    local options=("$@")
    local i
    printf '%s\n' "$title" >&2
    for i in "${!options[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${options[$i]}" >&2
    done
    local choice=""
    while true; do
        printf 'Select [1-%d]: ' "${#options[@]}" >&2
        if ! IFS= read -r choice; then
            return 1
        fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
            printf '%s\n' "${options[$((choice - 1))]}"
            return 0
        fi
        log_warn "Invalid selection: ${choice}"
    done
}

# --- Safe .env Serialization & Parsing ---
shell_single_quote() {
    local val="$1"
    printf "'%s'" "${val//\'/\'\\\'\'}"
}

# Extract declared KEY names in file order from a .env file.
list_env_keys() {
    local env_file="$1"
    [[ -f "$env_file" ]] || return 0
    grep -oE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$env_file" \
        | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//; s/=$//' \
        | awk '!seen[$0]++'
}

# Load KEY=VALUE entries from an env file into a Bash associative array (by name).
load_env_into_assoc() {
    local env_file="$1"
    local -n _target_map="$2"
    [[ -f "$env_file" ]] || return 0

    local keys=()
    mapfile -t keys < <(list_env_keys "$env_file")
    (( ${#keys[@]} == 0 )) && return 0

    local k v
    while IFS= read -r -d '' k && IFS= read -r -d '' v; do
        _target_map["$k"]="$v"
    done < <(
        env -i PATH="$PATH" bash -c '
            set -euo pipefail
            # shellcheck disable=SC1090
            source "$1"
            shift
            for key in "$@"; do
                if [[ -v "$key" ]]; then
                    printf "%s\0%s\0" "$key" "${!key}"
                fi
            done
        ' _ "$env_file" "${keys[@]}"
    )
}

# Write associative array entries in a given key order to an env file safely.
save_env_from_assoc() {
    local env_file="$1"
    local -n _source_map="$2"
    local -n _key_order="$3"
    local header="${4:-# Generated varcache - do not commit to git}"

    mkdir -p "$(dirname "$env_file")"
    local tmp_file
    tmp_file="$(mktemp "${env_file}.tmp.XXXXXX")"
    {
        printf '%s\n' "$header"
        local k
        for k in "${_key_order[@]}"; do
            if [[ -v "_source_map[$k]" ]]; then
                printf '%s=%s\n' "$k" "$(shell_single_quote "${_source_map[$k]}")"
            fi
        done
    } > "$tmp_file"
    mv "$tmp_file" "$env_file"
}

# Load resolved variables for a module into an associative array and ordered key list,
# strictly from host varcache (global.env -> <module>.env).
# Fails if the module varcache does not exist yet.
infra_load_module_varcache() {
    local module_name="$1"
    local -n _out_map="$2"
    local -n _out_keys="$3"

    local global_cache module_cache
    global_cache="$(infra_global_varcache)"
    module_cache="$(infra_module_varcache "$module_name")"

    if [[ ! -f "$module_cache" ]]; then
        log_error "Module varcache not found: ${module_cache}"
        log_info "Run configure from inside $(infra_module_dir "$module_name"): ../../core/module-configure.sh"
        return 1
    fi

    declare -A _seen=()
    _out_keys=()

    if [[ -f "$global_cache" ]]; then
        load_env_into_assoc "$global_cache" _out_map
        local k
        while IFS= read -r k; do
            [[ -n "$k" && -z "${_seen[$k]:-}" ]] || continue
            _seen["$k"]=1
            _out_keys+=("$k")
        done < <(list_env_keys "$global_cache")
    fi

    load_env_into_assoc "$module_cache" _out_map
    local k
    while IFS= read -r k; do
        [[ -n "$k" && -z "${_seen[$k]:-}" ]] || continue
        _seen["$k"]=1
        _out_keys+=("$k")
    done < <(list_env_keys "$module_cache")
}

# --- Targeted Template Rendering ---
# Substitutes ONLY the explicitly listed variables (${VAR}), preserving all others (e.g. ${RUNTIME_*}).
# Uses envsubst if available, falling back to python3.
render_template() {
    local src="$1"
    local dst="$2"
    shift 2
    local vars=("$@")

    mkdir -p "$(dirname "$dst")"

    if (( ${#vars[@]} == 0 )); then
        cp -p "$src" "$dst"
        return 0
    fi

    if command -v envsubst >/dev/null 2>&1; then
        local allowlist=""
        local v
        for v in "${vars[@]}"; do
            allowlist+="\${${v}} "
        done
        envsubst "$allowlist" < "$src" > "$dst"
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$src" "$dst" "${vars[@]}" <<'PYEOF'
import os, re, sys

src, dst = sys.argv[1], sys.argv[2]
allowed = set(sys.argv[3:])

with open(src, "r", encoding="utf-8") as f:
    content = f.read()

def repl(match):
    name = match.group(1)
    if name in allowed:
        return os.environ.get(name, "")
    return match.group(0)

rendered = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}", repl, content)
with open(dst, "w", encoding="utf-8") as f:
    f.write(rendered)
PYEOF
    else
        log_error "Neither 'envsubst' nor 'python3' is available to render templates."
        return 1
    fi

    chmod --reference="$src" "$dst" 2>/dev/null || true
}
