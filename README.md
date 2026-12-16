# 招财猫CRM

专为中小企业打造的客户关系管理（CRM）系统，帮助企业把**线索、客户与公海池、联系人、跟进记录、商机、产品、合同、订单、回款、发票、自定义表单和经营看板**全流程管起来，防止销售离职带走客户、避免撞单内耗，让业绩与现金流一目了然。

- **官方网站**：[https://catcrm.net](https://catcrm.net)
- **免费云端版**：[https://catcrm.cn](https://catcrm.cn)（无需部署，1 分钟注册，免费使用）
- **使用文档**：[快速上手指南](https://catcrm.net/docs/getting-started) · [本地部署说明](https://catcrm.net/docs/local-deploy)
- **仓库地址**：[https://gitee.com/catcrm/aicrm](https://gitee.com/catcrm/aicrm)

---

## 核心功能

### 1. 获客与客户资产沉淀
- **线索管理**：支持多渠道线索统一录入与批量导入，快速分配给销售，有意向后一键转为正式客户与商机。
- **客户与公海池**：360° 客户全景档案，录入自动查重防撞单；长期未跟进的客户按规则自动回收至公海池，盘活客户资源。
- **联系人档案**：记录客户关键决策人（老板、采购、财务等）联系方式与职务，人员交接不断层。
- **跟进记录**：电话、微信、拜访沟通全程留痕，支持附件上传与下次跟进提醒。

### 2. 商机推进与签单履约
- **商机管理**：清晰追踪商机阶段、预计成交金额与赢单概率，辅助业绩预测。
- **产品管理**：统一维护产品分类、规格编码与标准报价，规范对外报价。
- **合同管理**：集中归档合同扫描件、签署信息、有效期与审批状态，自动汇总应收与已收金额。
- **销售订单**：由客户或合同快速生成订单，串联购买明细、折扣与交付进度。

### 3. 业财回款与灵活扩展
- **回款管理**：配置分期回款计划并登记实收到账，自动冲抵合同应收款，超期未收一目了然。
- **发票管理**：规范普票/专票申请、抬头与税号信息，自动校验已开票额度，防止重复或超额开票。
- **自定义表单**：无需开发代码，后台可视化为客户、商机、合同等模块增减行业专属字段。
- **老板经营看板**：实时统计业绩排行、转化漏斗、签约与回款趋势图表。
- **多企业与权限管控**：支持多企业工作空间隔离、组织架构与按岗数据权限控制、链接邀请团队快速入驻。

---

## 版本选择

| 对比项 | 云端版（[catcrm.cn](https://catcrm.cn)） | 本地私有化部署版（本仓库） |
| --- | --- | --- |
| **上线方式** | 1 分钟注册即用，无需服务器 | Docker 单镜像一键部署，约 10 分钟上线 |
| **运维成本** | 官方统一运维与免费升级 | 企业自主维护，升级简单 |
| **数据归属** | 云端独立隔离存储 | 100% 存储在企业自有服务器或内网 |
| **适用场景** | 希望零成本快速启用的团队与中小企业 | 对商业机密、内网办公、数据合规有高要求的企业 |

---

## 本地私有化部署

官方提供一体化 Docker 镜像，内置 **Nginx、后端应用、PostgreSQL 18、Redis 8**，单容器即可运行。

- **安全隔离**：容器对外仅暴露 Nginx 的 `8080` 端口；PostgreSQL 与 Redis 仅监听容器内回环地址，不对外暴露。
- **推荐配置**：Linux 服务器或局域网主机，建议 **2 核 4G 内存及以上**，已安装 Docker。

### 1. 环境变量说明

| 变量 | 必填 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `DB_PASSWORD` | 是 | - | PostgreSQL 数据库密码 |
| `REDIS_PASSWORD` | 是 | - | Redis 认证密码 |
| `DB_NAME` | 否 | `catcrm` | 数据库名（仅允许小写字母、数字、下划线） |
| `DB_USER` | 否 | `catcrm` | 数据库用户名（仅允许小写字母、数字、下划线） |

### 2. 启动容器

数据默认统一存放在宿主机的 `~/catcrm` 目录下（如需存放在其他位置，修改 `-v` 左侧路径即可）。请先创建目录，避免 Docker 以 `root` 自动创建导致权限问题：

```bash
mkdir -p $HOME/catcrm/{postgres,redis,upload,logs}

docker run -d --name catcrm --restart unless-stopped \
  --stop-timeout 30 \
  --log-opt max-size=50m --log-opt max-file=3 \
  -p 8080:8080 \
  -e DB_PASSWORD='请替换为强密码' \
  -e REDIS_PASSWORD='请替换为强密码' \
  -v $HOME/catcrm/postgres:/data/postgres \
  -v $HOME/catcrm/redis:/data/redis \
  -v $HOME/catcrm/upload:/app/upload \
  -v $HOME/catcrm/logs:/app/logs \
  catcrm/catcrm:0.2.0
```

查看启动日志：

```bash
docker logs -f catcrm
```

首次启动会自动初始化数据库并建表，容器会等待后端就绪后再开放访问端口（约需 30 秒，期间健康检查显示 `starting`）。就绪后在浏览器访问：

```text
http://<服务器IP>:8080
```

默认管理员账号：
- **账号**：`13688888888`
- **密码**：`123456`

> 首次登录后请及时修改默认密码，确保系统安全。

### 3. 绑定域名与开启 HTTPS（推荐）

生产环境建议绑定企业专属域名并开启 HTTPS：

1. 将上方 `docker run` 中的端口映射修改为 `-p 127.0.0.1:8080:8080`，避免 Docker 绕过系统防火墙将明文端口暴露到公网。
2. 在宿主机前置 Caddy 或 Nginx 反向代理至 `127.0.0.1:8080`。

本仓库内置了基于 Caddy 的一键 HTTPS 配置脚本，支持免费自动申请与续签证书、HTTP 自动跳转 HTTPS 及单机多站点并存：

```bash
curl -fsSL http://catcrm.net/get/https.sh -o https.sh
chmod +x https.sh
sudo ./https.sh --domain www.yourcompany.com --upstream 127.0.0.1:8080
```

更多参数、多站点配置与卸载方式，请参阅 [开启 HTTPS 指南](https/README.md)。

---

## 数据目录与日常运维

### 数据目录说明

| 宿主机目录（默认） | 容器路径 | 说明 |
| --- | --- | --- |
| `~/catcrm/postgres` | `/data/postgres` | PostgreSQL 数据文件（**必须挂载**，核心业务数据） |
| `~/catcrm/redis` | `/data/redis` | Redis AOF / RDB 持久化缓存 |
| `~/catcrm/upload` | `/app/upload` | 本地文件存储（合同扫描件、客户图片、附件等） |
| `~/catcrm/logs` | `/app/logs` | 应用运行日志 |

> 系统默认采用本地文件存储（路径指向容器工作目录 `/app/upload`），所有上传的图片与附件均持久化保存在宿主机的 `~/catcrm/upload` 目录中。

### 数据备份

建议定期备份数据库与附件目录（`~/catcrm/upload`）。导出 PostgreSQL 数据库 SQL 备份：

```bash
docker exec catcrm sh -c 'PGPASSWORD="$DB_PASSWORD" pg_dump -h 127.0.0.1 -U "${DB_USER:-catcrm}" "${DB_NAME:-catcrm}"' > catcrm_$(date +%Y%m%d).sql
```

### 版本升级

业务数据均保存在宿主机目录中，升级时可直接停止并替换容器（保持相同的 `-e` 和 `-v` 参数）：

```bash
docker pull catcrm/catcrm:latest
docker stop -t 30 catcrm   # 等待 PostgreSQL、Redis 完成落盘后再删除
docker rm catcrm
# 使用相同的 -e 与 -v 参数重新执行 docker run，将镜像版本改为最新版
```

- **切勿使用 `docker rm -f` 强杀容器**，否则 PostgreSQL 下次启动需要执行崩溃恢复。

### 修改数据库 / Redis 密码

直接使用新的 `DB_PASSWORD`、`REDIS_PASSWORD` 重建容器即可，容器启动时会自动同步更新数据库用户密码。

---

## 开源协议

本项目基于 [Apache License 2.0](LICENSE) 协议发布。
