---
name: dsh-auto-upgrade-apply
description: User-invoked only. Promote, post-check or roll back a staged DSH upgrade transaction.
---

# DSH 自动升级 · 执行闸门（仅人工触发）

这个技能**不由模型主动调用**（`modelInvocable: false`）。它只在你手打
`/dsh-auto-upgrade-apply` 时进入上下文。理由很简单：它会替换正在运行的 profile
目录，这是本系统唯一的生产变更入口。

## 前置条件（缺一不可）

1. 存在一个 `phase=verified`、`evidenceComplete=true`、`readyToPromote=true` 的候选；
   Switch 的 `-DryRun` 必须返回 `canExecute=true`。路径由事务记录给出，通常在
   `$DSH_HOME/auto-upgrade/shadow/<txnId>/home/profiles/<profile>/`。
2. `-NoBoot` 产生的 `rehearsed` 不是候选：它只能用于排练，Switch 会拒绝提升。
3. 存在可校验的快照：`$DSH_HOME/auto-upgrade/snapshots/<profile>.<ts>-<hash>/manifest.json`。
4. 没有并发事务：`locks/upgrade.lock` 可获取。锁忙时脚本返回 exit 3，不重试、不绕过。

任何一条不满足就**停**，把缺的那条写进报告，不猜、不绕过。

## 执行

```powershell
# 1) 预演：只打印将要发生的 rename，不动文件
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -DryRun

# 2) 真实切换（只允许 rename；切换期间不得出现任何安装命令）
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Invoke-AutoUpgradeSwitch.ps1 -TxnId <id> -Confirm

# 3) 复验失败或你想退回
pwsh -File $env:DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1 -TxnId <id>
```

## 切换的铁律

- 提升前先写恢复意图（`<txn>.json`），再 rename 现役到
  `quarantine/<txnId>/original`，最后 rename 候选就位。
- 回滚前先写 `rolling-back` 意图和稳定 `discarded` 路径；回滚成功后原版在 live，
  候选证据在 `quarantine/<txnId>/discarded`。
- 任一 rename 之间断电/被杀，恢复脚本必须从磁盘现场判断停在哪一步并收敛；不得仅凭
  记录的 phase 宣称生产已恢复。
- Commit 前必须确认 live 与 quarantine 都是目录、候选已被消费；错误现场拒绝提交。
- 回滚只做反向 rename，**不依赖网络**、不依赖旧版本还能下载。
- `.prev` / `quarantine` 保留到下一次升级成功。

## 报告

同 `dsh-auto-upgrade` 的三段式，但第 2 段要写**真实可复核的闸门证据**（不是声明 diff）：
dump/boot 的结论、耗时与错误，候选形状检查。当前尚未实现工具级 A/B 探针矩阵，不得
把 dump+boot 表述成“已通过工具级 A/B”。失败时写失败门、原始错误、已回滚到哪个快照、
校验哈希。
