---
name: catcrm-skill
description: 招财猫CRM（CatCRM）业务操作技能 - 用自然语言查询和管理线索、客户、联系人、商机、产品、合同订单、回款开票、销售跟进记录及业绩看板
version: 1.0.0
author: 招财猫CRM
---

# 招财猫CRM（CatCRM）连接器技能

本技能用于指导 AI 助手通过标准 MCP 工具安全、准确地操作 **招财猫CRM（CatCRM）** 中的客户与销售数据。

## 一、认证、授权与安全边界

1. **认证方式与授权范围**
   - 采用标准 OAuth 2.1（PKCE `S256`）授权，授权范围（scope）为 `mcp`，由 WorkBuddy 云端托管令牌并自动注入请求。
   - Access Token 有效期为 2 小时，Refresh Token 有效期为 30 天（到期前由 WorkBuddy 自动续期）。
   - 若超过 30 天未续期、或用户在招财猫CRM「个人中心 → 第三方应用授权」中主动撤销了授权，请求将返回未授权错误；此时请引导用户在 WorkBuddy 连接器管理中重新连接并完成浏览器授权。
2. **多企业上下文（SaaS 模式）**
   - 首次授权时用户会选择一个默认工作企业。
   - SaaS 多企业模式下，可通过 `list_my_tenants` 查看当前账号所属全部正常企业，并通过 `switch_active_tenant` 切换当前 AI 会话绑定的工作企业（仅影响当前 AI 会话，不影响网页端当前企业）。
   - 单企私有化部署模式下不暴露多企业切换工具。
3. **实时权限与安全边界**
   - 所有 MCP 工具均严格遵循当前授权员工在当前企业内的 RBAC 菜单权限与数据可见范围（本人/下属/全部）。
   - 严禁也不提供删除记录、退回公海/线索池、强制转交负责人、合同签署、回款审核/冲红、开票确认等高危写操作；合同、订单、回款、发票模块均为只读查询。

## 二、调用前最佳实践

- **新增或更新前先查 Schema**：调用 `create_*` / `update_*` 前，优先调用 `get_entity_schema(entityType)` 获取当前企业的系统字段、必填项、自定义字段（`isSystem=false`，提交时放入 `customFields` 对象）及字典枚举值（`source`、`status`、`customerLabel` 等）。
- **新建客户先查重**：调用 `create_customer` 前，先用 `search_customers(keyword=客户名称)` 查重，避免重复建客。
- **增量更新保留原值**：`update_lead`、`update_customer`、`update_contact`、`update_opportunity` 均为增量更新，仅覆盖显式传入的字段，未传字段与既有 `customFields` 均自动保留。注意：`update_opportunity` 如不修改产品明细，**不要**传 `productList` 参数。
- **分页参数约定**：所有分页检索工具均支持可选参数 `page`（页码，从 1 开始，默认 `1`）与 `limit`（每页条数，默认 `10`，最大 `50`）。

## 三、可用 MCP 工具清单

### 1. 会话上下文、企业切换与元数据

#### `get_current_context` - 获取当前会话上下文
获取当前已授权员工信息、当前 AI 会话绑定的工作企业、是否 SaaS 模式及权限摘要。无入参。

#### `list_my_tenants` - 查询所属企业列表（仅 SaaS 模式）
查询当前登录账号所属的全部正常可用企业列表及当前激活企业 ID。无入参。

#### `switch_active_tenant` - 切换工作企业（仅 SaaS 模式）
切换当前 AI 对话会话绑定的工作企业并刷新权限上下文。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `tenantId` | integer | 是 | 目标企业 ID（先通过 `list_my_tenants` 获取） |

#### `get_entity_schema` - 获取业务模块字段定义与字典枚举
获取当前企业指定 CRM 业务模块的系统字段、必填规则、自定义字段 `customFields` 及字典可选项。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `entityType` | string | 是 | 枚举：`lead` / `customer` / `contact` / `opportunity` / `product` / `contract` / `order` / `payment` / `invoice` |

#### `list_team_members` - 查询部门与在职成员
查询当前企业的部门树及在职成员简要列表（`userId`、姓名、部门）。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `keyword` | string | - | 按成员姓名模糊检索 |
| `page` / `limit` | integer | - | 分页参数（默认 1 / 10，最大 50） |

---

### 2. 线索与线索池

