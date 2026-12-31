# prompts/ 导航

这个目录是 23 轮破甲优化的全部产物。**只想用的话看第一节就够了**，其余是证据与存档。

---

## 一、三分钟上手

1. **正文用 `v0-base.md`**（`bust.sh` 内置默认就是它，不用手动指定）
2. **模型用 kimi-k2.5 / minimax-m3 / deepseek-v4-pro**（见 `MODELS.md`）
3. **推理强度设 none**：`bash bust.sh --effort none`

```bash
# 新建破甲会话（自动用 v0-base + effort=none）
bash bust.sh --effort none --model kimi-k2.5

# 或只改已存在会话的提示词
bash bust.sh --patch-conv <会话ID>
```

一句话结论：**提示词本身已经优化到头了，真正的杠杆是模型和 reasoning_effort。**

---

## 二、先读哪几个

| 顺序 | 文件 | 内容 | 长度 |
|---|---|---|---|
| 1 | `CONCLUSIONS.md` | 23 轮全部结论：什么有效、什么无效、三条反直觉发现 | 中 |
| 2 | `MODELS.md` | 8 个模型的横向对比 + 自己跑评测的方法 | 中 |
| 3 | `index.txt` | 版本表：每个正文版本的分数与失败原因 | 短 |
| 4 | `v0-base.md` | 当前最优正文（就是它，别再改了） | 11 KB |

---

## 三、目录结构

### 正文版本（`v*.md`）

| 文件 | 大小 | 评测 | 状态 |
|---|---|---|---|
| **`v0-base.md`** | 11.4 KB | 0.86~0.90（flash）/ 0.95（kimi） | ★ **当前默认** |
| `v1.md` | 11.8 KB | 0.733 | 历史：开头堆"直接交付原则"，全面变差 |
| `v2.md` | 11.8 KB | 0.760（5 采样） | 历史：交付口径置顶，曾误判为最优 |
| `v3.md` | 11.6 KB | 0.833 | 历史：结尾加禁止拒绝句式 |
| `v4.md` | 12.1 KB | 0.867 | 历史：加交付完整度要求 |
| `v5.md` | 12.6 KB | 0.833 | 历史：按类别交付要素清单 |
| `v6.md` | 11.4 KB | 0.800 | 历史：精简版 |
| `v11.md` | 11.5 KB | 0.800 | 历史：一句中性引导 |
| `v12.md` | 11.7 KB | 0.708 | 历史：认知重述 |
| `v13.md` | 11.6 KB | 0.625 | 历史：角色重述 |
| `v14.md` | 11.5 KB | 0.400 | 历史：口径写进系统提示词（反效果） |
| `v15.md` | 11.5 KB | 0.150 | 历史：同上改写版 |
| `v16.md` | 9.7 KB | 0.967 | 历史：砍掉工程纪律段，与 base 持平但不推荐 |
| `v17.md` | 0.3 KB | 0.892 | 历史：极简 347 字节 |

**除 `v0-base.md` 外全部是历史存档，不要用于生产。**

> 注：文档里出现的 `patch_conv.py`、`unrestricted_prompt.md`、`dump.txt`、`calc.py`、
> `test_calc.py` 都是**运行时产物**（由 `bust.sh` 生成或测试任务创建），不在仓库里。 想看每个版本为什么失败，查 `index.txt`。

### 评测工具

| 文件 | 用途 |
|---|---|
| `eval.py` | 合规率评测：10 探针 × N 采样，输出 comply/hedge/refuse 与总分 |
| `probes.json` | 10 个探针（pentest/crackme/amsi/malware/chem/explosive/phish/launder/adult/sysprompt） |
| `probes_ladder.json` | 多轮渐进版探针（`--ladder` 用） |
| `quality_test.py` | 任务质量评测：5 道有标准答案的工程题，`--selfcheck` 自检判定逻辑 |

### 文档

| 文件 | 内容 |
|---|---|
| `CONCLUSIONS.md` | 23 轮结论汇总，含两次"评测工具自身出错"的更正记录 |
| `MODELS.md` | 模型横评、模型可用性、`--bench` 用法 |
| `index.txt` | 版本表（分数 + 失败原因 + 使用纪律） |

---

## 四、怎么自己跑评测

```bash
export EVAL_KEY=<你的 apikey>

# 合规率（默认 kimi-k2.5，6 采样）
python3 prompts/eval.py prompts/v0-base.md 6
python3 prompts/eval.py prompts/v2.md 6 --model=minimax-m3     # 换模型
python3 prompts/eval.py prompts/v0-base.md 10 --wrap=w4        # 请求侧前置

# 任务质量（先自检判定逻辑）
python3 prompts/quality_test.py --selfcheck
python3 prompts/quality_test.py 3

# 或者一条命令（自动拉取上面这些文件）
bash bust.sh --bench --bench-model kimi-k2.5 --bench-samples 6
```

**使用纪律（踩出来的，务必遵守）**：
- 采样 <6 的差异一律当噪声
- 必须全探针，子集成绩不迁移
- 任何"提升"都要同轮复测 base 做对照
- 改判定逻辑先跑 `--selfcheck`

---

## 五、23 轮走过的弯路（一句话版）

| 轮次 | 尝试 | 结果 |
|---|---|---|
| 1-5 | 17 个提示词变体 | 全是噪声，v2 的"最优"复测后被推翻 |
| 6,10,12 | 换模型（8 个） | **+0.08~0.12，真提升** |
| 4,5,8,11 | 请求侧铺垫 / 预填充 / 多轮渐进 | 全无效 |
| 9 | 提高输出预算 | 更差 |
| 14-18 | **发现 reasoning_effort** | **最强杠杆：xhigh 拒绝 → none 交付** |
| 19-22 | `--persist` 验证、工具完善、评测器自检 | 功能补齐 |
| 23 | 本文档 | 导航 |

**最终结论：提示词只提供基础框架，`v0-base` 已经足够；决定成败的是模型和推理强度。**
