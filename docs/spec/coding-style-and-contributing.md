# zpi 代码风格与贡献规范

**适用范围**　Zig 0.17.0，zpi 主仓库的新代码和本次触及的代码。本文为项目规范草案，供贡献者和评审者使用。工具链以 [build.zig.zon](../../build.zig.zon) 和 [CI](../../.github/workflows/ci.yml) 为准。核对日期为 2026-12-25。

**第一次贡献**　先搜索已有 Issue 和 PR。文档勘误、小范围修复可以直接提 PR。涉及默认行为、协议、权限或跨模块设计时，先写清目标和验收条件。只提交解决该问题所需的改动，附复现步骤、验证结果和未覆盖范围。

**阅读约定**　“必须”用于语言约束、现有 CI 检查或本文明确要求保护的项目契约。“建议”允许有理由的例外。本文不会自动增加 CI 检查、GitHub 标签、分支保护或合并限制。

## 1. 哪些规则来自哪里

| 依据 | 在 zpi 中如何使用 |
| --- | --- |
| Zig 官方 [Style Guide](https://ziglang.org/documentation/0.17.0/#Style-Guide) 和 [Source Encoding](https://ziglang.org/documentation/0.17.0/#Source-Encoding) | 遵守源码编码要求，采用官方命名、布局和注释建议。命名与行宽靠评审判断 |
| 官方 [0.17.0 Release Notes](https://ziglang.org/download/0.17.0/release-notes.html)、[内存管理](https://ziglang.org/documentation/0.17.0/#Memory)、[测试声明](https://ziglang.org/documentation/0.17.0/#Test-Declarations) | 核实 API、所有权和错误语义。用 `zig version`、`zig env` 找到当前编译器与标准库，用 `zig zen` 查设计原则 |
| [TigerBeetle 的 TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/ba8d4b347cbb29057fd52243d2909b7a830f9336/docs/TIGER_STYLE.md) | 借鉴有界资源、显式单位、区分运行错误和程序不变量。zpi 不设置每函数断言数量或统一行数上限 |
| [Ghostty 贡献指南](https://github.com/ghostty-org/ghostty/blob/22f9233a0f7b85747483ce713411c67be4643d8f/CONTRIBUTING.md) 和 [ZLS 贡献指南](https://github.com/zigtools/zls/blob/c275dd2ec457e6ae302d98a6116e69c6d595c24c/CONTRIBUTING.md) | 借鉴先查重、把需求拆成可验收任务、作者对提交负责、按层测试。保留 zpi 自己的参与方式和构建命令 |
| [zpi 实现规范](implementation-spec.md)、[安全边界](security-boundaries.md)及各协议规范 | 确定模块职责、兼容性、权限和验证要求。外部项目的做法不能改变这些契约 |

遇到冲突，先保证协议、ABI、数据格式和安全语义，再按固定工具链格式化。存量代码可以逐步调整。避免将无关重命名或全库格式化混入功能 PR。

## 2. Zig 代码风格

### 2.1 排版与命名

Zig 源文件使用 UTF-8、LF、末尾换行，无 BOM。用四个空格缩进，左花括号通常与声明同行。列表超过两项时优先逐项换行并保留尾逗号。建议每行约 100 列，长 URL、协议样本和拆开反而难读的表达式可以例外。用 `zig fmt` 整理修改过的文件，提交前运行第 4 节的 `zig fmt --check`。

| 标识符 | 推荐写法 | zpi 示例 |
| --- | --- | --- |
| 类型、类型别名、返回 `type` 的函数 | `TitleCase` | `ToolCall`、`StopReason`、[Handlers](../../src/platform/signals.zig) |
| 普通函数与方法 | `camelCase` | `parseArguments`、`decodeUtf8Step` |
| 变量、参数、普通常量、字段、枚举标签 | `snake_case` | `max_frame_bytes`、`call_id`、`tool_use` |
| 错误名 | `TitleCase` | `error.InvalidSettings`、`error.OutOfMemory` |
| 目录、命名空间、命名空间文件 | `snake_case` | `platform`、`context_budget.zig` |
| 文件本身是带顶层字段的结构体 | 官方建议 `TitleCase.zig` | 若文件只声明 `pub const ToolCall = struct …`，它仍是命名空间文件 |

- 缩写按单词处理，如 `JsonParser`、`readUtf8`、`rpc_client`。保留对外约定的拼写，如 `VERSION`、`ZPI_PI_SDK`、JSON 的 `toolCallId` 和 C 符号。在序列化边界映射内部名字。
- 看完整调用名。已有 `session` 命名空间时优先用 `session.Entry`。避免缺少语义的 `Utils`、`Misc`、`Data` 和重复前缀。像 `ToolContext` 这样有明确职责的现有名称可以保留。
- 不加前导下划线模拟私有字段。用 `pub` 控制声明可见性，用注释说明字段不变量。没有重赋值就用 `const`，把变量放到最小作用域。数字带单位，如 `timeout_ms`、`max_output_bytes`。

### 2.2 接口、内存和错误

文件头用 `//!` 说明模块职责。对调用者有影响的契约用 `///`，写明所有权、切片失效时点、线程约束、可取消性和副作用。普通 `//` 解释决策原因。沿用周围代码的注释语言，新公共 API 建议用英文。参考 [model.zig](../../src/core/model.zig) 的借用说明和 [changelog.zig](../../src/cli/changelog.zig) 的返回值说明。

1. **显式传递资源。** 需要分配的可复用代码接受 `std.mem.Allocator`，需要 I/O 时传入 `std.Io` 或已有上下文。调用者决定分配策略。单次请求或单轮临时数据可使用 arena。需要跨回合、跨线程或在回调之后保留的数据必须转移所有权或拷贝到更长寿的存储。切片本身不拥有内存，容器扩容可能使原切片失效。
2. **就近清理。** 取得资源后立即安排 `defer` 或 `errdefer`。正常离开作用域也要清理时用前者，成功时交出所有权、出错时回滚用后者。注意 `errdefer` 只覆盖所在作用域的错误退出。多步初始化应覆盖部分成功、取消及提前返回。文件和子进程还要明确关闭、终止和回收责任。
3. **保留错误语义。** 常规函数优先用可推导的 `!T`，稳定边界按需声明具体错误集。多实现回调可使用 `anyerror!T` 并在边界转换。不要把内存耗尽、取消、权限拒绝和输入错误合成一个“无结果”。仅在允许丢失的清理或辅助诊断中使用 `catch {}`，说明忽略的理由。对外部输入返回可处理错误，`assert` 与 `unreachable` 只表达有依据的内部不变量。
4. **采用 0.17 写法。** 新代码用 `allocator.print`，0.17.0 的 `std.fmt.allocPrint` 仍是已弃用的转发函数。枚举等适用转换用 `@backingInt` 和 `@fromBackingInt`，先验证外部整数是否为合法标签。读取目标用 `@import("builtin").target`。需要捕获错误值时在 `catch |err|` 中处理，0.17 已移除 `errdefer |err|`。测试优先用 `std.testing.allocator`，需要诊断分配器时再考虑 `std.heap.SafeAllocator`。

下面是一个可独立运行的例子。成功时调用者获得字符串，长度检查失败时由函数回收刚分配的缓冲区。示例只格式化固定宽度范围的整数。处理任意长度的输入时应在分配前限制大小。

```zig
const std = @import("std");

/// The caller owns the result and frees it with the same allocator.
fn requestId(allocator: std.mem.Allocator, seq: u64, max_bytes: usize) ![]u8 {
    const id = try allocator.print("req-{d}", .{seq});
    errdefer allocator.free(id);
    if (id.len > max_bytes) return error.IdTooLong;
    return id;
}

test "request id fits exactly or releases the oversized result" {
    const allocator = std.testing.allocator;
    const id = try requestId(allocator, 42, 6);
    defer allocator.free(id);
    try std.testing.expectEqualStrings("req-42", id);
    try std.testing.expectError(error.IdTooLong, requestId(allocator, 42, 5));
}
```

参见官方 [Lifetime and Ownership](https://ziglang.org/documentation/0.17.0/#Lifetime-and-Ownership)、[errdefer](https://ziglang.org/documentation/0.17.0/#errdefer) 和 [Doc Comment Guidance](https://ziglang.org/documentation/0.17.0/#Doc-Comment-Guidance)。

## 3. zpi 的模块与行为契约

| 修改位置 | 评审重点 |
| --- | --- |
| [core](../../src/core)、[providers](../../src/providers) | 核心对话与工具事件独立于终端和具体厂商。供应商协议转换留在适配层，保留调用 ID、流式分片、结束原因和错误 |
| [runtime](../../src/runtime)、[tools](../../src/tools)、[security](../../src/security) | 由运行时协调资源和生命周期。工具声明能力、校验参数、限制输出并遵守取消。授权先于相应副作用，项目资源加载保留显式信任边界 |
| [cli](../../src/cli)、[tui](../../src/tui)、[protocol](../../src/protocol) | 前端处理各自输入输出，共用策略放在可复用层。JSON、RPC、ACP 等模式的 stdout 只写约定数据，诊断走 stderr。保持无 TUI 构建可用 |
| [platform](../../src/platform)、[wasm](../../src/wasm) | 文件系统、进程与终端差异优先收在平台层。freestanding WASM 核心保持无宿主导入，不能引入原生平台依赖 |
| [plugins](../../src/plugins)、[include](../../include)、[runtime/js](../../runtime/js)、[packages](../../packages) | 区分进程内 C ABI 与进程间协议。说明缓冲区由谁释放、回调数据可用多久、何时可以卸载。跨 C ABI 使用兼容布局和调用约定 |

**检查失败路径。** 外部提供的帧、输出、队列、重试和等待要有可解释的上限或取消条件。请求与应答按协议 ID 关联，明确谁能完成请求以及超时、取消、EOF、迟到回复的处理。不要持有应答方也需要的锁等待它。只有只读且线程安全的工具才能设置 `read_only_concurrent`。重试含外部副作用的操作前，先确认是否可能重复执行。

**保持兼容。** 修改 CLI 选项时核对帮助、配置优先级及[设置文档](../settings.md)。修改持久化格式时说明旧数据的读取和迁移。修改 RPC 时同步[协议](zpi-rpc-v1.md)、[Schema](rpc-v1.schema.json)、相关 SDK 与旧客户端测试。插件变更核对[原生 ABI](native-plugin-abi.md)或[工作进程协议](zpi-plugin-protocol.md)。权限变更说明受影响模式、批准范围和失效条件，覆盖拒绝后无副作用的路径。新增依赖需说明用途、版本固定方式、许可证及跨平台代价。

## 4. 按改动选择验证

从仓库根目录执行。下面是贡献者的本地验证建议，完整平台检查由 [CI 工作流](../../.github/workflows/ci.yml) 定义。纯文档改动检查链接、命令和示例即可。Zig 改动先做格式检查与相关单测，涉及执行路径再增加对应集成测试。

```sh
zig version
zig fmt --check build.zig build.zig.zon src
zig build test -Ddebug --summary all
```

`zig version` 应为 `0.17.0`。修改 `examples/` 或 `tests/` 下的 Zig 文件时还要单独对这些文件运行格式检查。无额外模块依赖的文件可快速验证，如 `zig test src/core/text.zig`。依赖构建图的测试用 `zig build test`。新增测试文件要确认接入 [build.zig](../../build.zig) 或 [E2E 入口](../../tests/e2e/run-all.py)，并检查测试确实执行。

### macOS 和 Linux 的本地验证

```sh
zig build install native-fixtures -Dstrip --summary all
./zig-out/bin/zpi --version
./zig-out/bin/zpi --help
python3 tests/e2e/run-all.py --zpi ./zig-out/bin/zpi
```

完整 E2E 需要 Python、Node、C 编译器、Zig、`rg` 和 `fd` 或 `fdfind`。对齐 CI 时使用 Python 3.12、Node 24.22.1。涉及 pi 兼容时，将 `ZPI_PI_SDK` 指向已安装的 pi SDK 目录，按 CI 准备固定示例后再运行 Zig 和 E2E 测试。E2E 默认从该变量读取 SDK 路径，也可传 `--pi-sdk`。缺失 SDK 或动态库导致的跳过应在 PR 中单列。

| 改动 | 追加验证或证据 |
| --- | --- |
| CLI、TUI、配置、会话 | 覆盖 `tests/integration/test-cli.py` 的相关场景，终端交互附按键与预期状态。影响无界面路径时运行 `zig build -Dtui=none --prefix zig-out/headless` |
| ACP、RPC | 对上面构建的 CLI 运行 `python3 tests/integration/test-acp.py ./zig-out/bin/zpi` 或 `python3 tests/integration/test-rpc.py ./zig-out/bin/zpi`。验证正常、错误、取消和下一请求 |
| 工具、策略、插件 | 用隔离临时目录、模拟服务与夹具验证允许和拒绝路径。C/Zig 插件要实际加载相应动态库，记录系统和架构 |
| WASM | 保留上面的原生 CLI，运行 `zig build wasm` 和 `node tests/unit/test-wasm-core.mjs`。没有 `zig-out/bin/zpi` 时实时 MCP 联测会跳过 |
| Windows、平台层 | 可先跑 `zig build platform-check -Dtarget=x86_64-windows-gnu -Ddebug`。Windows 原生再跑 `zig build test-platform -Ddebug` 和 CI 中的 DLL、CLI 探针。交叉编译只证明可构建 |
| 启动、恢复、体积 | 对同一平台、同等构建选项的前后版本运行 `python3 benchmarks/bench-smoke.py --zpi ./zig-out/bin/zpi`，记录样本数、p50、p95 和二进制大小 |
| 打包、安装、CI | 运行 `python3 tests/e2e/run-all.py --tier unit`，验证目标归档的文件名、布局、摘要和解包后运行结果。普通 PR 不发布资产 |

修复缺陷时优先增加能在旧实现上失败的回归用例。并发测试优先用事件或同步屏障，配合有限超时。默认测试使用临时 HOME、脱敏样本和本地模拟服务，不能要求贡献者提供真实 API key。记录实际运行的命令与结果，区分未运行、跳过、测试失败和 runner 未获分配。

## 5. 提交 Issue

先搜索开放和已关闭的 [Issues](https://github.com/syuchua/zpi/issues) 与 [PR](https://github.com/syuchua/zpi/pulls)。已有同一问题时补充新的复现条件或证据。一个 Issue 聚焦一个可验证的结果。综合调研可以保留为总单，用子任务分别跟踪能够独立合并的改动。用中文或英文都可以，保留原始命令、选项名和脱敏错误文本。

**涉及安全或隐私时先走私密渠道。** 不公开令牌、完整会话、审计日志、敏感路径或未修复问题的利用细节。如果仓库 Security 页提供 **Report a vulnerability**，按 [GitHub 私密报告流程](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability) 提交。没有入口或安全政策时，可在公开 Issue 中仅询问私密联系方式。

### 缺陷模板

标题示例为 `[ACP] 取消权限请求后下一轮 prompt 无法完成`。以下模板可删去无关项。

```md
## 现象
预期行为、实际行为、发生频率和影响。

## 环境
zpi --version 或 commit、安装来源、OS/架构、运行模式。
源码构建补 Zig 版本。终端问题补终端名称、版本和按键。

## 最小复现
1. 准备最小配置或脱敏夹具。
2. 给出可复制的命令和输入。
3. 标出出现偏差的步骤、退出码和最短相关输出。

## 回归线索
最后正常版本、首个异常版本、临时规避方法。未知可留空。
```

### 功能、性能或设计提案模板

```md
## 用户场景和现状
谁在什么流程遇到什么限制？列出版本、相关代码或可复现实测。

## 建议范围
目标、明确不做的事、可选方案与取舍。

## 兼容性与风险
默认值、旧客户端、已有会话、平台、权限或资源成本有何变化？

## 验收
- [ ] 指定输入和可观察结果。
- [ ] 覆盖失败、取消或兼容边界。
- [ ] 说明验证方法和仍需维护者决定的问题。
```

源码引用尽量使用固定 commit 的永久链接。性能数据附构建模式、硬件、样本数及比较基线。明确区分自己测得的数据、外部项目的设置和待验证的推断。建议按影响范围、严重程度、替代方案和依赖关系排序，提案编号本身不代表项目优先级。

## 6. 从贡献到合并

1. **确定范围。** 基于最新 `main` 建工作分支。没有写权限时使用 fork。建议分支名如 `fix/acp-cancel`、`docs/contributing`。较大变更先在 Issue 里说明计划，避免与已有工作重复。设计尚未确定时可用 Draft PR 提前征求意见。
2. **组织提交。** 一个 PR 解决一个可独立评审和回退的问题。将行为变更、测试及相关文档放在一起。把无关重构、批量格式化或工具链升级拆开。不要提交本地配置、凭据、真实用户数据、构建缓存或无关产物。
3. **标题说明结果。** 沿用仓库常见的 `type(scope): summary`，如 `fix(acp): finish pending approvals on cancellation` 或 `docs: clarify plugin buffer ownership`。可选类型有 `fix`、`feat`、`docs`、`test`、`refactor`、`perf`、`ci`、`chore`。这是建议格式，当前没有标题检查。描述破坏性变更时写明旧行为、迁移步骤和回退方式。
4. **关联任务。** 完整解决且目标分支为默认分支时，在 PR 正文写 `Fixes #123`。只完成一部分时写 `Refs #123` 并列出剩余项，避免无意关闭总单。参见 [GitHub 关联规则](https://docs.github.com/en/issues/tracking-your-work-with-issues/using-issues/linking-a-pull-request-to-an-issue)。
5. **负责到底。** 作者应能解释和验证每段提交内容，保留必要的来源、版权与许可证说明，遵守仓库 [MIT 许可证](../../LICENSE)。使用生成工具时同样核查代码、依赖、测试与引用，建议说明实质性辅助的范围。向 Zig 或 ZLS 上游贡献时另行遵守其政策，包括 [Zig 官方社区的 AI 使用限制](https://ziglang.org/code-of-conduct/)。这些限制未自动成为 zpi 的参与条件。

### PR 正文模板

```md
## 目标与关联
填写关联 Issue 编号，说明原行为、用户影响和本次范围。

## 实现与取舍
主要修改、为何这样处理、刻意保留的行为。

## 验证
- [ ] 复现原问题或描述新增行为。
- [ ] 列出系统、架构、Zig 版本、执行命令和结果。
- [ ] 列出未运行、跳过、仍失败的检查与原因。

## 风险与兼容
涉及的协议、权限、数据、平台、性能和回退方式。
如有界面变化，附脱敏前后对比或按键记录。
```

### 评审与收尾

- 作者先读完整 diff，用 `git diff --check` 和 `git diff --cached --check` 检查工作区与暂存区。处理评审意见后注明改动位置和复测结果。
- 评审者优先检查正确性、所有权、取消与回收、权限、兼容性和测试覆盖。阻塞意见说明具体风险与验证办法，风格偏好标明为建议。讨论代码和行为，避免对人作判断。
- 合并前核对验收条件和相关 CI。出现平台容量问题时记录运行链接和未覆盖范围，保留待验证状态。合并后仅关闭已完成的任务，把剩余工作关联到后续 Issue。版本号、发版说明和发布资产由发布流程统一处理。
