#!/usr/bin/env bash
# Shared module configurator & local config installer.
#
# Stage 1 (all modules): Resolve variables from defaults.env + host varcache
#   (precedence: global.defaults.env -> module defaults.env -> varcache/global.env -> varcache/<module>.env).
# Stage 2 (modules with MODULE_RENDER_ON_INSTALL=1, the default): Render templates/
#   into <INFRA_LOCAL_ROOT>/modules/<module>/config/.
#   Build-style modules (MODULE_RENDER_ON_INSTALL=0 in module.conf, or --configure-only)
#   stop after Stage 1 and render templates on the fly during their own build step.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") <module-name> [options]
       $(basename "$0") --global [options]
       $(basename "$0") --list

Configure a module's varcache (and render local config/ files unless configure-only).

Options:
  --global           Configure host-wide shared variables in varcache/global.env
  --configure-only   Update varcache only; skip rendering templates/ to local config/
  --keep-cached      Reuse cached varcache values without prompting (only prompt for new vars)
  --use-defaults     Non-interactive: accept cached values or defaults without prompting
  --force            Overwrite local config/ even if manual edits (drift) are detected
  --list             List available modules under modules/
  -h, --help         Show this help message

Environment:
  INFRA_LOCAL_ROOT   Host local state directory (default: ~/.local/infra)
EOF
}

list_modules() {
    log_section "Available modules (${INFRA_MODULES_DIR})"
    if [[ ! -d "$INFRA_MODULES_DIR" ]]; then
        log_warn "No modules directory found."
        return 0
    fi
    local d name mode
    for d in "${INFRA_MODULES_DIR}"/*/; do
        [[ -d "$d" ]] || continue
        name="$(basename "$d")"
        if [[ -f "${d}/module.conf" ]] && grep -q '^MODULE_RENDER_ON_INSTALL=0' "${d}/module.conf"; then
            mode="configure -> build"
        elif [[ -d "${d}/templates" ]]; then
            mode="configure + render"
        else
            mode="scripts only"
        fi
        printf '  - %-24s (%s)\n' "$name" "$mode"
    done
}

# Discover ${VAR} tokens in templates/**/*.tmpl, excluding RUNTIME_* placeholders.
discover_template_vars() {
    local templates_dir="$1"
    [[ -d "$templates_dir" ]] || return 0
    find "$templates_dir" -type f -name '*.tmpl' -print0 \
        | xargs -0 -r grep -ohE '\$\{[A-Z][A-Z0-9_]*\}' 2>/dev/null \
        | tr -d '${}' \
        | grep -v '^RUNTIME_' \
        | awk '!seen[$0]++' || true
}

check_config_drift() {
    local config_dir="$1"
    local manifest_file="$2"
    local force="$3"

    [[ -d "$config_dir" && -f "$manifest_file" ]] || return 0

    local failed_output
    failed_output="$(cd "$config_dir" && sha256sum -c "$manifest_file" 2>&1 | grep -v ': OK$' || true)"
    [[ -z "$failed_output" ]] && return 0

    log_warn "Local generated files in ${config_dir} were modified since last generation:"
    printf '%s\n' "$failed_output" | sed 's/^/  /' >&2
    log_warn "Persistent changes belong in repository templates; host changes belong in varcache."

    if [[ "$force" == "1" ]]; then
        log_warn "--force set: overwriting local config directory."
        return 0
    fi

    if [[ "${USE_DEFAULTS}" == "1" ]]; then
        log_error "Refusing to overwrite drifted files in non-interactive mode (pass --force to override)."
        return 1
    fi

    prompt_confirm "Overwrite drifted files in ${config_dir}?" "n"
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
    if (( USE_DEFAULTS == 0 )); then
        log_info "Press Enter to accept the shown value, type a new value to override, or '-' to clear."
    fi

    local var has_cached proposed origin default_hint final_val label reply
    for var in "${ordered[@]}"; do
        has_cached=0
        proposed=""
        origin="unset"
        default_hint=""
        if [[ -v "GLOBAL_CACHED[$var]" ]]; then
            has_cached=1
            proposed="${GLOBAL_CACHED[$var]}"
            origin="host-cached"
            if [[ -v "GLOBAL_DEFAULTS[$var]" && "${GLOBAL_DEFAULTS[$var]}" != "$proposed" ]]; then
                default_hint="${GLOBAL_DEFAULTS[$var]}"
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
            [[ -n "$default_hint" ]] && label="${var} [${origin}: ${proposed} | default: ${default_hint}]"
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
        "# Host-wide shared varcache (managed by core/module-install.sh --global)"
    log_ok "Saved host-wide varcache: ${global_varcache}"
}

# --- Argument Parsing ---
MODULE_NAME=""
GLOBAL_ONLY=0
CONFIGURE_ONLY=0
KEEP_CACHED=0
USE_DEFAULTS=0
FORCE=0

while (( $# > 0 )); do
    case "$1" in
        --global)         GLOBAL_ONLY=1 ;;
        --configure-only) CONFIGURE_ONLY=1 ;;
        --keep-cached)    KEEP_CACHED=1 ;;
        --use-defaults)   USE_DEFAULTS=1 ;;
        --force)          FORCE=1 ;;
        --list)           list_modules; exit 0 ;;
        -h|--help)        usage; exit 0 ;;
        -*)
            log_error "Unknown option: $1"
            usage >&2
            exit 1
            ;;
        *)
            if [[ -n "$MODULE_NAME" ]]; then
                log_error "Unexpected argument: $1"
                usage >&2
                exit 1
            fi
            MODULE_NAME="$1"
            ;;
    esac
    shift
