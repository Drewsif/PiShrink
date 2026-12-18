# PiShrink Test Suite

Automated tests for `pishrink.sh`, split into three tiers with no external test-framework dependencies.

## Test Tiers

| Tier | Script | Flag(s) | What it tests |
| --- | --- | --- | --- |
| **Tier 1** | `tests/tier1_synthetic.sh` | `--fast` | Lint (`bash -n`, LF endings, embedded `pishrink-expand.sh`) and fast synthetic images covering CLI options/combos, `PISHRINK_GZIP`/`PISHRINK_XZ`, layouts (2-part MBR, 1-part MBR, logical, 8-part GPT HAOS, SquashFS), auto-expand branches, compression, and error/rollback paths. |
| **Tier 2** | `tests/tier2_distros.sh` | `--distros`, `--pi-os` | Real-world cached arm64 distro images (`pios`, `ubuntu`, `dietpi`, `armbian`, `void`): downloads once (SHA256-verified), expands to simulate an SD card dump, shrinks with `pishrink.sh -n`, and verifies integrity, disk ID / PARTUUID & labels, and auto-expand payload. |
| **Tier 3** | `tests/tier3_boot.sh` | `--boot` | Headless `qemu-system-aarch64 -M virt` live boot of shrunk images expanded by `+1024 MiB` across all 5 distros (including `void` via unified `/etc/rc.local` → `pishrink-expand.sh`, 0 skips) to verify both partition and ext4 rootfs expansion and post-boot cleanup. |

Running `./tests/run-tests.sh` with no tier flags (or `--all`) runs Tiers 1, 2, and 3 across all supported distros. Tier flags can be combined (for example, `--distros --boot --distro pios,ubuntu`).

## Running Locally

Docker mode builds `tests/Dockerfile.test` and runs in a privileged container (recommended on WSL2, macOS, or hosts without `parted`/QEMU installed):

```bash
./tests/run-tests.sh --docker --fast                     # Tier 1 only
./tests/run-tests.sh --docker                            # All tiers, all distros
./tests/run-tests.sh --docker --distros --distro ubuntu  # Tier 2 for Ubuntu only
./tests/run-tests.sh --docker --pi-os --boot             # Tier 2 + Tier 3 for Pi OS only
```

On native Linux (requires root for `losetup` and `mount`):

```bash
sudo ./tests/run-tests.sh --fast
sudo ./tests/run-tests.sh --distros --boot --distro pios,dietpi
```

### Key Flags

- `--all` — Run Tiers 1, 2, and 3 (default when no tier flag is given).
- `--fast` — Run Tier 1 only (lint + synthetic images).
- `--distros` — Run Tier 2 across selected distros.
- `--pi-os` — Run Tier 2 for `pios` only (unless `--distro`, `--distros`, or `--all` is also passed).
- `--boot` — Run Tier 3 QEMU arm64 live boot tests.
- `--distro <list>` — Select distro(s) for Tier 2/3; comma-separated or repeatable (`pios`, `ubuntu`, `dietpi`, `armbian`, `void`, or `all`).
- `--list-distros` — Print supported real-world arm64 distro IDs and descriptions.
- `-v`, `--verbose` — Show per-test `PASS`/`FAIL`/`SKIP` lines and failure details (`PISHRINK_TEST_VERBOSE=1`) instead of the default pytest-style condensed dot output (failures always print full captured output in default mode).
- `-vv` — Stream full live verbose output and Docker build logs (`PISHRINK_TEST_VERBOSE=2`).
- `--docker` — Build `tests/Dockerfile.test` and run the selected flags inside privileged Docker.

### Caching & Environment Variables

Downloaded distro images (`<cache>/<distro>/`) and the QEMU arm64 kernel + initrd (`<cache>/qemu-arm64/`) are cached in `~/.cache/pishrink-tests/` (or `$XDG_CACHE_HOME/pishrink-tests`) and SHA256-verified for fast reruns.

- `PISHRINK_TEST_CACHE` — Override the cache directory (default: `${XDG_CACHE_HOME:-$HOME/.cache}/pishrink-tests`).
- `PISHRINK_TEST_TMPDIR` — Working directory for temporary disk images (default: `/tmp`; use a Linux filesystem on WSL2).
- `PISHRINK_TEST_LOGDIR` — Optional directory to save per-distro Tier 2 (`pishrink.sh`) and Tier 3 (QEMU serial) logs.
- `PISHRINK_TEST_VERBOSE` — Output verbosity level: `0` for pytest-style condensed dot output (default), `1` for per-test `PASS`/`FAIL`/`SKIP` lines (`-v` / `--verbose`), or `2` for full live streaming output (`-vv`).

Run `./tests/run-tests.sh --help` for additional per-distro URL/image and QEMU timeout overrides.

## Where to Add New Tests

- **New CLI flag, edge case, or synthetic layout** → `tests/tier1_synthetic.sh` (add a test function and register it via `run_test` in `main()`).
- **New shared assertion or disk/loop/mount helper** → `tests/lib/common.sh`.
- **New real-world arm64 distro** → `tests/lib/distros.sh` (add to `DISTRO_LIST`, metadata helpers, and upstream resolver), plus distro-specific checks in `tests/tier2_distros.sh` / `tests/tier3_boot.sh` and the CI matrix in `.github/workflows/test.yml`.
- **Runner CLI flags or container dependencies** → `tests/run-tests.sh` and `tests/Dockerfile.test`.

## CI

Configured in `.github/workflows/test.yml`:

- **Push & pull requests to `master`**: runs the full suite — Tier 1 (`--fast`), the production `Dockerfile` smoke test, and the 5-distro Tier 2 + Tier 3 QEMU boot matrix (stale PR runs are automatically cancelled on new commits).
- **Weekly schedule**: re-runs the 5-distro Tier 2 + Tier 3 matrix to catch upstream distro releases.
- **Manual `workflow_dispatch`**: runs the suite with optional `distro` (single distro or `all`) and `run_qemu_boot` (toggle Tier 3) inputs.
