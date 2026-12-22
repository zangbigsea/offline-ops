# JDK 离线交互式管理脚本

[install.sh](install.sh) 是一个纯 POSIX `#!/bin/sh` 编写的零网络 JDK 安装与多版本管理脚本，支持自动扫描目录下的 JDK 安装包（含 `.tar.gz` / `.tgz` / `.tar.xz` / `.tar.bz2` / `.zip` / `.rpm`）、交互式选择安装、自动配置 `JAVA_HOME` / `PATH` 环境变量与多版本切换。

## 适用环境

- **Linux 发行版**：CentOS / RHEL / Rocky / Alma / Fedora / openEuler / Kylin / UOS / Debian / Ubuntu / SUSE / Alpine 等
- **支持安装包格式**：`.tar.gz`、`.tgz`、`.tar.xz`、`.tar.bz2`、`.zip`、`.rpm`
  - 自动过滤 `jdk-8u162-windows-x64.exe` 等非 Linux 安装包
  - 自动识别主机与安装包架构（`x64` / `aarch64`）并给出匹配提示；误选不匹配架构时会提示确认
  - `.rpm` 包默认通过 `rpm2cpio` + `cpio` 解压至统一安装目录，避免多个版本（如 `jdk-8u202` 与 `jdk-8u511`）通过 `rpm -ivh` 安装时互相冲突或覆盖

## 准备离线包

脚本固定只扫描同级 `packages/` 目录（也可通过 `--dir` 指定其他固定目录）。如果目录为空或不存在，脚本会自动创建并提示你上传安装文件：

```text
deploy-jdk/
├── install.sh
└── packages/
    ├── jdk-8u202-linux-x64.rpm
    ├── jdk-8u511-linux-x64.rpm
    ├── jdk-8u511-linux-aarch64.rpm
    └── OpenJDK17U-jdk_x64_linux.tar.gz
```

## 交互式与命令行用法

```bash
# 交互式主菜单（推荐）
sudo sh install.sh

# 直接扫描并选择安装
sudo sh install.sh --install
sudo sh install.sh --install --dir /opt/packages

# 指定安装包非交互安装
sudo sh install.sh --install --file ./jdk-8u511-linux-x64.rpm -y

# 多版本切换 / 状态查看 / 卸载
sudo sh install.sh --switch
sudo sh install.sh --status
sudo sh install.sh --uninstall
```

### 常用参数

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--dir <dir>` | 脚本同级 `packages/` 目录 | 指定固定扫描目录 |
| `--file <path>` | 无 | 直接指定要安装的 JDK 安装包路径（跳过扫描选择） |
| `--install-dir <dir>` | `/usr/local/java` | JDK 安装根目录 |
| `--profile <path>` | `/etc/profile.d/java.sh` | 环境变量配置文件路径 |
| `--no-env` | 关闭 | 跳过环境变量配置文件写入 |
| `--no-alternatives` | 关闭 | 跳过 `update-alternatives` / `alternatives` 注册 |
| `-y`, `--yes` | 关闭 | 非交互确认模式（仅扫描到 1 个包或指定 `--file` 时自动安装） |

## 安装后路径与环境变量

- 安装目录：`/usr/local/java/<jdk目录名>`（可多版本共存）
- 默认软链：`/usr/local/java/current` -> 当前激活的 JDK 目录
- 环境变量：`/etc/profile.d/java.sh`（自动写入 `JAVA_HOME`、幂等前置 `$JAVA_HOME/bin` 到 `PATH`；若存在 `$JAVA_HOME/jre` 则一并导出 `JRE_HOME`）
- 系统命令：若系统存在 `update-alternatives` / `alternatives` 且为 root，自动注册 `java`、`javac`、`jar`、`keytool`

## 安装后验证

```bash
# 让当前终端立即加载环境变量
. /etc/profile.d/java.sh

# 验证版本与环境变量
echo "$JAVA_HOME"
java -version
javac -version

# 查看已安装版本列表
sudo sh install.sh --status
```