done

if (( GLOBAL_ONLY == 1 )); then
    configure_global_only
    exit 0
fi

if [[ -z "$MODULE_NAME" ]]; then
    usage >&2
    exit 1
fi

MODULE_DIR="$(infra_module_dir "$MODULE_NAME")"
if [[ ! -d "$MODULE_DIR" ]]; then
    log_error "Module '${MODULE_NAME}' not found in ${INFRA_MODULES_DIR}"
    list_modules
    exit 1
fi

# Load optional module.conf (e.g. MODULE_RENDER_ON_INSTALL=0)
MODULE_RENDER_ON_INSTALL=1
if [[ -f "${MODULE_DIR}/module.conf" ]]; then
    # shellcheck disable=SC1091
    source "${MODULE_DIR}/module.conf"
fi
if (( CONFIGURE_ONLY == 1 )); then
    MODULE_RENDER_ON_INSTALL=0
fi

TEMPLATES_DIR="${MODULE_DIR}/templates"
DEFAULTS_FILE="${MODULE_DIR}/defaults.env"
GLOBAL_DEFAULTS_FILE="${INFRA_CORE_DIR}/global.defaults.env"

LOCAL_MODULE_DIR="$(infra_module_local_dir "$MODULE_NAME")"
CONFIG_DIR="$(infra_module_config_dir "$MODULE_NAME")"
MANIFEST_FILE="${LOCAL_MODULE_DIR}/.manifest.sha256"
MODULE_VARCACHE="$(infra_module_varcache "$MODULE_NAME")"
GLOBAL_VARCACHE="$(infra_global_varcache)"

log_section "Configuring module: ${MODULE_NAME}"
log_info "Repo module : ${MODULE_DIR}"
log_info "Varcache    : ${MODULE_VARCACHE}"
if (( MODULE_RENDER_ON_INSTALL == 1 )); then
    log_info "Local config: ${CONFIG_DIR}"
else
    log_info "Mode        : configure-only (templates rendered on the fly at build time)"
fi

if [[ ! -d "$TEMPLATES_DIR" && ! -f "$DEFAULTS_FILE" ]]; then
    log_ok "Module '${MODULE_NAME}' has no templates or defaults; scripts can be run directly from ${MODULE_DIR}."
    exit 0
fi

# 1. Check drift if this module renders into local config/
if (( MODULE_RENDER_ON_INSTALL == 1 )); then
    check_config_drift "$CONFIG_DIR" "$MANIFEST_FILE" "$FORCE"
fi

# 2. Load defaults and existing varcaches
declare -A GLOBAL_DEFAULTS=()
declare -A MODULE_DEFAULTS=()
declare -A GLOBAL_CACHED=()
declare -A MODULE_CACHED=()

load_env_into_assoc "$GLOBAL_DEFAULTS_FILE" GLOBAL_DEFAULTS
load_env_into_assoc "$DEFAULTS_FILE" MODULE_DEFAULTS
load_env_into_assoc "$GLOBAL_VARCACHE" GLOBAL_CACHED
load_env_into_assoc "$MODULE_VARCACHE" MODULE_CACHED

# 3. Build ordered list of variables (defaults.env order first, then any extra template vars)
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

