# Aria2-MacOS-Builder

为 Intel 和 Apple Silicon 构建独立可运行的 macOS `aria2c` 二进制文件。

这个项目的目标是避免运行时依赖 Homebrew、MacPorts 或额外复制的第三方
`.dylib` 文件。构建脚本会从源码编译 aria2 及其第三方依赖，并尽量将这些依
赖静态链接到最终二进制中；运行时只保留正常的 macOS 系统库动态链接。

## 输出产物

构建会生成两个独立的架构专用压缩包：

- `dist/aria2c-macos-x86_64.tar.gz`
- `dist/aria2c-macos-arm64.tar.gz`

本项目刻意不生成 Universal2 二进制，这样每个平台只需要下载自己实际需要的
文件。

## 包含功能

默认构建会保留 aria2 常用协议和功能：

- HTTP、HTTPS、FTP
- BitTorrent 和 Magnet
- 通过 Expat 支持 Metalink
- 通过 libssh2 支持 SFTP
- 通过 c-ares 支持异步 DNS
- SQLite cookie 支持
- 通过 zlib 支持 gzip/deflate
- 通过 OpenSSL 支持 TLS

构建使用 `--disable-nls` 关闭翻译，以避免引入 gettext 运行时依赖。这不会
移除 aria2 的下载协议能力。

## 本机构建

要求：

- macOS
- Xcode Command Line Tools
- `curl`、`git`、`make`、`tar`、`clang`、`clang++`

下载的源码和中间构建文件默认放在 `/private/tmp/aria2-macos-builder`。这样
可以避免旧式 autotools configure 脚本在仓库路径包含空格时出现兼容性问题。
最终产物仍会写入本仓库的 `dist/` 目录。

为当前机器架构构建：

```sh
./scripts/build-aria2-macos.sh
```

指定架构构建：

```sh
ARCH=x86_64 ./scripts/build-aria2-macos.sh
ARCH=arm64 ./scripts/build-aria2-macos.sh
```

默认情况下，脚本会解析 aria2 GitHub 最新 release。也可以显式固定 aria2 版本：

```sh
ARIA2_VERSION=1.37.0 ARCH=arm64 ./scripts/build-aria2-macos.sh
```

`ARIA2_VERSION` 使用纯版本号，例如 `1.37.0`。

## macOS 兼容性

默认 deployment target：

- `x86_64`: macOS 10.15
- `arm64`: macOS 11.0

需要时可以覆盖：

```sh
MACOSX_DEPLOYMENT_TARGET=12.0 ARCH=arm64 ./scripts/build-aria2-macos.sh
```

Apple Silicon 从 macOS 11 开始支持，所以 `arm64` 无法面向更早版本。

## 依赖版本

除非设置 `ARIA2_VERSION`，否则 aria2 默认使用 GitHub 最新 release。第三方
依赖使用固定默认版本，以保证构建可复现：

| 依赖 | 变量 | 默认值 |
| --- | --- | --- |
| OpenSSL | `OPENSSL_VERSION` | `3.5.6` |
| zlib | `ZLIB_VERSION` | `1.3.2` |
| c-ares | `C_ARES_VERSION` | `1.34.6` |
| Expat | `EXPAT_VERSION` | `2.8.1` |
| SQLite | `SQLITE_AUTOCONF_VERSION` | `3530000` |
| SQLite 下载年份 | `SQLITE_YEAR` | `2026` |
| libssh2 | `LIBSSH2_VERSION` | `1.11.1` |

这些值都可以通过环境变量覆盖。

构建工作目录也可以移动：

```sh
ARIA2_BUILD_ROOT=/private/tmp/aria2-test ARCH=arm64 ./scripts/build-aria2-macos.sh
```

## GitHub Actions

`.github/workflows/build.yml` 会构建两个架构：

- 在 `macos-15-intel` 上构建 `x86_64`
- 在 `macos-15` 上构建 `arm64`

workflow 会在以下场景运行：

- 手动触发 `workflow_dispatch`

手动触发时可以输入 `aria2_version`。如果不输入，workflow 会先解析 aria2
GitHub 最新 release，并把解析出的纯版本号显式作为 `ARIA2_VERSION` 传给后续
构建步骤。

解析版本后，workflow 会先检查本仓库是否已经存在同版本 GitHub Release。如果
`release-<version>` 已存在，后续构建和发布步骤会直接跳过；如果不存在，则构
建两个架构，上传 workflow artifact，并在两个架构都构建完成后自动创建 Release
并上传产物。Release tag 固定为官方格式 `release-<version>`，Release name 固
定为 `aria2 <version>`，不能在 Actions 启动时手动覆盖。

## 运行时检查

构建完成后，脚本会运行：

```sh
file dist/aria2c-macos-<arch>
dist/aria2c-macos-<arch> --version
otool -L dist/aria2c-macos-<arch>
```

如果 `otool -L` 显示二进制依赖 Homebrew、MacPorts、本地构建目录或其他非系
统包路径下的动态库，构建会失败。

默认 OpenSSL 构建下，预期的动态链接只应包含 macOS 系统库，例如
`libSystem.B.dylib`、`libc++.1.dylib` 和 `Security.framework`。OpenSSL、
zlib、c-ares、SQLite、Expat、libssh2 等第三方库不应出现在 `otool -L` 中。
