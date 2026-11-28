# 失败族 · 症状 → 检查 → 判据

每一条都来自真实升级事故。新发现的失败模式要追加到本文件，并尽量同时落成扫描脚本的
一个前置检查（失败族前置化）。

## F1 版本闸门拒载

- **症状**：插件不加载，启动日志报 requirements / engines 不满足；工具直接消失。
- **检查**：`engines.dsh`、（旧口径）`peerDependencies`、本机 `dsh --version`。
- **判据**：声明区间不含本机版本 → 拒载。**先判是否只是声明过窄**：
  若 API 面未变，可开版本豁免但必须进 G5 实测。

## F2 ESM 链接期失败

- **症状**：整个插件加载失败，报 `does not provide an export named ...`。
- **检查**：`import { x } from '@deepseek-ai/dsh-*'` 的这些 `x` 在目标版本是否仍导出。
- **判据**：导出消失 → 必须改包或等上游；**不要**用 try/catch 包静态 import 糊过去。

## F3 服务已移除

- **症状**：静态通过，运行时 `ctx.<service>` 不存在或报未注册。
- **检查**：目标版本是否仍有该 service（`0.2.1` 移除了整个 `invariants`）。
- **判据**：服务不存在 → 插件对该版本不可用，即使闸门放行。

## F4 平面归属错误（假警报）

- **症状**：闸门报不满足，实际能跑；或静态全绿、运行空转。
- **检查**：插件在哪个 realm / scope？`ctx.get('x')` 在该平面是否解析得到？
- **判据**：不能只看声明，必须在候选里实测一次真实调用。

## F5 Windows 文件锁（EPERM 族）

- **症状**：替换文件失败、目录 rename 失败、大版本更新后首次启动异常。
- **检查**：是否还有进程持有 profile 目录；是否有句柄未释放。
- **判据**：先停进程再 rename；失败要能回滚，不能停在半截。

## F6 授权型前置条件

- **症状**：工具存在但调用失败/无效果。
- **检查**：是否依赖 git 工作树、浏览器通知授权、鼠标选区、外部账号。
- **判据**：这类不算「不可用」，标为「需人工验证」，不计入回归。

## F7 schedule 语义限制

- **症状**：定时任务没触发、重复触发、或触发后没有执行痕迹。
- **检查**：先记录本机 `dsh-schedule` 版本，并实时验证它是否仍只向**原会话**投递、
  是否仍无执行状态与运行日志。下面的判据来自 2026-10 的历史观察，不是永久事实。
- **判据**：若当前版本语义未变，值守会话必须常驻且可自愈；幂等靠 `state.json` 的窗口
  锚点，不靠调度器。语义已变则更新本失败族，不沿用旧结论。

## F8 无 git 环境

- **症状**：`git+` / `github:` 来源的插件无法比较上游；本地修改声明无处比对。
- **检查**：`Get-Command git`。
- **判据**：标 `git-unavailable` 并降级报告；**扫描整体仍然 ok**，不因缺 git 失败。
  声明文件本身是纯文本，读写不依赖 git。

## F9 回滚终态崩溃

- **症状**：目录已经恢复，但事务仍是 `promoted`/`rolling-back`，下一次恢复报 `manual`。
- **检查**：live、quarantine、稳定 `discarded` 三者是否存在；重新从磁盘读 tx，而不是
  只信内存 phase。
- **判据**：discarded 存在且 live 恢复、quarantine 为空 → 收敛为 `rolled-back`；三者
  同时存在 → 人工处理。回滚前必须先落 `rolling-back` 意图。

## F10 预演动作混线

- **症状**：`-DryRun -Rollback` / `-DryRun -Commit` 实际改动生产，且绕过锁。
- **检查**：Switch 的动作集合是否恰好一个；锁决策是否在动作分派之后。
- **判据**：预演只能调用纯 planner，不得调用 rollback/commit/entry 写入；冲突参数在
  加锁和任何写盘之前退出 3。

## F11 安装挂起持有全局锁

- **症状**：pnpm/网络卡住，verify 长期不返回，scan 与 restore 都被 `upgrade.lock` 拒绝。
- **检查**：安装是否走统一的有界进程运行器；超时后整棵进程树是否被杀；锁是否在 finally
  释放。
- **判据**：`-InstallTimeoutMs` 到点即 failed，锁可再次获取；不接受无限等待。

## F12 回滚目录正确但生产不健康

- **症状**：Restore 已把原版目录换回，宿主却仍起不来；旧 CLI 却只凭反向 rename 报告
  “生产面已恢复/可用”。
- **检查**：事务的 `attestations[]` 是否有当前 live ownership 绑定、`scene=live-base` 的
  passed 证据；检查 `rollback.healthStatus`、`physicalMs`、`healthMs`、`totalMs`。
- **判据**：没有当前 passed `live-base` 证据，就不得宣称健康。物理回滚仍是
  `rolled-back`，入口应转 ATTENTION；不要再次自动提升候选，也不要拿候选的
  `live-candidate` 证据代替。

## F13 DryRun 与真实动作结论不一致

- **症状**：预演返回 `canExecute=true`，随后 Confirm 以旧 owner、多 active 或 corrupt
  record 拒绝；或无效 Home 让上层 JSON 解析器直接失败。
- **检查**：DryRun 是否执行与 mutation 相同的 lifecycle owner 判定；五个入口的初始化错误
  是否在统一 JSON writer 内；输出是否恰好一行。
- **判据**：同一固定现场，预演与真实动作的所有权结论必须一致且预演零业务写入；
  无效显式 Home 输出 `status=invalid-home`、exit 1，不创建目录。

## F14 运行时契约拒载（白名单型，非声明面）

- **症状**：core 升级的 boot 闸门报 `did not activate`；启动 stderr 里是插件自己打的行，
  形如 `<entry> (<package>): Error: [pkg] unsupported DSH runtime "0.2.2-rc.5": this build
  is contract-verified against 0.2.1-rc.2, ... Refusing to load.`。清单面上 `engines.dsh`
  可能是宽的（`>=0.2.0`），所以静态闸门和 `npm ls` 都放行。
- **检查**：gate 报告的 `refusalClass=runtime-contract`、`failingEntries`（entry/package/
  message）、`reasonCode=BUNDLE_REFUSED_CONTRACT`。若只有 `did not activate` 而
  `failingEntries` 为空，说明 stderr 没有被采集到，先查 `activationDiagnostics`。
- **判据**：这是**插件拒绝当前 core**，不是 core 坏了。正确动作是
  `Verify -IsolateBundles` 把这些被点名的 bundle 写进候选 `cordis.patch.yml` 的
  `disabled: true` 再继续升级（默认已自动回退到该路线），不要改插件白名单、不要伪造导出、
  也不要把自己降级回旧 core。升级完成后用 `plugin_manager`/`dsh plugin` 逐个处理被隔离的
  插件——先看上游有没有放宽契约的新版本，仍不兼容就保持禁用并记录。
- **常见误判**：把它当 `runtime-error`（普通 throw）贴上“新型失败”标签，然后停下来等人。
  它是最常见的失败类型之一：任何自带版本白名单或 `contract-verified` 断言的插件升级 core
  时都会这样，必须走可归因 → 隔离 → 继续的路径。
