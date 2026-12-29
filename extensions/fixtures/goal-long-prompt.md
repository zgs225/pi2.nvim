# voice-dictate 预处理优化方案 v2（审核稿）

> 方案基于已完成的 Phase 0 风险试验，**尚未改任何生产代码**。本稿重点说明目标与验收条件。

## 0. 一句话目标

把当前“两套引擎混合兼职”的音频链路，收敛为清晰的三层：

```text
transcribe.cpp（只做 ASR）
sherpa-onnx 预处理域（VAD + 说话人聚类 + 降噪）
helper/bash（只做编排、状态与 UI，不直接碰模型）
```

包含三项改造：
1. **VAD 收拢到 sherpa-onnx**：用 Silero VAD v5 ONNX 替代 transcribe.cpp 的 Silero v6.2 GGUF VAD，所有 VAD 场景统一走一套实现。
2. **预处理进程隔离**：sherpa 原生库与模型只在独立 worker 子进程加载；helper 不通过 ctypes 加载 sherpa。
3. **编排统一**：一个预处理模块统一 VAD/嵌入/降噪/配置/超时/降级/安装 pin；helper、bash、一次性 CLI 共用同一套核心与协议。

**不在本次范围：**
- 不迁移 ASR 到 sherpa-onnx（Cohere nano ONNX 留作后续独立项目）。
- 不改用户可感知交互，不改 `preview.json` / `levels.json` / `.final-raw.*` 契约。
- 不引入 VoxLock、持久声纹、多用户档案或会话内纠错 UI。

## 1. 目标（Goals）

| 编号 | 目标 | 具体要求 |
|---|---|---|
| **G1** | **VAD 单一来源** | 所有 VAD 调用统一走 sherpa VAD ONNX：helper 的 trim/chunk、HUD `level_vad` 确认线程、`active_segments_abs`、预处理 CLI；bash 的 `silence_gate_check` 通过 `--vad-only` 走同一引擎。`transcribe-cli` 只承担 ASR，不再接收 VAD 模型或 `--vad-threshold`。 |
| **G2** | **预处理进程隔离** | helper 主进程不得加载 `libonnxruntime.so` / `libsherpa-onnx-c-api.so` 或任何 sherpa 模型。每个录音会话由一个独立常驻 worker 子进程承载全部 sherpa 调用；helper 只通过帧协议通信。worker 启动失败/崩溃/超时/缺模型时，本会话安全降级，不阻塞录音与最终转写。 |
| **G3** | **编排统一** | 一个 `voice-dictate-preprocess.py` 同时提供 worker 服务模式、VAD-only 模式和整段预处理 CLI；配置解析、模型路径、超时、日志、降级策略集中一处。helper/bash 不再自行拼 VAD/模型命令。 |
| **G4** | **行为与准确率不回退** | 达到 VAD 分段验收线；目标语音不吞字；HUD 声波门控、trim、分块、静音门控、预览/终稿回退、`VD_PREPROCESS=0` 基线行为均通过回归；现有两套验证脚本与新增测试全部通过。 |
| **G5** | **稳定与可运维** | 安装脚本仅多一个 VAD ONNX pin（并用其替代旧 VAD GGUF pin）；`--check` 可核验；worker 崩溃/超时熔断清晰可观测；无孤儿进程、无临时/状态文件泄漏、无硬件依赖（纯 CPU、本地离线）。 |

## 2. 风险试验依据（已完成）

- **VAD parity**：sherpa v2.0.4 C API 可直接加载 Silero VAD ONNX；但必须严格按 `window_size=512` 分块喂入，整段一次喂入会丢失语音段（IoU 0.023）。512 分块 + 末尾 `Flush` 后：
  - Silero v4（sherpa release）：`mixed2` IoU 0.903、`slice30` 0.816；
  - **上游 Silero v5 ONNX（推荐）**：`mixed2` 0.955、`slice30` 0.922，0.3s 短招呼可检出（0.993）；静音/白噪/纯音均 0 段；v5 权重整体优于 v4。
  - 阈值 sweep 对 IoU 影响 <0.03，无法改善段界合并；`min_silence=0.15` 明显改善。
  - 延迟（热态）：sherpa VAD 0.5s 窗 ~2–4ms、3s ~12–20ms、30s ~151–168ms；比 GGUF 子进程慢约 3.5×，但省掉进程启动/加载，绝对值对 1–2s 预算可忽略；模型实例常驻 RSS ~105MB。
