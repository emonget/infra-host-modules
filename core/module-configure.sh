#!/usr/bin/env bash
# Simple module configurator: run from inside a module directory (e.g. modules/rock-arch-build/).
# Resolves variables from defaults.env + templates/*.tmpl (excluding RUNTIME_*)
# and updates host varcache (~/.local/infra/varcache/{global.env,<module>.env}).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
    cat <<EOF
Usage: (from inside a module directory)
       ../../core/$(basename "$0") [options]
       ../../core/$(basename "$0") --global [options]

Configure the current module's varcache from its defaults.env and templates/*.tmpl.

Options:
  --global           Configure host-wide shared variables in varcache/global.env
  --diff             Read-only: show customized, new, and orphaned variables vs defaults
  --keep-cached      Reuse cached varcache values without prompting (only prompt for new vars)
  --use-defaults     Non-interactive: accept cached values or defaults without prompting
  -h, --help         Show this help message

Environment:
  INFRA_LOCAL_ROOT   Host local state directory (default: ~/.local/infra)
EOF
}

discover_template_vars() {
    local templates_dir="$1"
    [[ -d "$templates_dir" ]] || return 0
    find "$templates_dir" -type f -name '*.tmpl' -print0 \
        | xargs -0 -r grep -ohE '\$\{[A-Z][A-Z0-9_]*\}' 2>/dev/null \
        | tr -d '${}' \
        | grep -v '^RUNTIME_' \
        | awk '!seen[$0]++' || true
}

configure_global_only() {
    local global_defaults_file="${INFRA_CORE_DIR}/global.defaults.env"
    local global_varcache
    global_varcache="$(infra_global_varcache)"

    log_section "Configuring host-wide shared variables"
    log_info "Defaults: ${global_defaults_file}"
    log_info "Varcache: ${global_varcache}"

    declare -A GLOBAL_DEFAULTS=()
    declare -A GLOBAL_CACHED=()
    load_env_into_assoc "$global_defaults_file" GLOBAL_DEFAULTS
    load_env_into_assoc "$global_varcache" GLOBAL_CACHED

    declare -A SEEN=()
    local ordered=()
    local k
    while IFS= read -r k; do
        [[ -n "$k" && -z "${SEEN[$k]:-}" ]] || continue
        SEEN["$k"]=1
        ordered+=("$k")
    done < <(list_env_keys "$global_defaults_file")
    while IFS= read -r k; do
        [[ -n "$k" && -z "${SEEN[$k]:-}" ]] || continue
        SEEN["$k"]=1
        ordered+=("$k")
    done < <(list_env_keys "$global_varcache")

    declare -A GLOBAL_OUT=()
    if (( SHOW_DIFF == 1 )); then
        local customized=0 missing=0 orphaned=0 unchanged=0
        for var in "${ordered[@]}"; do
            if [[ ! -v "GLOBAL_DEFAULTS[$var]" && -v "GLOBAL_CACHED[$var]" ]]; then
                printf '  - %s = %s (not in global.defaults.env)\n' "$var" "$(shell_single_quote "${GLOBAL_CACHED[$var]}")"
                (( ++orphaned ))
            elif [[ ! -v "GLOBAL_CACHED[$var]" ]]; then
                printf '  + %s = %s (new, not yet cached)\n' "$var" "$(shell_single_quote "${GLOBAL_DEFAULTS[$var]}")"
                (( ++missing ))
            elif [[ "${GLOBAL_CACHED[$var]}" != "${GLOBAL_DEFAULTS[$var]}" ]]; then
                printf '  ~ %s\n      default: %s\n      cached : %s\n' \
                    "$var" "$(shell_single_quote "${GLOBAL_DEFAULTS[$var]}")" "$(shell_single_quote "${GLOBAL_CACHED[$var]}")"
                (( ++customized ))
            else
                (( ++unchanged ))
            fi
        done
        log_info "Summary: ${customized} customized, ${missing} new, ${orphaned} extra, ${unchanged} matching defaults."
        return 0
    fi

    if (( USE_DEFAULTS == 0 )); then
        log_info "Press Enter to accept the shown value, type a new value to override, or '-' to clear."
    fi

    local var has_cached proposed origin hint final_val label reply
    for var in "${ordered[@]}"; do
        has_cached=0
        proposed=""
        origin="unset"
        hint=""
        if [[ -v "GLOBAL_CACHED[$var]" ]]; then
            has_cached=1
            proposed="${GLOBAL_CACHED[$var]}"
            origin="host-cached"
            if [[ -v "GLOBAL_DEFAULTS[$var]" && "${GLOBAL_DEFAULTS[$var]}" != "$proposed" ]]; then
                hint="default: ${GLOBAL_DEFAULTS[$var]}"
            fi
        elif [[ -v "GLOBAL_DEFAULTS[$var]" ]]; then
            proposed="${GLOBAL_DEFAULTS[$var]}"
            origin="host-default"
        fi

        final_val="$proposed"
        if (( USE_DEFAULTS == 1 )); then
            log_info "  ${var} = '${final_val}' (${origin})"
        elif (( KEEP_CACHED == 1 && has_cached == 1 )); then
            log_info "  ${var} = '${final_val}' (${origin}, kept)"
        else
            label="${var} [${origin}: ${proposed}]"
            [[ -n "$hint" ]] && label="${var} [${origin}: ${proposed} | ${hint}]"
            printf '  %s: ' "$label" >&2
            reply=""
            IFS= read -r reply || true
            if [[ "$reply" == "-" ]]; then
                final_val=""
            elif [[ -n "$reply" ]]; then
                final_val="$reply"
            fi
        fi
        GLOBAL_OUT["$var"]="$final_val"
    done

    save_env_from_assoc "$global_varcache" GLOBAL_OUT ordered \
        "# Host-wide shared varcache (managed by core/module-configure.sh --global)"
    log_ok "Saved host-wide varcache: ${global_varcache}"
}

