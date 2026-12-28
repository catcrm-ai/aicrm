# 招财猫CRM

专为中小企业打造的客户关系管理（CRM）系统，帮助企业把**线索、客户与公海池、联系人、跟进记录、商机、产品、合同、订单、回款、发票、自定义表单和经营看板**全流程管起来，防止销售离职带走客户、避免撞单内耗，让业绩与现金流一目了然。

- **官方网站**：[https://catcrm.net](https://catcrm.net)
- **免费云端版**：[https://catcrm.cn](https://catcrm.cn)（无需部署，1 分钟注册，免费使用）
- **使用文档**：[快速上手指南](https://catcrm.net/docs/getting-started) · [本地部署说明](https://catcrm.net/docs/local-deploy)

![招财猫CRM 工作台首页](images/dashboard.png)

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

## 使用 WorkBuddy 进行 AI 对话

招财猫CRM 已提供官方 **WorkBuddy 连接器**，连上后就能在 WorkBuddy 里直接用自然语言查数据、建线索、记跟进、看业绩看板。

![在 WorkBuddy 中对话操作招财猫CRM](images/workbuddy-chat.jpg)

### 1. 启用并授权连接器

1. 打开 WorkBuddy 对话界面，点击输入框左下角的**连接器图标**，进入 **「管理连接器」** 找到 **招财猫CRM** 并连接。
2. 首次连接会自动拉起浏览器跳转至招财猫CRM 完成登录授权，并选择默认绑定的工作企业（授权令牌由 WorkBuddy 云端自动托管与续期）。
3. 回到对话窗口，在左下角连接器列表中打开 **招财猫CRM** 的开关（如上图红框所示），即可开始对话。

### 2. 常用对话示例

开启连接器后，直接像平时聊天一样向 WorkBuddy 提问或下达指令即可：

- **查业绩与新增**：「本周新增的客户有哪些？」「帮我汇总一下本月的业绩看板和回款情况」
- **查客户全景**：「查一下某某公司的客户详情、联系人、进行中的商机和最近跟进记录」
- **新建与跟进**：「新建一条线索：某某公司，联系人张经理，电话 138xxxx8888，顺便记一条电话初访跟进」
- **推进商机**：「把某某公司那个商机阶段更新为报价中，预计签单日期改到月底」
- **查合同与账款**：「查一下近期的未结清订单和待开票记录」
- **多企业切换（云端版）**：「查看我所属的企业列表，把当前会话切换到 XX 公司」

### 3. 权限与安全说明

- **权限实时同步**：AI 对话严格遵循当前授权账号在企业内的岗位菜单权限与数据范围（本人 / 下属 / 全部）。
- **高危操作保护**：合同、订单、回款、发票模块均为**只读查询**；不开放删除记录、退回公海/线索池、合同签署、回款审核/冲红、开票确认等高危写操作。
- **随时取消授权**：如需断开连接，可在招财猫CRM「个人中心 → 第三方应用授权」中一键撤销，或在 WorkBuddy 连接器管理中关闭。

> 更多连接器技术细节与打包说明见 [workbuddy-connector/README.md](workbuddy-connector/README.md)；如需在其他支持 MCP 的客户端（如私有化部署环境）接入，可参考 [mcp/README.md](mcp/README.md)。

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

数据默认统一存放在宿主机的 `~/catcrm` 目录下（如需存放在其他位置，修改 `-v` 左侧路径即可）。

```bash
mkdir -p $HOME/catcrm/{postgres,redis,upload,logs,backups}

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
  -v $HOME/catcrm/backups:/app/backups \
  catcrm/catcrm:1.1.0
```

查看启动日志：

```bash
docker logs -f catcrm
```

首次启动会自动初始化数据库并建表，容器会等待后端就绪后再开放访问端口（约需 30 秒）。就绪后在浏览器访问：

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
curl -fsSL https://catcrm.net/get/https.sh -o https.sh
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
| `~/catcrm/backups` | `/app/backups` | 数据库自动/手动备份文件（`.dump`），开启后台定时备份前必须挂载 |

> 系统默认采用本地文件存储（路径指向容器工作目录 `/app/upload`），所有上传的图片与附件均持久化保存在宿主机的 `~/catcrm/upload` 目录中。

### 数据备份与恢复

系统内置数据库自动备份、失败邮件告警与在线恢复能力（挂载 `-v $HOME/catcrm/backups:/app/backups` 后可用；未挂载时将禁止开启定时自动备份，防止撑满容器可写层）。

- **后台管理（推荐）**：
  - 在 **「系统管理 → 数据备份」** 中可开启定时自动备份（支持按天或按周执行、自定义保留份数，仅自动清理超出的旧定时备份，不删除手动备份和恢复前快照）。
  - 在线恢复；恢复前系统会自动创建一份「恢复前快照」便于误操作回退，恢复期间服务会短暂重启（约 10–30 秒）并清空登录缓存，完成后需重新登录。
- **命令行恢复（系统异常或跨机迁移）**：
  镜像内置 `catcrm-restore` 工具，执行恢复时同样会自动创建保护快照并完成原地恢复与服务重启：

```bash
# 查看备份目录中已有的 .dump 备份文件
docker exec catcrm catcrm-restore --list

# 恢复备份目录中的指定文件
docker exec catcrm catcrm-restore m26122401_v6.dump

# 从宿主机导入外部 .dump 文件直接恢复
docker exec -i catcrm catcrm-restore - < /path/to/catcrm.dump
```

如需临时导出纯 SQL 文本备份，也可执行：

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