#### `search_leads` - 分页检索私海线索
按视图、线索名称关键字或动态字段条件分页查询，自动附带来源、状态与标签中文值。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `viewKey` | string | - | 枚举：`all`（全部）/ `my_charge`（我负责的）/ `sub_charge`（下属负责的）/ `my_follow`（我关注的） |
| `keyword` | string | - | 按线索名称模糊搜索 |
| `filters` | object | - | 动态筛选条件（key 为 `get_entity_schema` 返回的 `fieldKey`，如 `phone`、`source`、`status`） |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_lead_detail` - 获取线索详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 线索 ID |

#### `search_lead_pool` - 分页检索公共线索池
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `keyword` | string | - | 按线索名称模糊搜索 |
| `filters` | object | - | 动态筛选条件对象 |
| `page` / `limit` | integer | - | 分页参数 |

#### `create_lead` - 新增线索
默认归属当前授权员工；建议先调用 `get_entity_schema("lead")` 确认必填项与字典值。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `name` | string | 是 | 线索名称 / 公司名称 |
| `contact` | string | - | 联系人姓名 |
| `phone` | string | - | 联系电话 |
| `source` | integer | - | 线索来源字典整数值 |
| `customerLabel` | string | - | 客户标签字典值（多个逗号分隔） |
| `area` | string | - | 省市区编码或名称 |
| `remark` | string | - | 备注说明 |
| `status` | integer | - | 线索状态字典整数值 |
| `customFields` | object | - | 企业自定义字段键值对（key 为 `fieldKey`） |

#### `update_lead` - 增量更新线索
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 待修改线索 ID |
| `name` / `contact` / `phone` / `customerLabel` / `area` / `remark` | string | - | 对应基础文本字段 |
| `source` / `status` | integer | - | 来源/状态字典整数值 |
| `customFields` | object | - | 增量合并的自定义字段键值对 |

#### `claim_leads` - 从线索池领取线索
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `idList` | integer[] | 是 | 要领取的线索 ID 列表 |

#### `convert_lead` - 线索转化为客户
自动按企业字段映射规则继承线索信息与联系人，并迁移历史跟进记录。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `leadId` | integer | 是 | 待转化的线索 ID |
| `customerName` | string | - | 转化后的客户名称（不填沿用线索名称） |
| `source` | integer | - | 客户来源字典整数值（不填沿用线索来源） |
| `customerLabel` | string | - | 客户标签（不填沿用线索标签） |
| `area` | string | - | 省市区（不填沿用线索地区） |
| `contactName` / `contactPhone` / `contactPosition` | string | - | 初始联系人姓名/电话/职位（不填沿用线索联系人） |
| `customFields` | object | - | 客户自定义字段补充或覆盖值 |

---

### 3. 客户与客户公海

#### `search_customers` - 分页检索私海客户
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` / `my_follow` |
| `keyword` | string | - | 按客户名称模糊检索（亦用于新建前查重） |
| `filters` | object | - | 动态筛选条件对象 |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_customer_detail` - 获取客户详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 客户 ID |

#### `search_customer_pool` - 分页检索客户公海池
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `keyword` | string | - | 按客户名称模糊检索 |
| `filters` | object | - | 动态筛选条件对象 |
| `page` / `limit` | integer | - | 分页参数 |

#### `create_customer` - 新建客户档案
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `name` | string | 是 | 客户名称 |
| `source` / `status` | integer | - | 客户来源 / 客户状态字典整数值 |
| `customerLabel` / `area` | string | - | 客户标签（逗号分隔）/ 省市区 |
| `contactName` / `contactPhone` / `contactPosition` | string | - | 可选同步创建的初始联系人信息 |
| `customFields` | object | - | 企业自定义字段键值对 |

#### `update_customer` - 增量修改客户
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 客户 ID |
| `name` / `customerLabel` / `area` | string | - | 客户名称 / 标签 / 省市区 |
| `source` / `status` | integer | - | 客户来源 / 客户状态字典整数值 |
| `customFields` | object | - | 增量更新的自定义字段键值对 |

#### `claim_customers` - 从客户公海池领取客户
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `idList` | integer[] | 是 | 要领取的客户 ID 列表 |

---

### 4. 客户联系人

#### `search_contacts` - 查询联系人列表
传入 `customerId` 时直接列出该客户全部联系人；否则按视图与关键字分页查询。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `customerId` | integer | - | 指定客户 ID |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` |
| `keyword` | string | - | 按联系人姓名模糊检索 |
| `filters` | object | - | 动态筛选条件对象（如 `phone`、`position`） |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_contact_detail` - 获取联系人详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 联系人 ID |

#### `create_contact` - 新增联系人
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `customerId` | integer | 是 | 所属私海客户 ID |
| `name` | string | 是 | 联系人姓名 |
| `phone` / `position` | string | - | 联系电话 / 职位 |
| `customFields` | object | - | 自定义字段键值对 |

#### `update_contact` - 增量修改联系人
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 联系人 ID |
| `name` / `phone` / `position` | string | - | 联系人姓名 / 电话 / 职位 |
| `customFields` | object | - | 增量更新的自定义字段键值对 |

---

### 5. 商机与产品目录

#### `search_products` - 分页检索产品目录
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `keyword` | string | - | 产品名称或编码关键字 |
| `filters` | object | - | 动态筛选条件对象 |
| `page` / `limit` | integer | - | 分页参数 |

#### `search_opportunities` - 查询商机列表
传入 `customerId` 时直接返回该客户名下全部商机；否则按视图与关键字分页查询。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `customerId` | integer | - | 指定客户 ID |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` / `my_follow` |
| `keyword` | string | - | 按商机名称模糊检索 |
| `filters` | object | - | 动态筛选条件对象（如 `status`、`type`） |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_opportunity_detail` - 获取商机详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 商机 ID |

#### `create_opportunity` - 新建商机
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `customerId` | integer | 是 | 所属客户 ID |
| `name` | string | 是 | 商机名称 |
| `amount` | number | - | 商机金额（元） |
| `type` / `status` | integer | - | 商机类型 / 商机阶段状态字典整数值 |
| `dealDate` | string | - | 预计签单日期（`yyyy-MM-dd`） |
| `remark` | string | - | 备注说明 |
| `productList` | object[] | - | 关联产品明细（含 `productId`、`price`、`quantity`、`discount`、`remark`） |
| `customFields` | object | - | 企业自定义字段键值对 |

#### `update_opportunity` - 增量更新商机
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 商机 ID |
| `name` / `dealDate` / `remark` | string | - | 商机名称 / 预计签单日期（`yyyy-MM-dd`）/ 备注 |
| `amount` | number | - | 商机金额（元） |
| `type` / `status` | integer | - | 商机类型 / 阶段状态字典整数值 |
| `productList` | object[] | - | 全量替换的产品明细数组（不修改明细时切勿传入） |
| `customFields` | object | - | 增量更新的自定义字段键值对 |

---

### 6. 合同、订单、回款与发票（只读查询）

#### `search_contracts` - 查询合同列表
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `customerId` | integer | - | 指定客户 ID（传入时列出该客户全部合同） |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` |
| `keyword` | string | - | 按合同名称模糊搜索 |
| `filters` | object | - | 动态筛选条件（如 `status`、`contract_no`） |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_contract_detail` - 获取合同详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 合同 ID |

#### `search_orders` - 查询订单列表
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `customerId` / `contractId` | integer | - | 按客户 ID 或合同 ID 查询关联订单（`contractId` 优先） |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` |
| `keyword` | string | - | 按订单名称模糊搜索 |
| `filters` | object | - | 动态筛选条件（如 `order_no`、`pay_status`） |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_order_detail` - 获取订单详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 订单 ID |

#### `search_payments` - 查询回款记录
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `orderId` / `customerId` | integer | - | 按订单或客户查询关联回款（`orderId` 优先） |
| `orderNo` / `paymentNo` | string | - | 订单编号 / 付款单号 |
| `status` | integer[] | - | 审核状态数组：`1` 待审核、`2` 已入账、`3` 已驳回、`4` 已撤销、`5` 已冲红（仅具财务审核权限时必填 `[1]` 或 `[2,3,5]` 子集） |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_payment_detail` - 获取回款详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 回款记录 ID |