- **进程隔离/并发**：单 worker 双 lane 可行：
  - 帧协议 `uint32 header_len + JSON header + raw PCM` 验证通过；ping p50 0.12ms / p95 0.39ms；支持 >64KB 与 1.92MB PCM、粘包/拆包、零字节、坏请求后流同步、截断 EOF。
  - VAD 高频（500ms 窗/250ms 间隔）与 CAM++、DPDFNet 并发 40 轮零错误、零串线；VAD 并发下 p95 ~18ms。
  - **代价**：并发时重 lane 变慢 30%–80%（embed 3s p50 73ms vs 孤立 ~40ms；denoise 10s p50 1075ms vs 孤立 ~600ms，受 GIL/线程争用影响）。
  - 故障隔离：超时迟到响应丢弃、模型缺失降级、非法 op、父进程 SIGKILL 后 worker 随 EOF 退出、一次性 CLI 0.65s 干净退出、无僵尸/孤儿。
  - **实现硬约束**：worker 主循环必须非阻塞分发（同步等待会把 VAD 延迟拉到 382ms、ping 到 2701ms）；父进程用独立读线程按 id demux；VAD 与重预处理各自执行器/独立模型句柄 + 锁。

## 3. 目标架构与关键设计

```text
voice-dictate (bash)
  ├─ voice-dictate-session.py (helper)
  │    ├─ PreprocessClient ── framed IPC ──▶ sherpa worker（每会话一个子进程）
  │    │                                   ├─ vad lane：Silero VAD v5 ONNX
  │    │                                   └─ main lane：CAM++ / DPDFNet / 会话聚类 / finalize
  │    └─ decode 子进程 ──▶ transcribe-cli（只做 ASR）
  ├─ silence_gate_check ──▶ voice-dictate-preprocess.py --vad-only
  └─ whole fallback/file/dry ──▶ voice-dictate-preprocess.py --input/--output
```

### 3.1 VAD 收拢

- **模型 pin**：推荐上游 Silero VAD v5 ONNX：
  - URL：`https://github.com/snakers4/silero-vad/raw/refs/tags/v5.0/files/silero_vad.onnx`
  - 大小 `2,313,101 B`，sha256 `6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396`（MIT）
  - 本地文件名建议 `$BASE/models/silero_vad_v5.onnx`；`VD_VAD_MODEL` 默认指向它（旧 GGUF 路径失效即降级并日志说明）。
- **参数初值**：`threshold=0.5`、`min_silence_duration=0.15`、`min_speech_duration=0.25`、`max_speech_duration=20`、`window_size=512`、`num_threads=1`。其余可用 `VD_VAD_THRESHOLD` / `VD_VAD_MIN_SILENCE_S` / `VD_VAD_MIN_SPEECH_S` / `VD_VAD_MAX_SPEECH_S` 覆盖。
- **喂入契约**：内部固定按 512 采样分块喂 `AcceptWaveform`，末尾 `Flush`，收集 `SpeechSegment(start, samples, n)` 转为 `[(start_sample,end_sample)]`；**整块直接喂入必须被代码路径禁止并有单测门禁**。
- **调用语义**：
  - helper `run_vad(pcm)` 返回 `list[(start,end)]`；`None`=worker/模型不可用，`[]`=确无语音；
  - HUD `level_vad_confirm_loop` 每次 500ms 窗口独立 VAD 请求，短超时；失败/超时保持现有熔断→纯能量门控语义；
  - bash `silence_gate_check` 调用 `--vad-only`（一次性 sherpa 子进程），保持现有“VAD 无段 + 峰值阈值”双条件；
  - 预处理 standalone `preprocess_wav_file` 内部使用同一 VAD adapter，不再 spawn transcribe-cli。

### 3.2 进程隔离与 worker 协议

