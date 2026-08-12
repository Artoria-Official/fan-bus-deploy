# fan-bus-deploy

[应援大巴冲冲冲](https://github.com/peter218/fan-bus-rhythm-rush) 的部署仓库。
应用仓库只负责代码，部署方式（Dockerfile、compose、Nginx、证书）全部在这里维护，
改部署配置不需要动应用仓库。

生产环境以本仓库为准。应用仓库里也有一份 `Dockerfile` / `docker-compose.yml`，
那是本地开发调试用的，部署时会被本仓库的同名文件覆盖。

## 架构

```
公网 :80  ──301──▶  :443 (nginx 容器, TLS 终结)
                      │  proxy_pass
                      ▼
                 fan-bus:3000 (Next.js standalone，不对外暴露端口)
                      │
                      ▼
              fan_bus_data 卷 (排行榜 SQLite)
```

| 服务 | 端口 | 说明 |
| --- | --- | --- |
| `nginx` | `80`、`443` | 80 全量跳转 443；443 用阿里云证书做 TLS 终结，反代到应用 |
| `fan-bus` | 无对外映射 | 仅 compose 内网可达，公网碰不到 3000 |

## 目录

```
.
├── deploy.sh                    # 部署入口
├── .env                         # 本地配置，不入 git（从 .env.example 复制）
├── docker/
│   ├── Dockerfile               # 生产构建，部署时覆盖进源码
│   ├── .dockerignore
│   └── docker-compose.yml
├── nginx/
│   └── default.conf.template    # 启动时用 .env 的 SERVER_NAME 渲染
└── workspace/src/               # deploy.sh 自动 clone 的源码，不入 git
```

证书不在本仓库内，放在 `.env` 里 `CERTS_DIR` 指定的绝对路径（默认 `/etc/ssl/fan-bus`），
运行时只读挂载进 nginx 容器的 `/etc/nginx/certs`。这样私钥不会有被误提交的风险。

## 首次部署

前置条件：ECS 已装 Docker 与 Docker Compose v2、Git；安全组放行 `80` 与 `443`；
域名 `idolbus.cn` 已解析到 ECS 公网 IP。

```bash
git clone <本仓库地址> fan-bus-deploy
cd fan-bus-deploy
cp .env.example .env
vim .env                     # 重点确认 COMPOSE_PROJECT_NAME，见下方警告
```

放置证书 —— 在阿里云 SSL 证书控制台下载 **Nginx** 格式，解压后重命名放到 `CERTS_DIR`：

```bash
sudo mkdir -p /etc/ssl/fan-bus
sudo cp /path/to/xxx.pem /etc/ssl/fan-bus/server.pem     # 证书链
sudo cp /path/to/xxx.key /etc/ssl/fan-bus/server.key     # 私钥
sudo chmod 644 /etc/ssl/fan-bus/server.pem
sudo chmod 600 /etc/ssl/fan-bus/server.key
```

证书是运行时挂载的，不打进镜像，所以跟构建没有先后依赖；但 `deploy.sh` 会在开头
校验证书存在，缺文件直接退出，**先放证书再跑 deploy.sh**。

然后：

```bash
chmod +x deploy.sh
./deploy.sh
```

脚本会 clone 源码 → 覆盖构建文件 → 构建镜像 → 起 nginx 和应用 → 等健康检查通过。
完成后访问 <https://idolbus.cn/>。

## ⚠️ COMPOSE_PROJECT_NAME 不能随手改

排行榜数据卷的实际名字是 `<COMPOSE_PROJECT_NAME>_fan_bus_data`。
Docker Compose 默认拿所在目录名当项目名，换到本仓库目录跑就会创建一个**新的空卷**，
表现为「排行榜数据全没了」。

所以 `.env` 里必须把 `COMPOSE_PROJECT_NAME` 固定成服务器上原有的值。查询方法：

```bash
docker volume ls | grep fan_bus
# 输出 local  fan-bus-rhythm-rush_fan_bus_data
#            ^^^^^^^^^^^^^^^^^^^ 这段就是 COMPOSE_PROJECT_NAME
```

原来的容器停掉即可（`docker compose down` 于旧目录执行），卷会被本仓库接管，数据不动。

## 日常操作

| 场景 | 命令 |
| --- | --- |
| 发布新版本 | 改 `.env` 的 `APP_REF`（或保持 `main`），`./deploy.sh` |
| 只改部署配置 | 改本仓库文件后 `./deploy.sh` |
| 换域名 | 改 `.env` 的 `SERVER_NAME`，`./deploy.sh` |
| 换证书 | 覆盖 `$CERTS_DIR` 下两个文件，`docker compose --env-file .env -f docker/docker-compose.yml restart nginx` |
| 看日志 | `docker compose --env-file .env -f docker/docker-compose.yml logs -f` |
| 停服务 | `docker compose --env-file .env -f docker/docker-compose.yml down`（**不加 `-v`**，加了会删数据卷） |

> ⚠️ 手敲 `docker compose` 时 **`--env-file .env` 不能省，且必须在仓库根目录执行**。
> compose 的 project directory 是 compose 文件所在的 `docker/` 而不是仓库根目录，
> 根目录的 `.env` 不会被自动加载；漏了它项目名会退化成 `docker`，指向一个空的
> `docker_fan_bus_data` 卷。`deploy.sh` 里已经带上了，走脚本不用管。

`APP_REF` 支持分支、tag 和 commit，填 commit 或 tag 即可回滚到指定版本。

## 环境变量

| 变量 | 示例 | 说明 |
| --- | --- | --- |
| `APP_REPO` | `https://github.com/peter218/fan-bus-rhythm-rush` | 源码仓库地址 |
| `APP_REF` | `main` | 要部署的分支 / tag / commit |
| `SERVER_NAME` | `idolbus.cn www.idolbus.cn` | Nginx `server_name`，多个用空格分隔 |
| `CERTS_DIR` | `/etc/ssl/fan-bus` | 证书目录**绝对路径**，需含 `server.pem` 和 `server.key` |
| `COMPOSE_PROJECT_NAME` | `fan-bus-rhythm-rush` | 决定数据卷名，见上方警告 |

## 备份

排行榜全部在 `<COMPOSE_PROJECT_NAME>_fan_bus_data` 卷里，重建容器不会清空，
但删卷或换服务器会丢。备份：

```bash
. ./.env                     # 交互 shell 里 COMPOSE_PROJECT_NAME 是空的，先读进来
docker run --rm -v "${COMPOSE_PROJECT_NAME}_fan_bus_data:/data:ro" \
  -v "$PWD:/backup" alpine \
  tar czf /backup/fan-bus-data-$(date +%F).tar.gz -C /data .
```

## 备注

- 大陆 ECS 上用 80/443 对外提供域名服务需要完成 ICP 备案，否则会被拦截。
- 证书由阿里云免费签发，有效期通常 3 个月，到期前需手动更换（见「换证书」）。
