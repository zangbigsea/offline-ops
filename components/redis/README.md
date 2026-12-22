# Redis 离线交互式管理脚本

[install.sh](install.sh) 是一个纯 POSIX `#!/bin/sh` 编写的零网络 Redis 核心安装与管理脚本，支持交互式菜单与命令行参数两种模式。

## 适用环境

- **Linux 发行版**：CentOS / RHEL / Rocky / Alma / Fedora / openEuler / Kylin / UOS / Debian / Ubuntu / SUSE / Alpine 等
- **Init 系统**：自动适配 `systemd`、`OpenRC`、`SysVinit` 及无 init 容器直接守护模式
- **编译器兼容**：自动探测 `-flto=auto`（老版本 GCC 自动回退 `-O2`）；默认 `jemalloc` 失败时自动回退 `MALLOC=libc`
- **默认编译范围**：仅编译 Redis 核心（`make -C src USE_SYSTEMD=no`），跳过 Rust/CMake 等重型内置模块

## 准备离线包

请参考 [versions.env](versions.env) 在有网机器下载源码包（默认适配 Redis `8.12.2`），与 `install.sh` 放在同一目录：

```text
deploy-redis/
├── install.sh
├── redis-stable.tar.gz
└── offline_pkgs/         # 可选：若目标机缺少 gcc/make/tar/gzip/ar，可放入离线 .rpm/.deb/.apk 包
```

## 交互式与命令行用法

```bash
# 交互式主菜单（推荐）
sudo sh install.sh

# 直接进入指定操作
sudo sh install.sh --install
sudo sh install.sh --configure
sudo sh install.sh --uninstall
sudo sh install.sh --status

# 非交互脚本化安装
sudo sh install.sh --install --port 6380 --bind 127.0.0.1 --maxmemory 2gb --persistence hybrid -y
```

### 常用参数

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--port <port>` | `6379` | 监听端口（1-65535，安装/改配时自动检测占用） |
| `--bind <addr>` | `0.0.0.0` | 绑定地址（仅本机访问可填 `127.0.0.1`） |
| `--password <pass>` | 自动生成 24 位 `[A-Za-z0-9]` | 访问密码 |
| `--maxmemory <size>` | 不限制 | 最大内存限制（如 `512mb`、`2gb`） |
| `--maxmemory-policy <pol>` | `noeviction` | 内存淘汰策略（仅设置 `maxmemory` 时生效） |
| `--persistence <mode>` | `hybrid` | 持久化模式：`hybrid`（RDB+AOF）/ `rdb` / `none` |
| `--tarball <path>` | `./redis-stable.tar.gz` | 指定源码包路径 |
| `--pkgs-dir <dir>` | 自动检查 `./offline_pkgs` `./pkgs` `./deps` | 指定本地离线依赖包目录 |
| `-y`, `--yes` | 关闭 | 非交互确认模式 |

## 安装后路径与安全规范

- 二进制文件：`/usr/local/bin/redis-server`、`/usr/local/bin/redis-cli`
- 配置文件：`/etc/redis/redis.conf`（`0640`，`redis:redis`）
- 数据目录：`/var/lib/redis`（`0750`，`redis:redis`）
- 日志文件：`/var/log/redis/redis.log`（`0750`，`redis:redis`）
- PID 文件：`/run/redis/redis.pid`（无 `/run` 时使用 `/var/run/redis/redis.pid`）
- 汇总信息：`/etc/redis/redis-install-info.txt`（`0600`，`root:root`）
- 运行用户：专用无登录权限系统用户 `redis`

> **改配与卸载保护**
> - `--configure` 修改前自动备份为 `/etc/redis/redis.conf.bak.<时间戳>`；重启或健康检查失败时自动回滚至原配置并恢复运行。
> - `--uninstall` 需二次确认，且数据目录、日志目录与 `redis` 系统用户默认全部**保留**。

## 安装后验证

```bash
# 查看状态与保存的连接信息
sudo sh install.sh --status
systemctl status redis.service

# 检查监听端口与运行用户
sudo ss -lntp | grep redis
ps -ef | grep '[r]edis-server'

# 验证鉴权（无密码应返回 NOAUTH，带密码应返回 PONG）
/usr/local/bin/redis-cli -h 127.0.0.1 -p 6379 ping
/usr/local/bin/redis-cli -h 127.0.0.1 -p 6379 --no-auth-warning -a '<密码>' ping

# 检查日志与内核参数
sudo tail -n 30 /var/log/redis/redis.log
sysctl vm.overcommit_memory net.core.somaxconn
```
