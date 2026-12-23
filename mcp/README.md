# 通用 MCP 客户端接入示例

本目录提供招财猫 CRM（CatCRM）标准 **Streamable HTTP + OAuth 2.0/2.1** 的 `mcp.json` 示例配置，无需手工填写 API Key，也无需在后台做额外域名配置，首次连接时自动拉起浏览器完成 OAuth 登录与授权确认。

## 配置文件说明

- `mcp.json`：生产环境示例（将 `https://your-domain.com` 替换为实际站点域名）
- `mcp.local.json`：本地开发联调示例（需启动前端 `localhost:3000` 与后端 `localhost:18080`）