- **生命周期**：helper 在 ffmpeg 启动后异步拉起 worker（不增加热键→首帧延迟）；worker 加载 sherpa 库 + VAD/嵌入/降噪模型一次并常驻；会话结束/cancel 时发送 shutdown 并回收；异常时按 SIGTERM→2s→SIGKILL→reap 清理。
- **协议**：stdio 管道，长度前缀二进制帧：`uint32 header_len + UTF-8 JSON header + 可选 raw PCM`；请求 `{id, op, ...}`，响应 `{id, ok, result, error}`；stdout 严格协议，日志只走 stderr。支持 `ping` / `vad` / `chunk` / `preview` / `finalize` / `shutdown`。
- **双 lane**：VAD 独立执行器/独立模型句柄（低延迟优先），重预处理独立执行器（CAM++/DPDFNet/聚类状态）+ 锁；父端专用读线程 demux；worker 主线程不阻塞。
- **超时预算**（初值，可在验收中微调）：ping 1s、vad 2s、embed/preview 5s、denoise 按时长×3、finalize 30s；预处理 chunk 仍受 `VD_PREPROCESS_BUDGET_S=2.0s` 约束。
- **故障策略**：
  - 启动阶段失败/新会话重试：有限退避重试；
  - **会话中崩溃/挂死：本会话熔断降级**（VAD→纯能量门控/跳过 trim；预处理→原音频透传；finalize 失败则 chunked final 不写 ready，bash 走整段回退）；**不静默带状态重启**，避免聚类/锚点/VAD 状态丢失造成掩码错误；下一会话再拉起新鲜 worker；
  - helper 必须能继续完成录音与转写，不 hang、不吞字、不留孤儿进程/临时文件。
- **bash 一次性路径**：`--vad-only` 和 `--input/--output` 均以独立子进程运行同一核心；失败/超时回退原音频/既有判静逻辑。

### 3.3 编排统一与配置

- 单一归属：`executable_voice-dictate-preprocess.py` 同时承载 VAD adapter、聚类/降噪核心、worker server/client 协议、一次性 CLI；配置解析/超时/日志/降级规则都在此模块。
- helper/bash 改动：
  - helper 删除 transcribe-cli VAD spawn 与临时 VAD wav 逻辑；替换为 `PreprocessClient` 调用；保留 preview/final/trim/empty retry 契约；异步管理 worker；
  - bash `silence_gate_check` 改 `--vad-only`；`transcribe_wav` 的整段/file/dry 预处理逻辑不变（内部改走统一核心）；环境变量透传；
  - install：删除旧 Silero GGUF VAD pin，新增 v5 ONNX pin；`--check` 报告 `vad5`（URL/size/sha256 校验、幂等、`VD_MODELS_DIR` 离线复用）；保持无 sudo、只写 `$VD_BASE`。
- 兼容性：`VD_PREPROCESS=0` 仍与旧基线一致；`VD_VAD_MODEL` 名字保留但默认指向 ONNX；过渡期可保留 `VD_VAD_BACKEND=legacy|sherpa`、`VD_PREPROCESS_ISOLATION=inline|worker` 仅用于 Phase 1 A/B 验证，**最终验收后删除**，不留双轨。

## 4. 实施与验证计划（审核后执行）

### 4.1 并行实现分工（全部子代理只用 `cliproxyapi/muse-ember-1.1`；失败优先复用同一 target）

| 子代理 | 思考等级 | 独占文件 | 职责 |
|---|---|---|---|
| preprocess-core | high | `dot_local/bin/executable_voice-dictate-preprocess.py` | sherpa VAD adapter（v5 + 512 分块 + Flush）、worker serve 模式（双 lane/帧协议/超时/熔断）、`--vad-only`、统一核心；移除 transcribe-cli VAD 依赖 |
| session-helper | high | `dot_local/bin/executable_voice-dictate-session.py` | worker 生命周期/客户端、替换全部 helper VAD 调用、超时/降级/熔断、保持 preview/final/trim/levels 契约 |
| bash-install | medium | `dot_local/bin/executable_voice-dictate`、`executable_voice-dictate-install.sh` | silence gate 改 `--vad-only`、环境透传、install 换 v5 ONNX pin/`--check`/离线复用 |
| verify-preprocess | high | `scripts/tests/**`、`harness.config.json` | 独立验证与验收；不改生产代码；发现问题回报原实现子代理修复并复验；真实模型用例由 env 开关控制 |
| docs | — | `dot_agents/docs/voice-dictate.md` | 更新 VAD 引擎/worker 协议/故障降级/新 pin/验收数据 |

边界保证：三路实现文件互不重叠；接口契约在 Phase 0 结论上冻结（worker 帧格式、消息 op、client API、默认参数）；验收集成测试单独 owner。

### 4.2 验证顺序与验收门禁（可机械判定）

