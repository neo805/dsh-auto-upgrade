---
name: dsh-auto-upgrade-apply
description: User-invoked only. Promote, post-check or roll back a staged DSH upgrade transaction.
---

# DSH 自动升级 · 执行闸门（仅人工触发）

这个技能**不由模型主动调用**（`modelInvocable: false`）。它只在你手打
`/dsh-auto-upgrade-apply` 时进入上下文。理由很简单：它要做的是替换正在运行的
profile 目录，这是本系统唯一不可逆的一步。

## 前置条件（缺一不可）

1. 存在一个已经通过 A/B 的候选目录：`$DSH_HOME/auto-upgrade/shadow/<target>-<ts>/`。
2. 存在对应的基线：`$DSH_HOME/auto-upgrade/baseline/<target>-<ts>.json`。
3. 存在可校验的回滚点：`$DSH_HOME/auto-upgrade/snapshots/<profile>-<ts>/manifest.json`。
4. 没有并发事务：`locks/upgrade.lock` 可获取。

任何一条不满足就**停**，把缺的那条写进报告，不猜、不绕过。

## 执行

```powershell
# 1) 预演：只打印将要发生的 rename，不动文件
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -DryRun

# 2) 真实切换（只允许 rename；切换期间不得出现任何安装命令）
pwsh -File $DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -Confirm

# 3) 复验失败或你想退回
pwsh -File $DSH_HOME\auto-upgrade\scripts\Restore-AutoUpgrade.ps1
```

## 切换的铁律

- 提升前先写恢复意图（`<txn>.json`），再 rename 现役到
  `quarantine/<ts>/original`，最后 rename 候选就位。
- 两步 rename 之间断电/被杀，恢复脚本必须能判断停在哪一步并补完或回退。
- 回滚只做反向 rename，**不依赖网络**、不依赖旧版本还能下载。
- `.prev` / `quarantine` 保留到下一次升级成功。

## 报告

同 `dsh-auto-upgrade` 的三段式，但第 2 段要写**真实的功能变化**（不是声明 diff）：
新增/消失的工具与插槽、默认值变化、探针通过数。失败时写失败门、原始错误、已回滚到
哪个快照、校验哈希。
