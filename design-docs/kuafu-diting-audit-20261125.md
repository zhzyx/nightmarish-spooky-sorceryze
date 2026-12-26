# 夸父历史日志与谛听采集核查

核查当前 main 已入库的本租户夸父日志，区分事件、故障与原操作复验。根据实测优化谛听 Git 文件分析入口，不修改历史、准入定义或其他任务。

验收：记录基线、范围与限制；验证分析结果与提交状态判断不变，记录减少的重复工作。

## 核查结果（工单 #2225）

主线基线 `1c7c0e27f10c665f6dc882ec34e1b4a00a964bab`。谛听 analyze 返回 `git_state=committed`、`coverage=unknown`，租户 `gonggong-workspace` 有 10,612 条事件，其中 8,626 条未被后继事件取代。租户快照 SHA256：`107f5e0f0c9712910556c01b63821d0f2ad3e175336fdac881f1a03ada152ea7`。

按原始事件的 `agent.id=kuafu`（含历史修订）计 990 条，涉及 277 个 request_id；954 条带 incident，去重后 844 个。action 按事件计：validation 460、delivery 319。不能用这些次数代替故障数或失败率。历史公开日志里没有 `original_operation_reverified=true`；该诊断字段在上报时为 false，不是最终状态。按本机私有 detected 与已入库 incident 对账，有 388 个匹配；其中 21 个找到 state、head 与 index_delta_sha256 均匹配的原操作复验回执。未匹配不能判断未修复，复验通过也不是业务验收。只披露计数。

以追加更正说明及根 README 链接修正唯一来源陈述，保留原始清单及接收状态。不改锁定的适配器或任何历史事件。实跑完整 CLI 与文档摘要命令：除 records 外逐字段相等；输出分别为 15,814,540 与 63,120 字节。减少的是序列化输出，不是事件校验或磁盘读取次数。`python -m unittest tools.test_verification_efficiency`：11 项通过。停用时移除使用入口，保留证据。
