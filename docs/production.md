# 单机生产环境持续部署

`master` 的推送和手动运行都会执行 Django、前端和容器测试。仓库变量 `PRODUCTION_DEPLOY_ENABLED` 默认关闭，缺省时只跑测试。启用后，全部测试通过的提交会构建为 `ghcr.io/zch0/djangoblog:<完整提交 SHA>`，服务器按镜像摘要部署。旧的多架构 Docker 工作流保留了 `dev` 推送和手动入口。

此方案面向空白的 Linux AMD64 主机。使用同机已有的 HTTPS 反向代理，更新时允许短暂停机。首次启动会创建空的 MySQL 8.4 数据库、独立应用账号和 Redis 7 缓存，使用 Whoosh 搜索。不会导入开发机的 SQLite、管理员或测试数据。

## 1. 准备服务器

安装 Docker Engine、系统级 Compose V2 插件（建议 2.24 或更新）、Bash、OpenSSL、curl、tar、gzip 和 flock。确保主机能访问 GHCR 和 Docker Hub，GitHub 托管运行器能连接主机的 SSH 端口。预留足够空间存放镜像、数据和备份，发布前会检查部署目录至少有 1 GiB 可用。

以专用账号 `deploy` 为例，使用一对专门的 SSH 密钥，将公钥安装到该用户的 `~/.ssh/authorized_keys`。限制该账号的访问范围，Docker 管理权限等同于主机 root 权限。首次由管理员准备目录。

```bash
sudo install -d -m 700 -o deploy -g deploy /opt/djangoblog
```

用部署账号检查以下命令。确认 Docker 项目名 `djangoblog`、同名前缀的数据卷和回环端口 8000 没有被其他应用占用。

```bash
docker info
docker compose version
docker compose ls
docker volume ls --filter name=^djangoblog_
```

## 2. 配置反向代理

DNS 和证书由现有代理管理，公网 HTTP 应重定向到 HTTPS。将以下内容放入对应域名的 Nginx HTTPS 虚拟主机，先检查配置，再重载代理。外层代理负责 HSTS 策略。

```nginx
location / {
    client_max_body_size 20m;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_pass http://127.0.0.1:8000;
}
```

Compose 中的 Nginx 仅发布到 `127.0.0.1:8000`，统一处理静态资源、上传文件和动态请求。它把到达该入口的请求视为 HTTPS。不要直接向公网暴露这个端口、Gunicorn、MySQL 或 Redis。若代理记录访问日志，避免记录上传接口的签名查询参数。

## 3. 配置 GitHub

先保持仓库变量关闭，将工作流合并到 `master` 并确认 CI 通过。在 **Settings → Environments** 创建 `production`，部署分支仅允许 `master`。需要全自动发布时不设置人工审批。使用以下配置，密钥不进入 Git 仓库。

| 位置 | 名称 | 内容 |
| --- | --- | --- |
| 仓库 Actions Variables | `PRODUCTION_DEPLOY_ENABLED` | 仅在准备好发布后设为 `true` |
| production Variables | `PRODUCTION_DOMAIN` | 例如 `blog.example.org`，小写域名，不含协议、端口或路径 |
| production Secrets | `PRODUCTION_HOST` | SSH 主机名或 IPv4 地址 |
| production Secrets | `PRODUCTION_PORT` | 可选，默认 `22` |
| production Secrets | `PRODUCTION_USER` | 部署账号，例如 `deploy` |
| production Secrets | `PRODUCTION_SSH_KEY` | 专用无交互 SSH 私钥完整内容，保留换行 |
| production Secrets | `PRODUCTION_KNOWN_HOSTS` | 已核验的服务器 ED25519 主机公钥或完整的 `known_hosts` 记录 |

建议在可信的服务器控制台运行下面的命令，将输出中以 `ssh-ed25519` 开头的整行直接填入 `PRODUCTION_KNOWN_HOSTS`。脚本会根据 `PRODUCTION_HOST` 和 `PRODUCTION_PORT` 补齐主机字段。请使用服务器的主机公钥，部署账号的登录公钥只用于 `authorized_keys`。

```bash
cat /etc/ssh/ssh_host_ed25519_key.pub
```

如果已经配置了完整的 `known_hosts` 记录，脚本会原样保留其主机绑定。主机名必须与 `PRODUCTION_HOST` 一致，非默认端口使用方括号。

```text
host.example.org ssh-ed25519 <主机公钥>
[host.example.org]:2222 ssh-ed25519 <主机公钥>
```

