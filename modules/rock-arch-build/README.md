# Rock 5B Arch Linux Image Builder (`rock-arch-build`)

Module for building a customizable, reproducible Arch Linux ARM UEFI disk image for the Radxa Rock 5B.

Follows the shared module rules and defaults/varcache system documented in the [root README](../../README.md).

## Considered approaches

### on-the-fly gen vs local intermediary config
Unlike other modules, local generation of image config files from template is optional .

In conventional approach, image config files are first copied from repo over local dest, then image builder is using local generated file to build image.

In alternative more direct approach, image config files are on-the-fly generated from template files and directly injected into image without requiring local copy.

**Pros**
- avoid drifting from/desync with current varcache state in case user change local files instead of updating varcache and regen local files 
- efficiency: no local output needed
**Cons**
- no way to review config files
- slightly drifting from normal module process where module template files are copied over local dir 

### Chosen approach (configure → build → output)

This module adopts a software-build style workflow that combines the benefits of on-the-fly generation with full reviewability of generated configs:

* **Module configuration**: Checks all required variables (`defaults.env` + `templates/*.tmpl`), creates the initial `varcache` if missing, or lets the user review and update `varcache` before building. No persistent pre-rendered `config/` files or intermediate `.rt` templates are needed.
* **Image build**: Reads directly from current `varcache` state (`global.env` + `rock-arch-build.env`) and renders final config files on the fly into the build output directory (`build/out/config/`), injecting runtime values (such as `RUNTIME_ROOT_UUID`) in a single pass, then copies them into the image.
* **Build deliverables**: The build directory separates persistent downloaded assets (`build/cache/`) from per-build outputs (`build/out/`), delivering both the final `.img` and the exact rendered configs baked into it for post-build review:

```text
~/.local/infra/modules/rock-arch-build/build/
├── cache/                       # Persistent download cache (UEFI image + ArchLinuxARM rootfs tarball)
└── out/                         # Replaced on each build (final deliverables)
    ├── rock5b-archlinux.img     # Final disk image to flash
    └── config/                  # Exact rendered configs baked into this image (for review)
        ├── arch.conf            # Final systemd-boot entry with real ROOT_UUID
        ├── loader.conf
        ├── 25-wireless.network
        ├── authorized_keys
        └── vars.snapshot.env    # Snapshot of varcache values used for this build
```

**Why this resolves the trade-offs:**
* **Zero drift** between `varcache` and generated config files (configs are always regenerated fresh from `varcache` during build).
* **Full reviewability** both before building (via `build.sh review`) and after building (by inspecting `build/out/config/` alongside the `.img`).
* **Simpler templating**: eliminates redundant `build.env.tmpl` and two-stage `.rt` files.
* **Fast rebuilds**: `build/cache/` preserves downloaded upstream artifacts across clean `build/out/` regenerations.

---

## Module Layout (Repository Side)

```text
modules/rock-arch-build/
├── README.md                     # Documentation (stays in repo)
├── module.conf                   # Sets MODULE_RENDER_ON_INSTALL=0 (configure-only at install time)
├── defaults.env                  # Single source of truth for default values (stays in repo)
├── scripts/
│   └── build.sh                  # Image build & flash CLI (runs from repo, reads varcache)
└── templates/                    # Target image config templates rendered into build/out/config/
    ├── arch.conf.tmpl            # systemd-boot entry (BOOTLOADER_* + RUNTIME_ROOT_UUID)
    ├── loader.conf               # Static systemd-boot loader config (copied as-is)
    ├── 25-wireless.network.tmpl  # systemd-networkd config (parameterized IP/GW/DNS)
    └── authorized_keys.tmpl      # SSH authorized keys (uses host-wide INFRA_AUTH_PUBLIC_KEY)
```

---

## Variable Model

Variables in `rock-arch-build` fall into three scopes:

| Scope | Examples | Configured via `varcache`? |
|---|---|---|
| **Host-wide** | `INFRA_AUTH_PUBLIC_KEY` | Yes (`varcache/global.env`, optionally overridden per module in `varcache/rock-arch-build.env`) |
| **Module** | `INFRA_ROCK5B_ARCH_IMAGE_NAME`, `IMAGE_SIZE`, `HOSTNAME`, `USERNAME`, `USER_SHELL`, `LOCALE`, `KEYMAP`, `EXTERNAL_REPOS`, `KERNEL_PKGS`, `EXTRA_PKGS`, `BOOTLOADER_*`, `WLAN_*` | Yes (`varcache/rock-arch-build.env`) |
| **Runtime-only (`RUNTIME_*`)** | `RUNTIME_ROOT_UUID` (computed after `mkfs.ext4` via `blkid`) | **Never** — substituted in a single pass when rendering `build/out/config/arch.conf` |

---

## Usage Workflow

```bash
# 1. Configure / review varcache (equivalent to ./core/module-install.sh rock-arch-build)
./modules/rock-arch-build/scripts/build.sh configure

# 2. Review resolved settings, preview rendered configs, and verify host tools
./modules/rock-arch-build/scripts/build.sh review

# 3. Build the disk image into ~/.local/infra/modules/rock-arch-build/build/out/
./modules/rock-arch-build/scripts/build.sh build

# 4. Write the built image to SD / eMMC / NVMe
./modules/rock-arch-build/scripts/build.sh write-device /dev/sdX

# Optional: flash EDK2 UEFI bootloader directly to SPI flash (on the Rock 5B)
./modules/rock-arch-build/scripts/build.sh spi-flash
```

---

## Possible Future Evolutions

### Local `custom/` Overlay for One-Off / Un-Templated Changes
Currently, all customizations go through `varcache`. If a need arises for truly ad-hoc, per-image customizations that do not justify adding template variables (e.g., dropping a Wi-Fi `.psk` file, a custom `systemd` unit, or an extra `/etc` file), an untracked overlay directory can be added under `~/.local/infra/modules/rock-arch-build/custom/`:

```text
~/.local/infra/modules/rock-arch-build/
├── build/
│   ├── cache/
│   └── out/
└── custom/                  # Owned by user (NEVER touched by configure or build cleanup)
    ├── rootfs-overlay/      # Optional: copied onto /mnt during image build
    └── post-chroot.sh       # Optional: executed after standard chroot setup
```

Anything that proves reusable across builds can later be promoted into `templates/` + `defaults.env`.

### Named `varcache` Profiles (1-to-Many Images per Host)
Because a single build host may produce images for multiple Rock 5B boards (different hostnames, IPs, or kernels), `varcache` can later be extended with an optional profile name (defaulting to `default`):
* `varcache/rock-arch-build.<profile>.env` → `modules/rock-arch-build/build/out-<profile>/`

This preserves the exact same `configure → build → output` workflow while allowing multiple independent image configurations on the same host.
