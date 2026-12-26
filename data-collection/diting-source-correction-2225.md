# 谛听来源更正与摘要读取（#2225）

对 `data-collection/README.md` 的“唯一事件事实仍在 olympus-hermes-data”作追加更正：以仓库根为基准，当前事件写入 `gonggong-diting-data/`；`olympus-hermes-data/` 仅是只读历史源。`sources.json` 保留原始登记，不是当前数据源的完整清单。索引、送达、消费与业务复验是不同证据。

从仓库根执行以下只读命令，在完整事件、引用图及 Git 校验后，仅省去 `records` 正文的序列化和输出。`coverage=unknown` 不应解读为完整采集；快照计数不能用于推断模型用量。

```powershell
python -X utf8 -c "import json,runpy; api=runpy.run_path('customizations/platforms/data-collection/git-files/storage/diting_files.py'); report=api['analyze']('.', 'gonggong-workspace'); del report['records']; print(json.dumps(report, ensure_ascii=False))"
```