# --- Argument Parsing ---
GLOBAL_ONLY=0
SHOW_DIFF=0
KEEP_CACHED=0
USE_DEFAULTS=0

while (( $# > 0 )); do
    case "$1" in
        --global)       GLOBAL_ONLY=1 ;;
        --diff)         SHOW_DIFF=1 ;;
        --keep-cached)  KEEP_CACHED=1 ;;
        --use-defaults) USE_DEFAULTS=1 ;;
        -h|--help)      usage; exit 0 ;;
        *)
            log_error "Unknown argument: $1"
            usage >&2
            exit 1
            ;;
    esac
    shift
done

if (( GLOBAL_ONLY == 1 )); then
    configure_global_only
    exit 0
fi

# Detect current module from working directory
MODULE_DIR="$(pwd)"
MODULE_NAME="$(basename "$MODULE_DIR")"
TEMPLATES_DIR="${MODULE_DIR}/templates"
DEFAULTS_FILE="${MODULE_DIR}/defaults.env"

if [[ ! -f "$DEFAULTS_FILE" && ! -d "$TEMPLATES_DIR" ]]; then
    log_error "Run this command from inside a module directory (missing defaults.env and templates/ in ${MODULE_DIR})."
    exit 1
fi

GLOBAL_DEFAULTS_FILE="${INFRA_CORE_DIR}/global.defaults.env"
MODULE_VARCACHE="$(infra_module_varcache "$MODULE_NAME")"
GLOBAL_VARCACHE="$(infra_global_varcache)"

log_section "Configuring module: ${MODULE_NAME}"
log_info "Module dir: ${MODULE_DIR}"
log_info "Varcache  : ${MODULE_VARCACHE}"

# 1. Load defaults and existing varcaches
declare -A GLOBAL_DEFAULTS=()
declare -A MODULE_DEFAULTS=()
declare -A GLOBAL_CACHED=()
declare -A MODULE_CACHED=()

load_env_into_assoc "$GLOBAL_DEFAULTS_FILE" GLOBAL_DEFAULTS
load_env_into_assoc "$DEFAULTS_FILE" MODULE_DEFAULTS
load_env_into_assoc "$GLOBAL_VARCACHE" GLOBAL_CACHED
load_env_into_assoc "$MODULE_VARCACHE" MODULE_CACHED

# 2. Build ordered list of variables (defaults.env order first, then any extra template vars)
declare -A SEEN_VARS=()
ORDERED_VARS=()

while IFS= read -r k; do
    [[ -n "$k" && -z "${SEEN_VARS[$k]:-}" ]] || continue
    SEEN_VARS["$k"]=1
    ORDERED_VARS+=("$k")
done < <(list_env_keys "$DEFAULTS_FILE")

while IFS= read -r k; do
    [[ -n "$k" && -z "${SEEN_VARS[$k]:-}" ]] || continue
    SEEN_VARS["$k"]=1
    ORDERED_VARS+=("$k")
done < <(discover_template_vars "$TEMPLATES_DIR")