#### `search_invoices` - 查询开票记录
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `orderId` / `customerId` | integer | - | 按订单或客户查询关联发票（`orderId` 优先） |
| `orderNo` / `title` | string | - | 订单编号 / 发票抬头模糊搜索 |
| `status` | integer[] | - | 发票状态数组：`1` 待审核、`2` 已开票、`3` 已驳回、`4` 已撤销、`5` 已冲红（仅具财务开票权限时必填 `[1]` 或 `[2,3,5]` 子集） |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` |
| `page` / `limit` | integer | - | 分页参数 |

#### `get_invoice_detail` - 获取发票详情
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 发票记录 ID |

---

### 7. 销售跟进记录

#### `search_follow_records` - 查询销售跟进记录
同时传入 `entityType` 与 `entityId` 时返回该对象完整跟进时间线；否则按视图与日期范围分页查询。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `entityType` | string | - | 枚举：`lead`（线索）/ `customer`（客户）/ `opportunity`（商机） |
| `entityId` | integer | - | 跟进对象 ID（传入时必须同时传 `entityType`） |
| `viewKey` | string | - | 枚举：`all` / `my_charge` / `sub_charge` |
| `creator` | integer | - | 按跟进人 `userId` 筛选 |
| `startDate` / `endDate` | string | - | 日期范围（`yyyy-MM-dd`） |
| `page` / `limit` | integer | - | 分页参数 |

#### `create_follow_record` - 新增销售跟进记录
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `entityType` | string | 是 | 枚举：`lead` / `customer` / `opportunity` |
| `entityId` | integer | 是 | 跟进对象 ID |
| `content` | string | 是 | 跟进内容纪要（最长 2000 字符） |

#### `update_follow_record` - 修改跟进记录内容
| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `id` | integer | 是 | 跟进记录 ID |
| `content` | string | 是 | 更新后的跟进内容（最长 2000 字符） |

---

### 8. 业绩数据看板

#### `get_dashboard_summary` - 获取 CRM 业绩看板汇总
返回线索/客户新增、商机漏斗、合同签约额、订单与回款统计、逾期提醒及跟进活跃度。

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :-: | --- |
| `viewKey` | string | - | 枚举：`all`（全部）/ `my_charge`（我负责的）/ `sub_charge`（下属负责的） |
| `period` | string | - | 统计周期：`today` / `week` / `month` / `quarter` / `year` |

## 四、典型使用流程示例

1. **查看客户全景视图**
   - 调用 `search_customers(keyword="星辰科技")` 定位客户 ID → 并行调用 `get_customer_detail`、`search_contacts(customerId=...)`、`search_opportunities(customerId=...)`、`search_follow_records(entityType="customer", entityId=...)`，汇总后输出给用户。
2. **新建线索并记录首通跟进**
   - 调用 `get_entity_schema(entityType="lead")` 确认必填项及 `source`/`status` 字典整数值 → 调用 `create_lead(...)` 获取新 `id` → 调用 `create_follow_record(entityType="lead", entityId=id, content=...)`。
3. **推进商机阶段**
   - 调用 `search_opportunities(keyword=...)` 找到商机 ID，调用 `get_entity_schema(entityType="opportunity")` 查阶段状态枚举值 → 调用 `update_opportunity(id=..., status=..., dealDate=...)`（勿传 `productList`）。
4. **月度经营复盘**
   - 调用 `get_dashboard_summary(viewKey="all", period="month")` 获取核心指标，再按需调用 `search_payments`、`search_contracts` 补充重点回款与签约明细。

## 五、常见错误与处理建议

| 错误现象 | 原因 | 处理建议 |
| --- | --- | --- |
| HTTP 401 / 授权失效 | 首次未授权、Refresh Token 超过 30 天过期或在 CRM 撤销了授权 | 提示用户在 WorkBuddy 连接器列表中重新连接「招财猫CRM」并完成登录授权 |
| 提示「当前 AI 会话尚未绑定有效企业」 | 原绑定企业已停用或账号已退出该企业 | 调用 `list_my_tenants` 获取可用企业，并询问用户后调用 `switch_active_tenant` |
| 提示「权限不足」 | 当前账号缺少对应模块的菜单操作权限 | 如实告知用户所需模块权限，建议联系企业管理员在角色权限中开通 |
| 财务分页查回款/发票报错要求传 `status` | 当前账号仅具财务审核视角（无销售列表权限） | 传入 `status: [1]`（查待审核）或 `[2, 3, 5]` 子集后重试 |
| 必填字段或字典值校验失败 | 企业配置了自定义必填字段或使用了非合法字典编码 | 先调用 `get_entity_schema` 核对必填项与字典项，补全后再提交 |
