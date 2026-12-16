## 开启 HTTPS

通过一键脚本自动安装并配置 Caddy，为系统开启 HTTPS 加密访问，支持**免费自动申请与续签证书**、**HTTP 自动跳转 HTTPS** 以及**单机多站点并存**。

### 前置条件

- Linux 宿主机（支持 `systemd`）并具备 `sudo` / `root` 权限
- 域名已正确解析到当前服务器公网 IP（中国大陆服务器需先完成 ICP 备案）
- 服务器防火墙及云安全组已放行 **TCP 80/443** 与 **UDP 443**，且 80/443 端口未被 Nginx、Apache 或容器占用

### 快速开始

#### 在线一键执行

将 `你的域名` 和 `127.0.0.1:8080` 替换为实际域名与后端服务地址

```bash
curl -fsSL http://catcrm.net/get/https.sh -o https.sh
chmod +x https.sh
sudo ./https.sh --domain 你的域名 --upstream 127.0.0.1:8080
```

执行过程约需 1～2 分钟，看到 `[OK]` 提示与部署摘要后，即可通过 `https://你的域名` 访问。

### 常用管理命令

以下示例以已下载 `./https.sh` 为例（也可通过方式一管道传入对应参数）：

```bash
# 同机部署多个站点（互不覆盖）
sudo ./https.sh --domain crm.example.com --upstream 127.0.0.1:8080
sudo ./https.sh --domain www.example.com --upstream 127.0.0.1:3000

# 多个域名指向同一个后端（英文逗号分隔）
sudo ./https.sh --domain "example.com,www.example.com" --upstream 127.0.0.1:8080

# 查看当前已配置的所有站点
sudo ./https.sh --list

# 删除指定域名站点（不影响其他站点）
sudo ./https.sh --remove www.example.com

# 彻底卸载（会删除所有站点配置与证书；非交互管道执行需附加 --force）
sudo ./https.sh --uninstall
```

> 如需修改已有域名的后端端口，直接用原域名和新的 `--upstream` 重新执行即可，无需卸载。

### 常用参数与环境变量

| 参数 / 变量 | 说明 |
| --- | --- |
| `--domain <域名>` | 必填。站点域名，多个域名用英文逗号分隔 |
| `--upstream <地址>` | 必填。后端反代目标 `host:port`（支持 `http://`、`https://` 及 `[IPv6]:port`） |
| `--list` | 查看当前已配置的所有站点 |
| `--remove <域名>` | 删除指定域名对应的站点配置 |
| `--staging` | 使用 Let's Encrypt 测试证书（仅用于调试，正式环境请勿添加） |
| `--no-firewall` | 跳过 `firewalld` / `ufw` 自动放行端口 |
| `--force` | 强制重装/重启、接管非托管 `Caddyfile`，或跳过交互确认 |
| `--uninstall` | 停止服务并彻底移除 Caddy、配置、证书及系统用户 |
| `CADDY_DOWNLOAD_URL` | 可选环境变量，指定自定义 Caddy 二进制或 `.tar.gz` 下载镜像地址 |
| `CADDY_SHA256` | 可选环境变量，校验自定义下载文件的 SHA256 值 |
| `WAIT_TIMEOUT` | 可选环境变量，证书就绪等待超时秒数（默认 `90`） |

### 日常检查与求助命令

- **查看 HTTPS 服务是不是在正常运行**：
  ```bash
  sudo systemctl status caddy
  ```
  看到绿色的 `active (running)` 就说明运行正常。

- **遇到看不懂的报错，需要找技术同事帮忙**：
  运行下面这条命令，把屏幕输出的最后几十行截图或复制发给技术同事，他们很快就能定位原因：
  ```bash
  sudo journalctl -u caddy -n 50 --no-pager
  ```