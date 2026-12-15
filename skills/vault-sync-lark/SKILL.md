---
name: vault-sync-lark
version: 1.0.1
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
powershell ... -IfExists skip           # smart 触发租户脆弱性时降级（只上传新文件，不覆盖）
powershell ... -IncludeDeletes        # 追加删除同步（push --delete-remote --yes；需 space:document:delete scope（注意 space: 前缀）；只删文件不删远端-only 目录）
powershell ... -FullAudit             # 追加全树走查（排除项 absent 断言 + COUNT 断言；全量 SHA-256 对账，较慢数分钟）
```

## 脚本行为要点

- 暂存副本自动**过滤 >20MB 文件**（飞书免费版上限），保证删除同步的删除阶段永不被永久失败的上传卡死；被过滤文件列在 OVERSIZE_FILTERED
- -IfExists smart|skip（默认 smart）：smart 有租户脆弱性（见 cloud-mirror-migration-lark），报 upload_all/version api_error 时用 skip 重跑
- 失败即停：push 未全绿就停止后续删除/对账阶段（防半同步）；exit code 0=成功/1=有失败

## 结果解读

脚本输出分段报告：
1. **PUSH 摘要**：uploaded / failed / skipped（failed 逐项列出归因；7 个 >20MB 媒体属已知超限，非故障）
2. **STATUS 差异**：modified/new_local/new_remote 列表（期望 modified=[]，new_local 仅超限媒体）
3. **STATUS 差异**后接：modified/new_local/new_remote 各前 10 条明细
4. **DELETE_SUMMARY**（-IncludeDeletes 时）：deleted_remote 计数与 ok 状态
5. **AUDIT / ABSENT_ASSERTION / COUNT_ASSERTION**（-FullAudit 时）：全树走查目录数/文件数/违禁计数；ABSENT_ASSERTION=FAIL 时逐条列 VIOLATION 路径（处置：+delete 逐棵删除后重跑）；COUNT_ASSERTION 比对远端文件数与暂存文件数
6. **DONE / exit code**：0=全绿；1=有失败（FAIL 行给原因）
7. **对账三轴**：数量恒等式（COUNT_ASSERTION）、排除项 absent（ABSENT_ASSERTION）、权限终态（初始迁移已验证 closed，可随时用 lark-drive +permission-get-setting 复查）

## 故障处理

- push 退出非零且报 upload_all/version 字段 api_error → smart 租户脆弱性（见 cloud-mirror-migration-lark）：改用 `--if-exists=skip` 重跑（不覆盖只上传新文件），差异清单人工核对
- 报 document:delete scope 缺失 → 删除同步被拒：先在飞书开放平台给应用补 scope 或放弃删除同步
- robocopy 退出码 ≥8 → 暂存失败，检查 vault 目录占用
- 任何一步失败即停止后续步骤（防半同步）

## 边界

- 删除同步**默认关闭**；用户明示「删除也同步」才加 `-IncludeDeletes`
- 在线文档（docx/sheet）/shortcut 不在镜像范围（仅 type=file）
- 大于 20MB 的单文件会被飞书免费版拒收（1061043），留在 failed 清单属预期