若部署步骤返回 SSH 退出码 `255`，请查看该步骤中退出码前的错误信息。脚本会自动处理 Windows 换行和文本形式的 `\n`，并在连接前校验私钥与主机记录。

| 错误 | 处理方法 |
| --- | --- |
| `Load key` 或 `error in libcrypto` | 检查 `PRODUCTION_SSH_KEY` 是否包含无口令私钥的全部内容和首尾标记。 |
| `Host key verification failed` | 从可信服务器控制台重新核验主机公钥，检查 `PRODUCTION_KNOWN_HOSTS` 中的主机和端口。不要关闭主机校验。 |
| `Permission denied (publickey)` | 确认 `PRODUCTION_USER` 的 `~/.ssh/authorized_keys` 包含部署私钥对应的公钥，并检查该用户对目录和文件的所有权。 |
| `Connection refused` 或 `Connection timed out` | 核对 SSH 监听端口、防火墙以及 GitHub 托管运行器到主机的可达性。 |

确保 Actions 有权发布 GHCR 包。如果包已经存在，在包设置的 **Manage Actions access** 中授予当前仓库写入权限。发布任务使用具有 `packages: write` 权限的临时令牌。服务器通过 SSH 标准输入接收部署任务的 `packages: read` 令牌，退出时清除临时 Docker 配置。无需在服务器保存 GitHub 个人令牌。

## 4. 首次启用和验证

设置仓库变量为 `true` 本身不会触发发布。下次推送到 `master` 时自动发布，也可在 **Actions → 自动部署到生产环境 → Run workflow** 选择 `master`。手动运行同样检查开关和测试结果。串行发布开始前会核对远端分支，过期提交不会连接生产机。

首次发布会创建权限为 `600` 的 `/opt/djangoblog/.env`，其中保存随机生成的 Django 密钥、应用数据库密码和 MySQL root 密码。请加密异地备份此文件。后续版本会复用它，直接修改文件不会自动轮换已有数据库中的密码。

服务器会在最长 300 秒内检查健康接口、首页及其引用的 Vite 脚本。首次成功后用部署账号创建管理员，单独验证公网域名、HTTPS 和后台登录。

```bash
cd /opt/djangoblog
./current/compose.sh ps
./current/compose.sh exec web python manage.py createsuperuser
curl -fsS https://blog.example.org/health/
```

## 5. 更新、回滚和故障处理

每个版本位于 `releases/<运行编号>-<尝试次数>-<提交 SHA>`。其中的 `release.env` 记录镜像摘要、站点域名和版本号。`current` 和 `previous` 指向最近的两个成功版本。服务器先拉取镜像，再停应用、备份数据库、执行已提交的迁移、收集并压缩静态资源，最后启动服务。容器重启不会自动生成或执行迁移。

- **拉取失败**　旧版继续运行。检查镜像权限、磁盘空间和网络。
- **备份或健康检查失败**　若未执行数据库迁移，会尝试恢复旧镜像和对应静态资源。工作流仍报告失败。首次安装没有旧版可恢复。
- **涉及迁移的发布失败**　MySQL 可能已经提交了部分结构变更。脚本停掉应用并保留 `migration-pending`，后续发布会被阻止。先关闭仓库开关，检查失败版本和备份，在隔离库验证迁移或恢复方案。确认数据库与要运行的代码兼容后再移走标记、重新启用并发布。不要直接覆盖在线数据库。
- **手动回滚**　先关闭自动发布，确认当前没有发版任务。仅在相邻版本间没有数据库迁移且旧镜像和资源仍在本机时，可执行下面的回滚命令。回滚也会先备份数据库并检查服务。

```bash
cd /opt/djangoblog
./current/compose.sh logs --tail=100 web nginx
./current/compose.sh ps
readlink current
readlink previous
bash previous/deploy.sh rollback
```

若首次部署失败，没有 `current`，可用 `./releases/<版本号>/compose.sh ps -a` 和对应的 `logs` 命令诊断。避免在公开日志中输出 `docker compose config` 的完整结果。使用 `config --quiet` 做配置检查。

`backups/*.sql.gz` 为更新前的数据库逻辑备份。另行定期备份 `djangoblog_uploads`、`djangoblog_user_static` 和服务器密钥，验证异地恢复。MySQL、Whoosh 和日志卷也独立于应用容器。按磁盘使用量安排旧备份、镜像和版本静态卷的清理，保留当前与上一版本。不要执行 `down -v` 或无差别清理数据卷。
