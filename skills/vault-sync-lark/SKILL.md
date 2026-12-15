---
name: vault-sync-lark
version: 1.0.4
description: "把本地 Obsidian vault（Obsidian_Vault_Workbench）增量同步到飞书云盘的一键操作：干净暂存副本（排除 .git/.mimosa/.obsidian 等违禁目录）→ drive +push 增量上传 → +status 对账报告，可选删除同步。触发：同步 vault、vault sync、飞书同步、同步知识库、vault 更新到飞书。Not for：单文件上传/覆盖（走 lark-drive +upload --file-token）、Google Drive 备份（走 dsh-asset-backup-win-google）、文档内容编辑（走 lark-doc）、首次全量迁移方案设计（走 cloud-mirror-migration-lark）。"
---

# vault-sync-lark（vault→飞书一键增量同步）

操作型 skill：封装「干净暂存 → 增量 push → 对账报告」三步为单脚本。方法论依据见 `cloud-mirror-migration-lark`（验证三轴/排除闸/幂等语义）。

## 何时用

- 用户说「同步 vault」「vault 更新到飞书」「飞书同步」且指的就是 Obsidian_Vault_Workbench
- 本地 vault 有改动（编辑/新增/删除）需要反映到飞书云盘

## 固定参数（本机实配）

| 参数 | 值 |
|---|---|
| VaultRoot | `C:\Users\USER\ZCodeProject\Obsidian_Vault_Workbench` |
| FolderToken | `LQDhfNBOOlSIPfdQRKecFvuwnHb`（顶层 ZCodeProject-Obsidian，仅自己可见） |
| 排除清单 | `.git .mimosa .obsidian .work .workbuddy .video_agent .v2c .tmp.drivedownload .tmp.driveupload`（.obsidian 含 TLS 证书=安全硬闸） |
| lark-cli | `%USERPROFILE%\.dsh\profiles\desktop\node_modules\@larksuite\cli\bin\lark-cli.exe`（--as user） |

## 执行

```powershell
powershell -ExecutionPolicy Bypass -File <skill目录>\scripts\vault-sync-lark.ps1              # 标准增量（不删任何远端文件）
powershell ... -DryRun [-IncludeDeletes] # 只读预演：暂存+超限扫描+（删除时）远端走查+完整 DELETE_PLAN，不执行任何上传/删除
powershell ... -IfExists skip           # smart 触发租户脆弱性时降级（只上传新文件，不覆盖）
powershell ... -IncludeDeletes        # 追加删除同步（v1.0.4：远端走查对账＋超限保护＋逐个 +delete；需 space:document:delete scope）
powershell ... -FullAudit             # 追加全树走查（排除项 absent 断言 + COUNT 断言；较慢数分钟）
```

## 脚本行为要点

- 暂存副本自动**过滤 >20MB 文件**（飞书免费版上限），保证删除同步的删除阶段永不被永久失败的上传卡死；被过滤文件列在 OVERSIZE_FILTERED
- **删除同步（v1.0.4）不用 `push --delete-remote`**（它会把暂存中被过滤的超限文件视为「本地缺失」而误删其云端副本）；改为：远端全树走查 → 与暂存对比 → **保护 vault 内 >20MB 文件的相对路径**（DELETE_GUARD）→ 只逐个删除未受保护的远端-only 文件（`drive +delete --type file`）→ 任何远端走查失败立即中止且零删除（half-delete guard）
- -IfExists smart|skip（默认 smart）：smart 有租户脆弱性（见 cloud-mirror-migration-lark），报 upload_all/version api_error 时用 skip 重跑
- 失败即停：push 未全绿就**立即停止**后续所有阶段（防半同步）；删除阶段的失败记 FAIL 并继续只读对账（信息性）；exit code 0=成功/1=有失败

## 结果解读

脚本输出分段报告：
1. **PUSH 摘要**：uploaded / failed / skipped（failed 逐项列出归因；N 个 >20MB 媒体在暂存阶段已被过滤——见 OVERSIZE_FILTERED 行，不会出现在 push 的 failed 清单）
2. **STATUS 差异与明细**：modified/new_local/new_remote 列表（期望全为空；--quick 的 new_remote 不报告远端-only 文件，属已知盲区），后接各类别前 10 条明细
3. **删除同步段**（-IncludeDeletes 时）：DELETE_GUARD（保护文件数）→ DELETE_GUARD_SKIP（被保护而跳过的远端-only 路径）→ DELETE_PLAN（将删除清单，前 30 条＋计数）→ DELETED/DELETE_FAILED 逐条 → DELETE_SUMMARY（deleted_remote/failed/guard_skipped/protected_total）
4. **AUDIT / ABSENT_ASSERTION / COUNT_ASSERTION**（-FullAudit 时）：全树走查目录数/文件数/违禁计数；ABSENT_ASSERTION=FAIL 时逐条列 VIOLATION 路径（处置：+delete 逐棵删除后重跑）；COUNT_ASSERTION 比对远端文件数与暂存文件数（-IncludeDeletes 时含受保护超限副本则用 guard 数对齐，MISMATCH 会置 exit 1）
5. **DONE / exit code**：0=全绿；1=有失败（FAIL 行给原因）
6. **对账三轴**：数量恒等式（COUNT_ASSERTION）、排除项 absent（ABSENT_ASSERTION）、权限终态（初始迁移已验证 closed，可随时用 lark-drive +permission-get-setting 复查）

## 故障处理

- push 退出非零且报 upload_all/version 字段 api_error → smart 租户脆弱性（见 cloud-mirror-migration-lark）：改用 `--if-exists=skip` 重跑（不覆盖只上传新文件），差异清单人工核对
- 报 document:delete scope 缺失 → 删除同步被拒：先在飞书开放平台给应用补 scope 或放弃删除同步
- 删除阶段报 FAIL「remote walk failed」→ 远端走查中断，**未删除任何文件**（half-delete guard）：检查网络/限频后重跑
- DELETE_FAILED 逐条出现 → 对应文件删除失败（其余照常删除）；检查文件是否被占用/权限变化后重跑即可（幂等）
- robocopy 退出码 ≥8 → 暂存失败，检查 vault 目录占用
- 任何一步失败即停止后续步骤（防半同步）

## 边界

- 删除同步**默认关闭**；用户明示「删除也同步」才加 `-IncludeDeletes`
- 删除同步只删**文件**，不删远端-only 目录（与 push 镜像语义一致）；在线文档（docx/sheet）/shortcut 等非 file 类型条目在走查时列 SKIP_TYPE 且**永不删除**
- 大于 20MB 的单文件会被飞书免费版拒收（1061043）——暂存阶段即被过滤（OVERSIZE_FILTERED），其云端副本（若曾手动上传）受 DELETE_GUARD 双重保护（rel_path 精确＋basename 兜底）
- **熔断闸**：单次删除计划超过 max(10, 远端文件数×20%) 时自动中止（零删除），需显式加 `-ForceMassDelete` 才会继续——防错误 VaultRoot/空 vault 导致全量抹除
- 无并发哨兵：不要对同一 FolderToken 同时跑两个同步实例
