# PostgreSQL 离线交互式管理脚本

[install.sh](install.sh) 是一个纯 POSIX `#!/bin/sh` 编写的零网络 PostgreSQL 源码编译安装与管理脚本，遵循仓库统一规范：固定扫描同级 `packages/` 目录、随机 24 位超管密码、`pg_hba.conf` 远程访问控制、按主机内存自动推荐调优参数、改配自动备份与失败回滚、卸载保留数据与系统用户。

## 准备离线包

参考 [versions.env](versions.env)，将 PostgreSQL 源码包放入脚本同级 `packages/` 目录（如果目录为空或不存在，脚本会自动创建并提示上传）：

```text
deploy-postgresql/
├── install.sh
├── packages/
│   └── postgresql-16.8.tar.gz
└── offline_pkgs/         # 可选：若目标机缺少 gcc/make/tar，可放入离线 .rpm/.deb/.apk 包
```

> 离线环境若缺少 `readline`/`zlib`/`icu` 开发头文件，脚本会自动降级追加 `--without-readline` / `--without-zlib` / `--without-icu` 完成编译。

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
sudo sh install.sh --install --port 5432 --remote-cidr 10.0.0.0/8 --max-connections 300 -y
```

### 常用参数

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--dir <dir>` | 脚本同级 `packages/` 目录 | 固定扫描目录 |
| `--file <path>` | 无 | 直接指定源码包路径（跳过扫描） |
| `--pkgs-dir <dir>` | 自动检查 `offline_pkgs` `pkgs` `deps` | 离线依赖包目录 |
| `--prefix <dir>` | `/usr/local/pgsql` | 程序安装目录 |
| `--data-dir <dir>` | `/var/lib/postgresql/data` | 数据目录（`PGDATA`） |
| `--port <port>` | `5432` | 监听端口（1-65535） |
| `--listen <addr>` | `*` | `listen_addresses` |
| `--password <pass>` | 自动生成 24 位 `[A-Za-z0-9]` | `postgres` 超级用户密码 |
| `--remote-cidr <cidr>` | `0.0.0.0/0` | `pg_hba.conf` 远程放行网段（填 `none` 关闭远程） |
| `--auth-method <method>` | `scram-sha-256`（PG 9 自动回退 `md5`） | 远程认证方式 |
| `--max-connections <n>` | `200` | 最大连接数 |
| `--shared-buffers <size>` | 按主机内存 25% 自动推荐 | `shared_buffers` |
| `--effective-cache-size <size>` | 按主机内存 50% 自动推荐 | `effective_cache_size` |
| `--work-mem <size>` | `4MB` | `work_mem` |
| `--maintenance-work-mem <size>` | `64MB` | `maintenance_work_mem` |
| `-y`, `--yes` | 关闭 | 非交互确认模式 |

## 安装后路径与安全规范

- 程序目录：`/usr/local/pgsql`
- 数据目录：`/var/lib/postgresql/data`（`0700`，`postgres:postgres`）
- 日志目录：`/var/log/postgresql`（`0750`，`postgres:postgres`）
- 汇总信息：`/etc/postgresql/postgresql-install-info.txt`（`0600`，`root:root`）
- 运行用户：专用系统用户 `postgres`
- 防火墙：仅输出放行提示命令，不强改防火墙规则

## 安装后验证

```bash
sudo sh install.sh --status
/usr/local/pgsql/bin/pg_isready -h 127.0.0.1 -p 5432
/usr/local/pgsql/bin/psql -h 127.0.0.1 -p 5432 -U postgres -c 'SELECT version();'
```
