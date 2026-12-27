# WispW APT Repository

WispW 项目的第三方 APT 软件源：

```text
https://repo.wennie99s.top
```

当前提供：

- `hostnamefetch`

不是 Debian/Ubuntu 官方仓库。

## 安装

```sh
sudo install -d -m 0755 /etc/apt/keyrings

curl -fsSL https://repo.wennie99s.top/wispw-archive-keyring.gpg \
  | sudo tee /etc/apt/keyrings/wispw.gpg >/dev/null

echo "deb [signed-by=/etc/apt/keyrings/wispw.gpg] https://repo.wennie99s.top stable main" \
  | sudo tee /etc/apt/sources.list.d/wispw.list

sudo apt update
sudo apt install hostnamefetch
```

公钥指纹：

```text
EC40 94DD 2B7D A593 94CC  65F9 5FF3 4D62 F749 ABA6
```

升级：

```sh
sudo apt update && sudo apt upgrade
```

## 仓库说明

- `.deb` 归档在本仓库 GitHub Releases，并同步到 Pages 的 `pool/`
- Pages 只保留每个包每个架构的最新版本；历史版本请从对应 Release 下载
- 索引位于 `dists/stable/main/`：
  - `binary-all/Packages`：`Architecture: all` 包
  - `binary-amd64/Packages`、`binary-arm64/Packages` 等：对应架构专属包
    + 所有 `Architecture: all` 包
  - 其他常见架构也会生成索引（包含 `Architecture: all` 包），避免
    `apt update` 报 “doesn't support architecture” 提示
- 支持 Debian 12/13、Ubuntu 22.04/24.04/26.04
- 多架构包默认要求同一 release 同时提供 `amd64` 与 `arm64`
  （可通过 `SUPPORTED_ARCHES` 配置）

## 发布契约

Release tag 为 `<package>-v<version>`；同一 release 内所有 `.deb` 的
`Package` 与 `Version` 必须一致。

### Architecture: all（兼容旧格式）

- 附件：`<package>.deb`
- Release 正文：

```text
Package: hostnamefetch
Version: 2026.11.24.1-1
SHA256: <sha256>
```

### 多架构 / 新格式

- 附件：`<package>_<version>_<arch>.deb`，例如
  `wispwfrp-client_1.2.3-1_amd64.deb`、`wispwfrp-client_1.2.3-1_arm64.deb`
- 非 `all` 包每个 release 必须包含 `SUPPORTED_ARCHES`（默认
  `amd64 arm64`）中的全部架构，缺少或多出架构都会导致构建失败
- `Architecture: all` 包也可使用新格式 `<package>_<version>_all.deb`
- Release 正文按附件分空行块，每块包含 `Package`、`Version`、
  `Architecture`、`SHA256`：

```text
Package: wispwfrp-client
Version: 1.2.3-1
Architecture: amd64
SHA256: <sha256>

Package: wispwfrp-client
Version: 1.2.3-1
Architecture: arm64
SHA256: <sha256>
```

`scripts/build-repo.sh` 会校验 tag、附件名、`.deb` 控制信息、正文块与
SHA256 是否一致，并按 `(package, architecture)` 选取最新版本。

## 维护

- 生成元数据：`scripts/build-repo.sh`
- 构建逻辑离线测试：`bash scripts/test-build-repo.sh`
- 本地验证：`scripts/test-repo.sh`
- Pages 自动发布：`.github/workflows/publish.yml`