**第 1 关：VAD 正确性与一致性**（冻结夹具，不为过测试改夹具）
- 静音、白噪、纯音夹具：新 VAD 必须 **0 段**（与旧基线一致）。
- 核心真实中文语音夹具（`mixed2`、`slice30s` 等）：样本级 IoU ≥ **0.90**（v5 实测 0.955 / 0.922）；不得整句漏检；若下游 trim/silence gate 出现误判即失败。
- 复杂边界/停顿夹具（`pause_1.5`、`speech_start` 等）：IoU ≥ **0.70** 且记录差异；个别低于 0.70 必须书面说明并经审核豁免。
- 短语音（0.3s）：必须可检出（v5 实测 0.993）。
- 512 分块契约单测：固定 512 喂入与参考实现输出一致；整块喂入路径被禁止/门禁测试覆盖；末尾语音经 `Flush` 可检出。
- 回归：HUD `levels.json` 门控、`VD_SPEECH_TRIM=1`、`VD_CHUNK_MODE=vad`、bash `silence_gate_check` 行为通过；`VD_PREPROCESS=0` 与基线一致。

**第 2 关：进程隔离/协议/并发/故障**
- 帧协议测试：粘包/拆包、>64KB、1.92MB、零字节、坏 JSON/未知 op、截断 EOF、超时迟到响应丢弃且流重同步；ping p95 ≤1ms（本地）。
- 并发压力：500ms VAD（250ms 间隔）与 CAM++ 3s/30s、DPDFNet 10s 并发 ≥40 轮：零错误、零串线、结果 id 对应正确、无死锁；VAD 请求 p95 ≤ **50ms**（风险试验并发下 ~18ms）。
- 故障注入：worker 启动失败、SIGKILL/EOF、缺 sherpa 库、缺 VAD ONNX、VAD/重预处理超时、非法请求：helper 仍能完成录音与转写（原音频或明确错误，不静默吞字、不 hang）；HUD 降级纯能量门控；cancel/shutdown 无孤儿进程、无临时 wav 残留；连续多轮会话无进程/RSS 泄漏。
- 主进程隔离：用 `/proc/<helper_pid>/maps` 或等价测试确认 helper 进程未映射 `libsherpa-onnx-c-api.so` / `libonnxruntime.so`；worker 常驻 RSS ≤ **250MB**（实测 ~110–130MB）。

**第 3 关：集成与延迟**
- helper 通过 `VD_INPUT_FILE` 全流程（真实模型）：preview/committed/final/meta、trim、`matches_chunks`、缓存/降级均符合契约；worker 冷加载在 ffmpeg 启动后异步进行，首帧延迟相对基线增加 ≤ **50ms**。
- 性能：VAD+IPC（0.5s/3s/30s）+ 嵌入 + 可选降噪的预处理总耗时，在 10s/30s 夹具与并发 VAD 干扰下，终稿额外预处理 p95 ≤ **2.0s**（现有预算；实测 v5+并发约 ~1.3s 级别，需在本机复测确认）；超预算必须触发安全透传而非失败或吞字。
- bash `dry` stdout 仅 `raw:`/`l1:`、临时 `.preprocess-*`/VAD 临时文件清理；`file`/整段回退行为正常；`VD_PREPROCESS=0` 基线逐字一致。

**第 4 关：全量回归与交付**
- 现有 `verify-voice-dictate.sh`、`verify-voice-dictate-waveform.sh`、`verify-voice-dictate-speaker.sh`（离线+真实模型模式）以及新增 worker/VAD 测试全部通过；`node scripts/verify.mjs` 全绿；abs-path lint 0 违规。
- install `--check` 只读且列出新 `silero_vad_v5.onnx` pin；默认安装/幂等/离线复用/校验失败拒装通过；代码中不再有 `transcribe-cli` VAD 调用（grep 门禁）；临时 A/B/legacy 开关与旧 VAD GGUF 依赖在验收后清除；docs 更新完成。
- 最终交付验收报告：上述每关的命令、实测数据（VAD IoU/延迟/并发/故障结果/RSS）与已知差异表。

## 5. 需要你确认的两项

1. **VAD 模型 pin**：采用 **上游 Silero VAD v5 ONNX**（推荐，实测 parity 最好）还是 sherpa 官方 release 的 v4 ONNX（体积更小、但短语音/边界稍差）？我推荐 v5。
2. **worker 会话内崩溃策略**：采用 **本会话熔断降级、不自动重启**（推荐，避免状态丢失导致掩码错误），下一会话再拉起；是否同意？

按上述推荐项确认后，我就按第 4 节启动实现与验证。