# 4. Detect orphaned keys in module varcache
if [[ -f "$MODULE_VARCACHE" ]]; then
    orphans=()
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        if [[ -z "${SEEN_VARS[$k]:-}" ]]; then
            orphans+=("$k")
        fi
    done < <(list_env_keys "$MODULE_VARCACHE")
    if (( ${#orphans[@]} > 0 )); then
        log_warn "Orphaned variable(s) in ${MODULE_VARCACHE} (no longer in module templates/defaults): ${orphans[*]}"
        log_warn "They will be pruned when saving updated varcache."
    fi
fi

# 5. Resolve variables following precedence:
#    global.defaults.env -> module defaults.env -> varcache/global.env -> varcache/<module>.env
declare -A RESOLVED=()
MODULE_VAR_KEYS=()
GLOBAL_TOUCHED=0

# Preserve existing host-wide varcache entries
declare -A GLOBAL_OUT=()
GLOBAL_OUT_KEYS=()
while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    GLOBAL_OUT["$k"]="${GLOBAL_CACHED[$k]}"
    GLOBAL_OUT_KEYS+=("$k")
done < <(list_env_keys "$GLOBAL_VARCACHE")

if (( ${#ORDERED_VARS[@]} > 0 )); then
    log_section "Configuring variables (${#ORDERED_VARS[@]})"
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
            # First time this host-wide var is set: store in host-wide varcache/global.env
            GLOBAL_TOUCHED=1
            if [[ ! -v "GLOBAL_OUT[$var]" ]]; then
                GLOBAL_OUT_KEYS+=("$var")
            fi
            GLOBAL_OUT["$var"]="$final_val"
        elif [[ "$final_val" != "${GLOBAL_CACHED[$var]}" ]]; then
            # Value differs from host-wide cache: store as a per-module override in varcache/<module>.env
            log_info "  -> Saving '${var}' as a per-module override in ${MODULE_VARCACHE} (host-wide value unchanged)."
            MODULE_VAR_KEYS+=("$var")
        fi
        # If final_val == GLOBAL_CACHED[$var], inherit cleanly from global.env (no duplicate in module varcache)
    else
        MODULE_VAR_KEYS+=("$var")
    fi
done

# 6. Persist varcaches
if (( GLOBAL_TOUCHED == 1 )); then
    save_env_from_assoc "$GLOBAL_VARCACHE" GLOBAL_OUT GLOBAL_OUT_KEYS \
        "# Host-wide shared varcache (managed by core/module-install.sh)"
    log_ok "Updated host-wide varcache: ${GLOBAL_VARCACHE}"
fi

if (( ${#MODULE_VAR_KEYS[@]} > 0 )); then
    save_env_from_assoc "$MODULE_VARCACHE" RESOLVED MODULE_VAR_KEYS \
        "# Module varcache for '${MODULE_NAME}' (managed by core/module-install.sh)"
    log_ok "Saved module varcache: ${MODULE_VARCACHE}"
fi

# 7. Render templates/ to local config/ only when enabled for this module
if (( MODULE_RENDER_ON_INSTALL == 1 )) && [[ -d "$TEMPLATES_DIR" ]]; then
    log_section "Rendering templates -> ${CONFIG_DIR}"

    for var in "${ORDERED_VARS[@]}"; do
        export "${var}=${RESOLVED[$var]}"
    done

    mkdir -p "$LOCAL_MODULE_DIR"
    STAGING_DIR="$(mktemp -d "${LOCAL_MODULE_DIR}/.config.staging.XXXXXX")"
    trap 'rm -rf "${STAGING_DIR:-}"' EXIT

    while IFS= read -r -d '' src_file; do
        rel_path="${src_file#${TEMPLATES_DIR}/}"
        if [[ "$rel_path" == *.tmpl ]]; then
            out_rel="${rel_path%.tmpl}"
            dst_file="${STAGING_DIR}/${out_rel}"
            render_template "$src_file" "$dst_file" "${ORDERED_VARS[@]}"
            log_ok "Rendered: ${rel_path} -> ${out_rel}"
        else
            dst_file="${STAGING_DIR}/${rel_path}"
            mkdir -p "$(dirname "$dst_file")"
            cp -p "$src_file" "$dst_file"
            log_ok "Copied  : ${rel_path}"
        fi
    done < <(find "$TEMPLATES_DIR" -type f -print0 | sort -z)

    (
        cd "$STAGING_DIR"
        find . -type f -print0 | sort -z | xargs -0 -r sha256sum
    ) > "${MANIFEST_FILE}.tmp"

    rm -rf "$CONFIG_DIR"
    mv "$STAGING_DIR" "$CONFIG_DIR"
    mv "${MANIFEST_FILE}.tmp" "$MANIFEST_FILE"
    trap - EXIT

    log_section "Done"
    log_ok "Module '${MODULE_NAME}' installed to ${CONFIG_DIR}"
else
    log_section "Done"
    log_ok "Module '${MODULE_NAME}' configured (varcache updated: ${MODULE_VARCACHE})"
fi
