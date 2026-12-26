# Third-party components

The macOS build downloads and verifies the source archives below. The build scripts specify the exact versions, checksums and configure flags.

| Component | Version | Source and licensing information |
| --- | --- | --- |
| libusb | 1.0.30 | [Upstream](https://github.com/libusb/libusb) · [build script](scripts/build-galaxy-reader.sh) |
| libmtp | 1.1.23 | [Upstream](https://github.com/libmtp/libmtp) · [build script](scripts/build-galaxy-reader.sh) |
| FFmpeg | 9.1 | [Upstream](https://ffmpeg.org/legal.html) · [build script](scripts/build-galaxy-frames.sh) |

The local macOS bundle includes notices and source archives under `Contents/Resources/Licenses`. Rust dependencies are pinned by `Cargo.lock`. Use `cargo metadata --locked --format-version 1` to inspect package license declarations. The repository MIT license applies only to original project material.
