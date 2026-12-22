# java-stack-offline-installer

面向 Java 技术栈的**离线优先、跨 Linux 发行版、交互式一键安装脚本集合**。

所有脚本坚持纯 POSIX `#!/bin/sh`（`set -eu`）与纯 LF 换行符编写，全程零网络请求，适用于内网服务器、客户现场及国产信创 Linux 环境（Debian / Ubuntu / CentOS / RHEL / Rocky / Alma / openEuler / Kylin / UOS / SUSE / Alpine）。

## 组件列表

| 组件 | 脚本路径 | 状态 | 说明 |
| :--- | :--- | :--- | :--- |
| **Redis** | [components/redis/install.sh](components/redis/install.sh) | ✅ 已完成 | 离线源码编译核心（跳过模块），支持交互安装、在线改配（备份+自动回滚）、安全卸载、状态查看；CentOS 实测通过 |
| **JDK** | [components/jdk/install.sh](components/jdk/install.sh) | ✅ 已完成 | 固定扫描 `packages/` 目录下 JDK 包（`.tar.gz`/`.tgz`/`.tar.xz`/`.tar.bz2`/`.zip`/`.rpm`），交互选择安装、架构校验、`JAVA_HOME`/`PATH` 配置与多版本切换 |
| **PostgreSQL** | [components/postgresql/install.sh](components/postgresql/install.sh) | ✅ 已完成 | 固定扫描 `packages/` 源码包安装、随机超管密码、`pg_hba.conf` 远程访问、内存参数自动推荐调优、改配自动备份回滚 |
| **Nginx 等** | `components/` | 📋 按需扩展 | Nginx、Maven、Kafka、MinIO、Nacos 等 Java 生态常用组件 |

## 目录结构

```text
java-stack-offline-installer/
├── .gitattributes             # 强制 shell/配置/文档使用 LF 换行符
├── .gitignore                 # 忽略大安装包 (*.tar.gz/*.rpm/*.deb/*.apk) 与构建产物
├── LICENSE                    # MIT 协议
├── README.md                  # 项目总览与快速开始
├── components/
│   ├── jdk/
│   │   ├── install.sh         # JDK 离线扫描选择与环境变量配置脚本
│   │   ├── versions.env       # 推荐 LTS 版本与官方下载参考
│   │   └── README.md          # JDK 详细使用与验证说明
│   ├── postgresql/
│   │   ├── install.sh         # PostgreSQL 离线交互式管理脚本
│   │   ├── versions.env       # 推荐版本与官方下载元数据
│   │   └── README.md          # PostgreSQL 详细使用与验证说明
│   └── redis/
│       ├── install.sh         # Redis 离线交互式管理脚本
│       ├── versions.env       # 推荐版本与官方下载元数据
│       └── README.md          # Redis 详细使用与验证说明
├── tests/
│   ├── test_jdk.sh            # JDK POSIX sh 自动化单元测试
│   ├── test_postgresql.sh     # PostgreSQL POSIX sh 自动化单元测试
│   └── test_redis.sh          # Redis POSIX sh 自动化单元测试
└── .github/
    └── workflows/
        └── ci.yml             # LF 校验 + sh/bash 语法检查 + ShellCheck + 单元测试
```

## 设计原则

- **大安装包不进 Git**：源码包、JDK 压缩包及离线 `.rpm` / `.deb` / `.apk` 依赖包均通过 `.gitignore` 忽略，请按各组件 `versions.env` 在有网环境提前下载后拷入目标服务器。
- **零网络离线优先**：安装过程绝不访问公网；缺少编译工具时优先尝试同目录 `offline_pkgs/`、`pkgs/`、`deps/` 下的本地依赖包。
- **统一安全规范**：有鉴权组件默认生成 24 位 `[A-Za-z0-9]` 随机密码并保存到 `0600` 权限信息文件；改配自动备份并在健康检查失败时自动回滚；卸载默认保留数据目录、日志目录和系统用户。
- **不强改防火墙**：仅在汇总信息中输出对应防火墙（`firewalld` / `ufw` / `iptables`）放行提示命令。

## 快速开始

### Redis

将 `components/redis/install.sh` 与 `redis-stable.tar.gz` 上传到目标 Linux 服务器同一目录（若缺少 `gcc`/`make`，可把对应离线 `.rpm`/`.deb`/`.apk` 包放进同目录 `offline_pkgs/` 文件夹），执行：

```bash
# 进入交互式主菜单（推荐）
sudo sh install.sh

# 非交互脚本化安装示例
sudo sh install.sh --install --port 6379 --bind 0.0.0.0 --persistence hybrid -y
```

详细参数与验证步骤见 [components/redis/README.md](components/redis/README.md)。

### JDK

将 `components/jdk/install.sh` 上传到服务器，把 Linux JDK 安装包（`.tar.gz`/`.tgz`/`.tar.xz`/`.tar.bz2`/`.zip`/`.rpm`）放入同级 `packages/` 目录后执行：

```bash
# 进入交互式主菜单（扫描 packages/ 选择安装 / 切换版本 / 状态 / 卸载）
sudo sh install.sh

# 让当前终端立即加载环境变量
. /etc/profile.d/java.sh
java -version
```

详细参数与验证步骤见 [components/jdk/README.md](components/jdk/README.md)。

### PostgreSQL

将 `components/postgresql/install.sh` 上传到服务器，把 PostgreSQL 源码包（如 `postgresql-16.8.tar.gz`）放入同级 `packages/` 目录（缺少编译工具时可把离线依赖包放入 `offline_pkgs/`），执行：

```bash
# 进入交互式主菜单（推荐）
sudo sh install.sh

# 非交互脚本化安装示例
sudo sh install.sh --install --port 5432 --remote-cidr 10.0.0.0/8 --max-connections 300 -y
```

详细参数与验证步骤见 [components/postgresql/README.md](components/postgresql/README.md)。

## 本地测试

```bash
sh tests/test_redis.sh components/redis/install.sh
sh tests/test_jdk.sh components/jdk/install.sh
sh tests/test_postgresql.sh components/postgresql/install.sh
```

## 开源协议

[MIT License](LICENSE)
