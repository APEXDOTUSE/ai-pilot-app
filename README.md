# AI Pilot（安卓客户端）源码

[English](#english)

这是 **AI Pilot 安卓客户端** 的源码。AI Pilot 是开源项目 [Kelivo](https://github.com/Chevey339/kelivo)
的修改版，不是 Kelivo 官方版本。按 Kelivo 的许可证（GNU AGPL-3.0）公开全部源码。

- 本次发布对应 **AI Pilot 安卓版 0.2.14**（`pubspec.yaml` 里的 `0.2.14+28`，标签 `v0.2.14`）。
- 上游基线：Kelivo 提交 `fe41aaf5`（2026-11-22，v1.3.7 之后）。改了哪些文件、什么时间改的，见 [MODIFICATIONS.md](MODIFICATIONS.md)。
- 桌面版 Pilot Chat 基于同一套代码，其源码会在发布时补充到本仓库。
- 上游 Kelivo 的原始说明保留在 [README_KELIVO.md](README_KELIVO.md) / [README_KELIVO_ZH_CN.md](README_KELIVO_ZH_CN.md)，
  其中的功能介绍和下载地址不适用于 AI Pilot。

## 许可证

[GNU Affero General Public License v3.0](LICENSE)，与上游相同。上游的版权声明保持原样。
Kelivo 的名称和图标属于原作者，AI Pilot 不使用。

## 不含任何密钥

仓库里**没有** API 密钥、账号、密码、签名证书或签名密码。测试用的都是写死的假数据
（假网关、`sk-claude-0123456789abcdef` 这类假密钥）。应用运行时需要用户自己登录
claude-gpt.cc 的账号或填入自己的 API 密钥。

## 怎么构建

需要：

- Flutter 3.47.6（Dart 3.13.5）
- JDK 17
- Android SDK：platform 36、build-tools 36.0.0、NDK 28.2.13676358、CMake 3.22.1

步骤：

```bash
flutter pub get --enforce-lockfile

# arm64 安装包（versionCode = 2000 + 构建号）
flutter build apk --release --target-platform android-arm64 --split-per-abi

# 全架构安装包（构建号对齐到同一个 versionCode）
flutter build apk --release --build-number 2017
```

签名：发布版的签名配置从 `android/key.properties` 读取（`storeFile`、`storePassword`、`keyAlias`、
`keyPassword` 四项），这个文件不在仓库里，需要用你自己的证书生成。没有这个文件时构建出来的发布包不带签名。
你自己签名的安装包不能覆盖安装官方发布的 AI Pilot（签名不同）。

注意：`android/gradle.properties` 里的 `extra-gen-snapshot-options=--compiler-passes=-LICM` 用来规避
Dart 3.12–3.13 AOT 编译的一个崩溃问题（见 [docs/aot-null-load-crash.md](docs/aot-null-load-crash.md)），不要删。

可选的编译参数（`--dart-define`，正式包都不带）：`AIP_SELFTEST`、`AIP_DIAG`，以及只在自检包里生效的
`AIP_ASR_URL` / `AIP_ASR_TOKEN`。环境变量 `AIP_ID_SUFFIX`、`AIP_LABEL` 可以给调试包换包名后缀和显示名。

测试：`flutter test test/aip`（用本机的假服务；需要真实服务的少数用例默认跳过）。

---

## English

This is the source code of the **AI Pilot Android app**, a modified version of
[Kelivo](https://github.com/Chevey339/kelivo). It is not an official Kelivo release.
It is published under the GNU AGPL-3.0, the same license as Kelivo.

- This release corresponds to **AI Pilot Android 0.2.14** (`0.2.14+28`, tag `v0.2.14`).
- Upstream base: Kelivo commit `fe41aaf5` (2026-11-22). See [MODIFICATIONS.md](MODIFICATIONS.md) for the list of
  modified files and dates.
- The Pilot Chat desktop app is built from the same codebase; its source will be added here when it is released.
- License: [AGPL-3.0](LICENSE). Upstream copyright notices are kept unchanged. The Kelivo name and
  icons belong to their authors and are not used by AI Pilot.
- **No keys are included**: no API keys, accounts, passwords, signing keys or keystore passwords.
  Tests use hard-coded fake data only.

Build with Flutter 3.47.6 (Dart 3.13.5), JDK 17 and Android SDK 36 / NDK 28.2.13676358:

```bash
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64 --split-per-abi
```

Release signing reads `android/key.properties` (`storeFile`, `storePassword`, `keyAlias`,
`keyPassword`), which you must create with your own keystore. Do not remove the `-LICM` option in
`android/gradle.properties`; it works around a Dart AOT crash.
