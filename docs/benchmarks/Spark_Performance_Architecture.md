# Ludicon Spark (`spark-unity`) 性能优势技术拆解

本文拆解 Ludicon Spark（Ignacio Castaño 开发，涵盖 Spark 1.2–1.4 及 `spark-unity`）在移动与桌面 GPU 上实现亚毫秒至毫秒级（`~1 GPix/s` 量级）ASTC 实时编码的核心工程机制，以及自研 GPU ASTC 编码器的直接借鉴路径。

---

## 1. 核心架构差异总览

| 维度 | 传统离线 / 朴素 GPU 移植编码器（如 `astcenc` 思路） | Ludicon Spark 实时 GPU 架构 | 性能收益来源 |
| :--- | :--- | :--- | :--- |
| **选模策略** | 枚举多组 Partition + Block Mode → 量化解码 → 算 MSE 择优 | **先验一步拍板（Upfront Selection）**，绝不回头测 MSE | 消除内层解码循环与 Warp 分支发散 |
| **纹素驻留** | 整块像素（如 `6×6` = 36×RGBA）驻留寄存器反复遍历 | **单遍流式扫描（Single-Pass Streaming）**，用完即弃 | 消除大块寄存器溢出（Register Spilling） |
| **端点拟合** | 标准全精度最小二乘 + 多轮扰动细化 | **低寄存器最小二乘**（仅需传统方案 **1/3** 寄存器） | 移动 GPU 保持高 Occupancy（并发波前数） |
| **量化与打包** | 依赖 Constant / Shared Memory 查找表（LUT）处理 BISE | **零查找表**，纯 **`int16` 向量化算术**直接编码 | 消除低端移动 GPU 查表延迟与缓存抖动 |
| **算术位宽** | 默认标量 `fp32` / `int32` | 显式强制 **`f16x2` 打包双发射** + 跨架构平衡 `int16` | Mali / RDNA / Apple / Adreno 算力翻倍、寄存器减半 |
| **质量目标** | 纯数学 MSE 最优化 | **感知加权拟合**（面向 `SSIMULACRA2` 调校） | 用单次解析拟合逼近离线多轮搜索的主观观感 |
| **引擎交付** | 常见 `Readback → CPU 上传` 或受限于对齐 `CopyTexture` | 全 GPU 驻留直拷 + 编译期静态特化微内核 | 零 CPU 往返同步开销，循环全常量展开 |

---

## 2. 六大关键技术机制

### 2.1 零误差回评的“一步选模”（No Error-Search Loop）
ASTC 规范包含 1024 种分区种子、16 种色彩端点模式（CEM）、11 种权重网格及多种 BISE 量化阶。传统编码器慢在 **“试编码 → 软解码 → 算误差”** 的闭环循环。
* **Spark 做法**：完全砍掉解码回评环节（*"selects a mode and partition up front and never looks back"*）。
* **实现路径**：预先筛选出**每周期画质收益最高（Highest Quality-per-Cycle）的极小格式子集**；仅根据块内像素的一阶/二阶统计量（均值、主方向极值、通道相关性）一次性决定采用哪一个模式与分区，随后单向执行端点拟合、权重量化与 128-bit 位流写出。整个 Warp/Subgroup 内所有线程执行相同的指令路径。

### 2.2 单遍流式架构与 1/3 寄存器最小二乘（攻克 `ASTC 6×6` / `5×5`）
在 GPU 上从 `4×4`（16 像素）扩展到 `5×5`（25 像素）和 `6×6`（36 像素）时，最大瓶颈不是算力，而是**线程私有寄存器（VGPR）爆炸**——缓存 36 个 `float4` 像素需要 144 个标量寄存器，直接导致移动端 GPU 并发度崩塌并溢出到高延迟显存栈。
* **单遍流式处理（Single-Pass Streaming，Spark 1.2）**：重构算法使每个输入纹素**仅被采样和遍历一次**。读取像素后立即累加进紧凑统计量并回收该像素的寄存器，全程不保存整块像素数组，也不二次读取纹理。
* **低寄存器最小二乘（Low-Register Least Squares）**：对端点线性回归累加器（权重矩与颜色交叉项）做代数压缩，将最小二乘拟合的寄存器占用降至常规实现的 **1/3**。
* **转码边带加速（Sideband Data，可选）**：针对“网络压缩图（WebP/AVIF）→ 客户端实时转 ASTC 6×6”场景，支持在离线端预计算每块数比特的边带提示（如最优分区 ID / 双平面通道），运行时直接读取提示跳过启发式猜测，同时突破流式单遍的画质上限与耗时下限。