# 3. Collect orphaned keys in module varcache
orphans=()
if [[ -f "$MODULE_VARCACHE" ]]; then
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        [[ -z "${SEEN_VARS[$k]:-}" ]] && orphans+=("$k")
    done < <(list_env_keys "$MODULE_VARCACHE")
fi

# Read-only --diff mode
if (( SHOW_DIFF == 1 )); then
    log_section "Varcache diff for '${MODULE_NAME}'"
    if [[ ! -f "$MODULE_VARCACHE" ]]; then
        log_warn "Module varcache does not exist yet: ${MODULE_VARCACHE}"
    fi

    customized=0
    missing=0
    unchanged=0

    for var in "${ORDERED_VARS[@]}"; do
        is_host_var=0
        if [[ -z "${MODULE_DEFAULTS[$var]+x}" ]] && { [[ -v "GLOBAL_DEFAULTS[$var]" ]] || [[ -v "GLOBAL_CACHED[$var]" ]]; }; then
            is_host_var=1
        fi

        if (( is_host_var == 1 )); then
            if [[ -v "MODULE_CACHED[$var]" ]]; then
                printf '  ~ %s (module override of host-wide var)\n      host    : %s\n      override: %s\n' \
                    "$var" \
                    "$(shell_single_quote "${GLOBAL_CACHED[$var]:-${GLOBAL_DEFAULTS[$var]:-}}")" \
                    "$(shell_single_quote "${MODULE_CACHED[$var]}")"
                (( ++customized ))
            elif [[ ! -v "GLOBAL_CACHED[$var]" ]]; then
                printf '  + %s = %s (host-wide, not yet cached)\n' \
                    "$var" "$(shell_single_quote "${GLOBAL_DEFAULTS[$var]:-}")"
                (( ++missing ))
            elif [[ -v "GLOBAL_DEFAULTS[$var]" && "${GLOBAL_CACHED[$var]}" != "${GLOBAL_DEFAULTS[$var]}" ]]; then
                printf '  ~ %s (inherited from host-wide varcache)\n      default : %s\n      host    : %s\n' \
                    "$var" \
                    "$(shell_single_quote "${GLOBAL_DEFAULTS[$var]}")" \
                    "$(shell_single_quote "${GLOBAL_CACHED[$var]}")"
                (( ++customized ))
            else
                (( ++unchanged ))
            fi
        else
            if [[ ! -v "MODULE_CACHED[$var]" ]]; then
                printf '  + %s = %s (new, not yet cached)\n' \
                    "$var" "$(shell_single_quote "${MODULE_DEFAULTS[$var]:-}")"
                (( ++missing ))
            elif [[ ! -v "MODULE_DEFAULTS[$var]" || "${MODULE_CACHED[$var]}" != "${MODULE_DEFAULTS[$var]}" ]]; then
                printf '  ~ %s\n      default : %s\n      cached  : %s\n' \
                    "$var" \
                    "$(shell_single_quote "${MODULE_DEFAULTS[$var]:-}")" \
                    "$(shell_single_quote "${MODULE_CACHED[$var]}")"
                (( ++customized ))
            else
                (( ++unchanged ))
            fi
        fi
    done

    for k in "${orphans[@]}"; do
        printf '  - %s = %s (orphaned in varcache)\n' "$k" "$(shell_single_quote "${MODULE_CACHED[$k]}")"
    done

    log_info "Summary: ${customized} customized, ${missing} new, ${#orphans[@]} orphaned, ${unchanged} matching defaults."
    exit 0
fi

