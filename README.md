# reims-vgpu

[![License: GPL-2.0-or-later OR LGPL-3.0-or-later](https://img.shields.io/badge/License-GPL--2.0--or--later%20OR%20LGPL--3.0--or--later-blue.svg)](LICENSE) [![Discord](https://img.shields.io/badge/Discord-Join%20the%20community-5865F2?logo=discord&logoColor=white)](https://discord.gg/D2AM9mrDgs)

reims-vgpu is a virtual GPU for macOS VMs. macOS running in QEMU draws with your computer's own
GPU, so its desktop, apps and games are accelerated.

It comes with `reims-ctl`, which downloads macOS from Apple, creates the VM and runs it. There's
nothing to install inside macOS.

![A macOS 26 desktop in a VM on a Linux PC](assets/readme/reims-vgpu-macos-x86-desktop.png)

| Your computer | The macOS it runs |
|---|---|
| Linux or Windows PC (x86-64) | macOS for Intel Macs, 11 and later |
| Apple silicon Mac, or arm64 Linux | macOS for Apple silicon, 14 and later |

reims-vgpu is in beta: how well it runs still depends on your GPU and its driver.
[Known issues](docs/known-issues.md) lists what we know is wrong right now.

## Get started

1. Download the newest release. On Linux or a Mac, run this in a terminal:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/steelbrain/reims-vgpu/master/scripts/get.sh | sh
   ```

   On Windows, run this in PowerShell:

   ```powershell
   irm https://raw.githubusercontent.com/steelbrain/reims-vgpu/master/scripts/get.ps1 | iex
   ```

   It lists anything your computer still lacks, and opens `reims-ctl`'s window.
2. Press **New VM**, pick a macOS and press **Create**. When it's done, press **Start**: the
   steps of installing macOS show beside the VM.

[Installing and updating](docs/install.md) has the details, and
[Using reims-ctl](docs/using-reims-ctl.md) goes on from there.

### Additional disks

An x86-64 VM can attach existing images as additional read/write disks. Edit its `vm.toml` and add
one `[[additional_disks]]` table per image; `order` starts at zero and must be contiguous:

```toml
[[additional_disks]]
path = "data.qcow2" # relative to this VM's directory, or an absolute path
format = "qcow2"    # qcow2 or raw; defaults to qcow2
controller = "ahci" # ahci or nvme
order = 0

[[additional_disks]]
path = "/images/archive.img"
format = "raw"
controller = "nvme"
order = 1
```

The VM must be stopped while editing its settings. The image files must already exist and each
must be a distinct file from the system disk and firmware images. AHCI uses one dedicated
controller per additional image; NVMe and AHCI controllers receive stable PCI slots based on
`order`. Reims attaches the images as-is and does not create, resize, or remove them. Existing
`vm.toml` files without `additional_disks` keep their original single-disk behavior.
Management clients can detect support without guessing from the release number with
`reims-ctl capabilities --json`; its versioned `schema_features` array names `additional_disks`.

## Documentation

- [Installing and updating](docs/install.md), and [uninstalling](docs/uninstall.md)
- [Using reims-ctl](docs/using-reims-ctl.md): creating VMs, running them, their windows
- [Wi-Fi, Bluetooth and AirDrop in a VM](docs/wireless.md)
- [Letting an AI agent use a VM](docs/mcp-server.md)
- [Known issues](docs/known-issues.md)
- [Developing reims-vgpu](docs/development.md): how it works, building it, contributing

## Help

Ask on [Discord](https://discord.gg/D2AM9mrDgs), or open an
[issue](https://github.com/steelbrain/reims-vgpu/issues). For a bug, attach the file that
`reims-ctl report` writes.

## License

`GPL-2.0-or-later OR LGPL-3.0-or-later`, at your choice: see [LICENSE](LICENSE). QEMU and the other
projects it builds on [keep their own licenses](docs/development.md#license).

Metal and macOS are trademarks of Apple Inc. reims-vgpu is an independent project, not affiliated
with, sponsored by, or endorsed by Apple Inc.
