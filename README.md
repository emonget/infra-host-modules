# Host modules
All modules in this repository follow a shared install process (`core/module-install.sh`):

## Core principles

1. **Keep the repository clean**: Host-specific customizations are never written into tracked repository files; they are applied when generating local copies on the host.
2. **Keep persistent changes in the repository**: Long-lasting changes (template updates, defaults, script fixes) are made in the repository, and local files are updated indirectly by regenerating them from the updated templates.
3. **Smooth first install & regeneration**:
   * **First install**: Each module provides a `defaults.env` file defining defaults for its variables, so the user can review and approve defaults or customize values.
   * **Regeneration**: Previously customized values are persisted in a host-local `varcache` (`<INFRA_LOCAL_ROOT>/varcache/<module>.env`, taking precedence over `defaults.env`), so regenerating local files after a repository update does not require re-entering every setting.

## Proposal: shared module install system

Aim is to establish common install procedure for modules.

Most of modules have files requiring customization (templates with variable substitution).

Global requirements for modules are:
- avoid changing original repository files for any host specific local changes not meant to be persisted in repository but apply change on local copy to keep original files clean
- conversely avoid patching local copy directly for any long lasting change (unrelated to host custom local changes) but changes original files so change can be persisted in repository.
  then local files will be updated indirectly by regenerating local files from updated template files.

  Aim of shared build system is to meet both aforementionned constraints while:
  - simplifying first time generation by providing default user can review and approve or customize
  - ease regeneration by avoiding user to input again all previously entered settings
 
 For that it was planned to use:
 - default file that each module can provide, to define default values for any modules variable
 - local varcache that will contain all variables that were previously customized by user

 On first module local generation, for any module's internal variables found within module's template file, user will be asked either to approve default (if provided) or customize value.
 For later module's local file regeneration, build system will look both in default and current varcache (local varcache taking precedence over defaults) and will again ask user either to confirm or customize values.


## Open questions
### full module copy vs only specific files?

In full module copy approach all module files are copied over local dir including scripts, readme, and other files not directly required for module operation.

In other approach only templates files and other strictly required file for module operation  are copied over local dir.

In first approach process is simplified by having full module local copy available on host and avoid splitting module files between local folder while other module files remain on repo.



## Varcache

Varcache stores the values previously approved or customized by the user on a given host. It is stored under **`${INFRA_LOCAL_ROOT}/varcache/`** (default: **`~/.local/infra/varcache/`**):

```text
~/.local/infra/varcache/             # Persistent host state — NEVER wiped on regeneration
├── global.env                       # Host-wide scope, shared by all modules (e.g. INFRA_AUTH_PUBLIC_KEY)
└── <module>.env                     # Module scope + optional per-module overrides of host-wide variables
```

Keeping `varcache/` separate from each module's generated local files allows `core/module-install.sh` to wipe and atomically replace generated files on every regeneration without risking user-customized settings.

### Resolution, Precedence & Lifecycle

* **Discovery**: `core/module-install.sh` collects all keys declared in `modules/<module>/defaults.env` plus any `${VAR}` placeholders found in `modules/<module>/templates/**/*.tmpl`.
* **Precedence**: `core/global.defaults.env` → `modules/<module>/defaults.env` → `varcache/global.env` (host-wide scope, shared by all modules) → `varcache/<module>.env` (module scope + optional per-module overrides of host-wide variables).
* **First install**: Prompts for each variable showing `[default: <val>]`; pressing Enter approves the default, typing overrides it, and `-` clears it.
* **Regeneration**: Prompts showing `[cached: <val>]` (and displays the repo default alongside if it differs). Passing `--keep-cached` reuses all cached values silently and only prompts for newly added variables.
* **Orphan pruning**: Keys remaining in `varcache/<module>.env` that no longer appear in `defaults.env` or `templates/` trigger a warning and are pruned on save.
* **Runtime-only variables (`RUNTIME_*`)**: Placeholders prefixed with `RUNTIME_` (e.g. `${RUNTIME_ROOT_UUID}`) are never prompted or stored in `varcache`; they are substituted at execution/build time.

## Suggested module layout
   * Repo-only files (`README.md`, `defaults.env`, `scripts/`) stay at the module root under `modules/<module>/`.
   * Files meant to be copied or rendered to the host live under `modules/<module>/templates/` (`*.tmpl` for variable substitution, plain files copied as-is).
   * Host-local generated files are written to `<INFRA_LOCAL_ROOT>/modules/<module>/config/`, separate from persistent `varcache/`.

## Integration
Namepaces
main-*

host_srv_*
host_sys_*
host_oci_*

Each module will populate shared namespace

`shared`, `mod-`, `root-`, `global-`, `cmd`, `host`

Each command will be appended to module namespace

Commands tree:
`cmd-services-`
`cmd-coder-`
`cmd-oci-`

