# PhotoMaster GT

A local duplicate photo finder for macOS. Compare one read-only reference folder with multiple folders, choose the copies to keep, and review changes before moving files.

PhotoMaster GT는 Mac에서 기준 폴더 한 곳과 여러 비교 폴더의 중복 사진을 찾습니다. 기준으로 사용한 폴더는 직접 보호를 해제할 때까지 읽기 전용으로 유지합니다.

## 사용하기

1. 기준 폴더와 비교할 폴더를 선택합니다. 첫 시험에는 복사한 소량의 사진을 권장합니다.
2. 기준과 같은 사본은 자동 선택됩니다. 비교 폴더끼리만 중복되는 경우 남길 사진을 정하고 따로 승인합니다.
3. 검사 폴더와 겹치지 않는 보관함을 지정합니다. 처리 대상과 수량을 검토한 뒤 정리합니다.
4. 보관함으로 이동한 자료는 기록에서 복원합니다. 휴지통에 보낸 자료는 Finder에서 복구합니다.

사진 앱 보관함과 갤럭시 USB 비교는 읽기 전용입니다. 변환 추정이나 임시 파일만으로 클라우드 백업 완료 여부를 판단할 수 없습니다. 실제 사진 정리 전 별도 백업을 준비하세요.

## Build on macOS

The tested target is Apple Silicon. The deployment target is macOS 14. Install Xcode with Swift 6, the Rust toolchain specified in `rust-toolchain.toml`, Python 3 and pkg-config. Building the USB and video helpers downloads checksum-pinned source archives. The local application is ad hoc signed.

```sh
git clone https://github.com/koolhip/PhotoMaster-GT.git
cd PhotoMaster-GT
./scripts/build-macos-app.sh
open "dist/PhotoMaster GT.app"
```

Use a new output path for subsequent builds. The script refuses to overwrite an existing application.

The default build runs without an account. Optional email/password sign-in requires your own Supabase project. Supply `PM_SUPABASE_REF` and `PM_SUPABASE_PUBLISHABLE_KEY` together at build time. Only a public client key belongs in the app. Local photo comparison and recovery do not require authentication.

## Test

```sh
cargo test --workspace --locked
swift test --package-path apps/macos/PhotoKitBridge
swift test --package-path apps/macos/PhotoMasterApp
```

The [CI workflow](.github/workflows/core.yml) also runs Python contract tests with the bundled tools. Use synthetic fixtures for test reports. Do not post personal photos, account information, private paths, or authentication links in public issues.

## Source and license

This repository contains the macOS application, Swift packages, Rust comparison engine and tests. It starts with an export of the 0.1.1 build 9 sources. Store submission and production configuration are managed separately.

Original code is available under the [MIT License](LICENSE). Third-party libraries and tools retain their own licenses. See [third-party notices](THIRD_PARTY.md).