if (( ${#orphans[@]} > 0 )); then
    log_warn "Orphaned variable(s) in ${MODULE_VARCACHE} (will be pruned): ${orphans[*]}"
fi

# 4. Resolve variables (precedence: global.defaults -> module defaults -> varcache/global.env -> varcache/<module>.env)
declare -A RESOLVED=()
MODULE_VAR_KEYS=()
GLOBAL_TOUCHED=0

declare -A GLOBAL_OUT=()
GLOBAL_OUT_KEYS=()
while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    GLOBAL_OUT["$k"]="${GLOBAL_CACHED[$k]}"
    GLOBAL_OUT_KEYS+=("$k")
done < <(list_env_keys "$GLOBAL_VARCACHE")

if (( ${#ORDERED_VARS[@]} > 0 )); then
    log_section "Variables (${#ORDERED_VARS[@]})"
    if (( USE_DEFAULTS == 0 )); then
        log_info "Press Enter to accept the shown value, type a new value to override, or '-' to clear."
    fi
fi

for var in "${ORDERED_VARS[@]}"; do
    is_host_var=0
    if [[ -z "${MODULE_DEFAULTS[$var]+x}" ]] && { [[ -v "GLOBAL_DEFAULTS[$var]" ]] || [[ -v "GLOBAL_CACHED[$var]" ]]; }; then
        is_host_var=1
    fi

    has_cached=0
    proposed=""
    origin="unset"
    hint=""

    if (( is_host_var == 1 )); then
        if [[ -v "MODULE_CACHED[$var]" ]]; then
            has_cached=1
            proposed="${MODULE_CACHED[$var]}"
            origin="module-override"
            if [[ -v "GLOBAL_CACHED[$var]" && "${GLOBAL_CACHED[$var]}" != "$proposed" ]]; then
                hint="host: ${GLOBAL_CACHED[$var]}"
            fi
        elif [[ -v "GLOBAL_CACHED[$var]" ]]; then
            has_cached=1
            proposed="${GLOBAL_CACHED[$var]}"
            origin="host-cached"
            if [[ -v "GLOBAL_DEFAULTS[$var]" && "${GLOBAL_DEFAULTS[$var]}" != "$proposed" ]]; then
                hint="default: ${GLOBAL_DEFAULTS[$var]}"
            fi
        elif [[ -v "GLOBAL_DEFAULTS[$var]" ]]; then
            proposed="${GLOBAL_DEFAULTS[$var]}"
            origin="host-default"
        fi
    else
        if [[ -v "MODULE_CACHED[$var]" ]]; then
            has_cached=1
            proposed="${MODULE_CACHED[$var]}"
            origin="cached"
            if [[ -v "MODULE_DEFAULTS[$var]" && "${MODULE_DEFAULTS[$var]}" != "$proposed" ]]; then
                hint="default: ${MODULE_DEFAULTS[$var]}"
            fi
        elif [[ -v "MODULE_DEFAULTS[$var]" ]]; then
            proposed="${MODULE_DEFAULTS[$var]}"
            origin="default"
        fi
    fi

    final_val="$proposed"
    if (( USE_DEFAULTS == 1 )); then
        log_info "  ${var} = '${final_val}' (${origin})"
    elif (( KEEP_CACHED == 1 && has_cached == 1 )); then
        log_info "  ${var} = '${final_val}' (${origin}, kept)"
    else
        label="${var} [${origin}: ${proposed}]"
        [[ -n "$hint" ]] && label="${var} [${origin}: ${proposed} | ${hint}]"
        printf '  %s: ' "$label" >&2
        reply=""
        IFS= read -r reply || true
        if [[ "$reply" == "-" ]]; then
            final_val=""
        elif [[ -n "$reply" ]]; then
            final_val="$reply"
        fi
    fi

    RESOLVED["$var"]="$final_val"

    if (( is_host_var == 1 )); then
        if [[ ! -v "GLOBAL_CACHED[$var]" ]]; then
            GLOBAL_TOUCHED=1
            if [[ ! -v "GLOBAL_OUT[$var]" ]]; then
                GLOBAL_OUT_KEYS+=("$var")
            fi
            GLOBAL_OUT["$var"]="$final_val"
        elif [[ "$final_val" != "${GLOBAL_CACHED[$var]}" ]]; then
            log_info "  -> Saving '${var}' as a per-module override in ${MODULE_VARCACHE} (host-wide value unchanged)."
            MODULE_VAR_KEYS+=("$var")
        fi
    else
        MODULE_VAR_KEYS+=("$var")
    fi
done

# 5. Persist varcaches
if (( GLOBAL_TOUCHED == 1 )); then
    save_env_from_assoc "$GLOBAL_VARCACHE" GLOBAL_OUT GLOBAL_OUT_KEYS \
        "# Host-wide shared varcache (managed by core/module-configure.sh)"
    log_ok "Updated host-wide varcache: ${GLOBAL_VARCACHE}"
fi

if (( ${#MODULE_VAR_KEYS[@]} > 0 )); then
    save_env_from_assoc "$MODULE_VARCACHE" RESOLVED MODULE_VAR_KEYS \
        "# Module varcache for '${MODULE_NAME}' (managed by core/module-configure.sh)"
    log_ok "Saved module varcache: ${MODULE_VARCACHE}"
fi

log_ok "Module '${MODULE_NAME}' configured."
