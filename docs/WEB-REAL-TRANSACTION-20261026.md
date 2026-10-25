# Web 真实事务验收记录（2026-10-26）

## 授权范围

出品人明确授权在 Web profile 上测试以下插件的卸载/安装或版本变更：

- `clearai-dsh`
- `dsh-annotation`（实际包名 `@changfenhuang/dsh-annotation`）
- `dsh-palimpsest`
- `dsh-plugin-random`

AI 自主选择 `clearai-dsh`：Web 已装 `0.5.6`，npm 最新 `0.5.7`，是四项中唯一明确的
版本差；`engines.dsh = >=0.2.0-rc.2`，与 DSH `0.2.1-rc.2` 兼容，无 peer 依赖。
`@changfenhuang/dsh-annotation` 与 `dsh-palimpsest` 最新版等于已装版；
`dsh-plugin-random` 为未钉版本的 git 依赖，不用它做版本级验证。

## 事务 T1：升级

- 事务：`web-20261026075355-28fc60`，`kind=upgrade`，`phase=committed`
- 目标：`clearai-dsh` `0.5.6 → 0.5.7`，`sourceKind=npm`
- 验证报告：`reports/20261026-075355-080-verify.{json,md}`
  - reportHash `102c667ed1bf2424b7e954bd2409ee8d892eb8f18644987c0a17885c93ae95e0`
  - `dump=true`、`boot=true`、`verified`、`readyToPromote=true`
- Postcheck attestation：`passed`，suite `boot-web-v1`，
  sha256 `07f168a68769aea7dbbdff9f3a29e0e6c64b11218a3daf64adf72894905ad7cc`
  - gate `start`，HTTP 200，`__DSH_BOOT__=true`，38394 ms
- Commit 后独立启动正常 Web 宿主：HTTP 200、boot marker 为真，live
  `clearai-dsh=0.5.7`；宿主按完整命令证明后停止。

## 事务 T2：独立回退

- 事务：`web-20261026075707-0b3590`，`kind=revert`，`phase=committed`
- `revertOf = web-20261026075355-28fc60`；T1 记录未被改写
- 验证报告：`reports/20261026-075707-785-revert.{json,md}`
  - reportHash `4a977c1c36078df0d47a87d9c0416a87c6e05d193f936e06b9a39c6c22867387`
  - `mode=revert`、`sourceTxnId=T1`、`revertOf=T1`、`gatePassed=true`
- Postcheck attestation：`passed`，suite `boot-web-v1`，
  sha256 `cd8f895f95bcdc0c4369f65aa113e0676cc2d51b3c14a6c4400ea101aee4c75c`
  - gate `start`，HTTP 200，`__DSH_BOOT__=true`，37699 ms
- Commit 后独立启动正常 Web 宿主：HTTP 200、boot marker 为真，live
  `clearai-dsh=0.5.6`；宿主按完整命令证明后停止。

## 最终状态

- `state.json`：`phase=IDLE`、`activeTransaction=null`
- Web profile 依赖与 live 实装：`clearai-dsh=0.5.6`
- Web 宿主 3080 已停止，避免改变测试前“无 Web 宿主”的现场
- T1/T2 报告 JSON/Markdown 成对存在；报告哈希、attestation 哈希、raw evidence 均校验通过
- journal 中 T1/T2 共 16 条操作，`ok=false` 为 0
- 桌面端未执行真实事务；`dsh-auto-upgrade` 保持 disabled
- 未 push、未打 tag

## 产物边界

本记录在 `docs/` 下，**不包含在 npm tarball 的 `files` 白名单中**。已测试并已安装的
tarball 仍为：

- `dsh-auto-upgrade-0.1.2-rc.2.tgz`
- SHA-256 `DC293CC18E51B8314B0C775225F6C55A84742BD2EA37E582674977E034E299A0`

## 观察

T2 的 `target` 字段沿用 T1 的升级目标（`0.5.7`），这是源事务上下文；T2 实际回退到的
版本由 `revertSource`、`mode=revert/revertOf` 和 live 验证共同确认，最终为 `0.5.6`。
