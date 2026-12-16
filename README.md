
### 运行

容器对外只暴露 Nginx 的 `8080`：页面由 Nginx 直接提供，`/api` 转发到容器内 `127.0.0.1:18080` 的后端；PostgreSQL、Redis 同样只监听容器内回环地址，不对外暴露。

环境变量：

| 变量 | 必填 | 含义 |
| --- | --- | --- |
| `DB_PASSWORD` | 是 | 数据库密码 |
| `REDIS_PASSWORD` | 是 | Redis 密码 |
| `DB_NAME` | 否 | 数据库名，默认 `catcrm` |
| `DB_USER` | 否 | 数据库用户，默认 `catcrm` |

`DB_NAME`、`DB_USER` 只能由小写字母、数字、下划线组成。缺少必填变量，或 `/data/postgres` 没有挂载，容器会立刻退出并说明原因。

数据默认统一放在 `~/catcrm` 下；要放到别处，把 `-v` 左侧路径换成指定目录即可。先建目录，否则 Docker 会以 root 创建：

```bash
mkdir -p $HOME/catcrm/{postgres,redis,upload,logs}

docker run -d --name catcrm --restart unless-stopped \
  --stop-timeout 30 \
  --log-opt max-size=50m --log-opt max-file=3 \
  -p 18080:8080 \
  -e DB_PASSWORD='数据库密码' \
  -e REDIS_PASSWORD='Redis密码' \
  -v $HOME/catcrm/postgres:/data/postgres \
  -v $HOME/catcrm/redis:/data/redis \
  -v $HOME/catcrm/upload:/app/upload \
  -v $HOME/catcrm/logs:/app/logs \
  catcrm/catcrm:1.0.0
```

访问 `http://<host>:18080`。首次启动会初始化数据库并自动建表，容器等待后端就绪后再开放 `18080` 端口（约需几十秒，期间健康检查显示 `starting`）。如需绑定域名并开启 HTTPS，可在宿主机前置 Caddy 或 Nginx 反向代理至 `127.0.0.1:18080`。

```bash
docker logs -f catcrm
```

### 升级

容器可以随时删除重装，数据都在宿主机目录里，不会丢。用同一组 `-e` 和 `-v` 重新 `docker run`：

```bash
docker pull catcrm/catcrm:1.1.0
docker stop -t 30 catcrm   # 等 PostgreSQL、Redis 落盘后再删
docker rm catcrm
# 再执行上面的 docker run，镜像换成 1.1.0
```

- 不要用 `docker rm -f` 强杀，否则 PostgreSQL 下次启动要做崩溃恢复。


更换密码：用新的 `DB_PASSWORD`、`REDIS_PASSWORD` 重建容器即可，启动时会同步数据库用户密码。

### 数据目录

| 宿主机目录（默认） | 容器路径 | 说明 |
| --- | --- | --- |
| `~/catcrm/postgres` | /data/postgres | PostgreSQL 数据文件，必须挂载 |
| `~/catcrm/redis` | /data/redis | Redis AOF / RDB |
| `~/catcrm/upload` | /app/upload | 本地文件存储（图片、附件） |
| `~/catcrm/logs` | /app/logs | 应用日志 |


### 存储配置说明

V2 种子数据中的 `STORAGE_CONFIG` 已改为本地存储（`type=0`，路径 `upload`，按进程工作目录解析）：

- 容器内 `WORKDIR=/app` → 文件落在 `/app/upload`
- 本地在 `backend/` 目录启动 → 文件落在 `backend/upload`