# Droidian port

Packaging and CI glue for building Droidian (Halium 14 / API 34) for the
moto g73 5G. Documentation: [docs/droidian.md](../docs/droidian.md).

| Path | Purpose |
|---|---|
| `linux-android-motorola-devonf/` | Debian source package for the prebuilt `halium` kernel (boot image, vbmeta, flash-bootimage config) |
| `adaptation-motorola-devonf/` | Adaptation metapackage and device configs (`halium/common/` is copied in at build time) |
| `images/community_devices.yml` | Device entry for `droidian-images` |
| `ci/` | `build-kernel-debs.sh`, `build-adaptation-debs.sh`, `build-image.sh`, pinned revisions in `pins.env` |

Upstream references: `droidian/linux-packaging-snippets`,
`droidian-devices/linux-android-volla-vidofnir` and
`droidian-devices/adaptation-droidian-vidofnir` (closest MediaTek example),
`droidian-images/droidian` (branch `trixie`).
