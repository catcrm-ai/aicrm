# 招财猫CRM WorkBuddy 连接器发布包

本目录包含按 [WorkBuddy 连接器接入文档](https://open.workbuddy.cn/docs/connector) 规范构建的 **招财猫CRM** 连接器源文件、打包脚本与发布产物 `catcrm-connector.zip`。

## 目录结构

```text
workbuddy-connector/
├── catcrm/                              # 连接器源文件目录
│   ├── connector-meta.json              # 连接器元信息与服务端 OAuth 配置（mcp_oauth）
│   ├── mcp.json                         # Streamable HTTP MCP 连接配置
│   ├── icon.png                         # 连接器图标（透明背景蓝色招财猫）
│   └── skills/
│       └── catcrm-skill/
│           └── SKILL.md                 # AI 使用指引（含全部 39 个 MCP 工具与授权说明）
├── build-zip.sh                         # 一键重新打包脚本
├── README.md                            # 本说明文档
└── catcrm-connector.zip                 # 可直接上传至 WorkBuddy 开放平台的压缩包
```

## 核心配置摘要

- **接入方案**：MCP + Skill（`type: "mcp"`）
- **连接器标识（`source`）**：`catcrm`
- **展示名称**：中文 `招财猫CRM` / 英文 `CatCRM`
- **MCP 端点**：`https://catcrm.cn/api/mcp`（`type: "streamableHttp"`，`timeout: 30000`）
- **认证方式**：云端 OAuth 动态注册（`auth_mode: "server-side"`，`server_auth.auth_type: "mcp_oauth"`，`scopes: "mcp"`）
- **最低 WorkBuddy 版本**：`4.24.0`

## 上线与提交审核前必查项
   - 可先打开 [WorkBuddy Connector Meta 工具](https://open.workbuddy.cn/tools/connector-meta) 导入 `catcrm-connector.zip` 进行本地格式校验与端到端 OAuth + `initialize` 探活自测。
   - 自测通过后，在 WorkBuddy 开放平台上传 `catcrm-connector.zip` 提交审核；审核通过后点击发布即可上架。

## 版本更新与重新打包

如需更新版本号、MCP 地址或 Skill 内容：

1. 编辑 `catcrm/` 下对应文件，并在 `catcrm/connector-meta.json`（及 `SKILL.md`）中递增 `version`。
2. 重新执行打包脚本：
   ```bash
   ./docs/workbuddy-connector/build-zip.sh
   ```
   > 如平台要求 zip 包内保留外层 `catcrm/` 顶层目录，可执行 `./docs/workbuddy-connector/build-zip.sh --with-root-dir`。