### 2.3 显式 `f16x2` 打包向量化（算力翻倍 + 寄存器再减半）
现代移动与桌面架构（Arm Mali Bifrost/Valhall、Qualcomm Adreno、Apple Silicon、AMD RDNA）均支持在一个 32-bit 寄存器内打包两个 `fp16` 并通过单条指令并行计算（Packed `f16x2` Dual-Issue）。
* **绕过编译器自动向量化失效**：由于 IEEE 浮点结合律限制与寄存器布局约束，HLSL/GLSL/WGSL 编译器极少能把标量 `half` 自动打包为满吞吐的 `f16x2` 机器码。
* **Spark 做法（Spark 1.2）**：在 Shader 代码结构上显式将数据组织为双分量半精度向量（如将双通道或对称端点对打包进 `f16x2`），强制后端生成原生打包指令，并在不支持原生打包的旧硬件上保证不退化。

### 2.4 去查找表（LUT-Free）与跨厂商 `int16` 向量化
ASTC 的端点量化阶数繁多且使用 **BISE（三进制 Trits / 五进制 Quints 混合基数编码）**，常规实现大量使用常量表或共享内存表查表编码。
* **查表在移动端的隐患**：多线程随机访问 LUT 会触发 Constant Cache 抖动或 Shared Memory Bank Conflict，在中低端移动芯片上形成严重访存停顿。
* **Spark 做法（Spark 1.3 `ASTC RGBA`）**：**100% 移除端点量化与编码查找表**，用向量化 **`int16` 纯算术指令**直接求解量化值与余数打包。
* **Mali 与 Adreno 异构平衡**：Arm Mali 的整数 ALU 吞吐显著低于浮点 ALU，朴素 `int32` 位运算优化在 Adreno 上提速，但在 Mali 上反而比查表更慢。Spark 通过将整数路径精细改写为打包 `int16` 算术并规避移动端驱动编译器代码生成缺陷，在 Mali 与 Adreno 上同时获得正向加速。

### 2.5 编译期特化微内核（Compile-Time Presets）
* 按**目标块大小（`4×4` / `5×5` / `6×6`）× 通道语义（`RGB` / `RGBA` / `HDR`）× 预设档位**在编译期静态拆分为独立 Kernel：
  1. 彻底消除动态长度数组（避免编译器将寄存器数组降级为极慢的 Local Memory Indexable Temps）；
  2. 所有循环边界固定并完全展开（Full Unroll）；
  3. 不透明 `RGB` 变体在编译期剥离全部 Alpha 与第四通道运算。

### 2.6 全 GPU 驻留与零回读管线（`spark-unity` 集成层）
* 全程脱离 CPU 主线程，不经过 `AsyncGPUReadback` 或 CPU `LoadRawTextureData`；
* Compute Shader 产出的 128-bit 块直接在 GPU 队列内拷入目标硬件纹理（兼容 Async Compute 与渲染管线并行），将引擎侧固定开销压降至单次 Command 提交级别。

---

## 3. 对自研 GPU ASTC 编码器的落地借鉴清单

结合 [ASTC_GPU_Quality_Performance_Standard.md](ASTC_GPU_Quality_Performance_Standard.md) 的三档标准，可将 Spark 的机制按档位分层引入：

| 自研模块 / 档位 | 直接可复用的 Spark 工程策略 | 规避的典型性能坑 |
| :--- | :--- | :--- |
| **`Fast` 档（对标 `≤ 1.3× Spark`）** | 严格限制为 **单遍流式 / 单次解析拟合**（无试错循环），锁定 1~2 个固定 Block Mode，使用 `f16x2` 协方差主轴一步生成端点与权重 | 避免在 `Fast` 档保留任何“试 2~4 个模式比 MSE”的循环，否则耗时直接翻 2~3 倍 |
| **`6×6` 及 `8×8+` 大块 Kernel** | 绝不在单线程声明 `half4 texels[36..144]` 数组：要么采用 **单遍流式统计**，要么采用 **Subgroup 多线程协作单块**（每线程仅持有 1~4 个纹素，用 Wave Intrinsics / 小型 `groupshared` 归约） | 消除大块 VGPR 溢出导致的 `MPix/s` 断崖下跌 |
| **端点量化与 BISE 位流打包** | 将 Trits（除以 3 / 乘 85 移位近似）和 Quints（除以 5 / 乘 205 移位近似）及量化查表全部改写为 **无分支 `uint16 / min16uint` 算术函数** | 消除移动端 Constant Buffer / LUT 随机寻址停顿 |
| **`Medium / Thorough` 搜索档** | 即便做多候选搜索，也先用**低精度流式代理误差（Proxy Error）**筛出唯一胜出模式，**只在最后对胜出者执行 1 次 BISE 量化打包** | 避免在候选循环内部跑昂贵的 BISE 端点量化与插值软解 |
| **Unity 交付管线** | 对 `5×5`、`6×6` 等非 2 的幂块尺寸，补充轻量 Native Rendering Plugin (`IUnityGraphics`) 走底层 **GPU Buffer → Compressed Image** 拷贝 | 避免 `1024×1024` 因无法被 5 或 6 整除而回退到 `8~15 ms` 的 CPU Readback |
