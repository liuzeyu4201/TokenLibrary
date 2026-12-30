# UI 设计与 Awwwards 调研约定

面向所有参与 TokenLibrary 界面开发的 Agent。凡是新增页面或视图、新增交互功能、较大界面改版、工具栏/浮层调整或动效设计（涉及 `clients/Shared/`、`editor/`、`docs/product/family-library/`），动代码前均须按本约定执行。

> 仅修改文案、纯数据与同步逻辑、或不改变视觉层级与交互行为的局部故障修复可跳过。

## 1. 先对齐本平台风格基线

外部调研前，先核对仓库既有的视觉与交互规范，确保不偏离现有体系：

- 视觉规范与已归档 Awwwards 参考：[家庭电子书馆 · 视觉规范](family-library/README.md#视觉规范)
- 入口精简与交互取舍：[书库界面精简记录](family-library/ui-review.md)
- 代码内设计令牌：`clients/Shared/ExportGlyph.swift`（`LibraryPalette`）、`clients/Shared/LibraryMotion.swift`（`LibraryMotion`）、`editor/src/styles.css`

风格定位：**Mac 与 iPhone 共享的冷色克制型家庭图书馆与阅读笔记工具**（冰白/深蓝纸感与夜间深蓝、宋体标题与系统 UI 字体、点封面直达正文、正文与输入区保持静止）。

## 2. 在 Awwwards 检索并学习相近的功能设计

在 `https://www.awwwards.com/`（含 Sites、Elements、Collections）按本次要做的**具体功能模块**查询 2–3 个与本平台风格相近的案例：

- **优先检索方向**：Editorial / Typography、Books / Library / Archive、Minimalist / Clean UI、Reading / Knowledge Tools，以及对应功能部件（目录展开、筛选条、搜索面板、浮动工具栏、书封/卡片悬停与选中态、分栏与抽屉）。
- **重点学什么**：信息层级、留白与排版节奏、状态切换反馈、微动效时机与过渡曲线、空状态与收口细节。
- **明确排除**：重 WebGL / 3D 展示、滚轮劫持（scroll-jacking）、大面积持续装饰动画，以及与 Apple 原生操作习惯或专注阅读冲突的营销页效果。

## 3. 动代码前的必交说明

开始改写 UI 代码或提交界面方案前，需先在回复或方案中给出简短的「Awwwards 设计参考与取舍」：

1. **参考案例（2–3 个）**：Awwwards 页面名称、完整链接，以及与当前功能和平台风格相近之处。
2. **借鉴点**：具体到某处信息层级、交互动作、状态反馈或微动效细节，不写空泛形容词。
3. **舍弃点**：为了适配 Mac/iOS 原生习惯、专注阅读、既有 `LibraryPalette` 配色或辅助功能而主动不采用的部分。

若本次沉淀出可长期复用的高质量参考，同步追加到 [家庭电子书馆 · Awwwards 参考](family-library/README.md#awwwards-参考)。

## 4. 不可突破的 UI 红线

外部设计灵感不得覆盖以下平台约束：

- **专注区静止**：阅读正文与笔记输入区不做持续装饰动画；局部动效收敛在所属视图内，不扩散到搜索、轮询或编辑器更新。
- **无障碍与双端适配**：尊重 `accessibilityReduceMotion`（开启「减弱动态效果」时关闭非必要位移、翻转与飘雪）；主要触控区域不小于 `44 × 44 pt`；兼顾 Mac 键盘快捷键与 iPhone 窄屏布局。
- **视觉一致**：复用 `LibraryPalette` 与 `editor/src/styles.css` 现有色板和字体层级，不凭空引入第二套主色。

## 5. 无网或访问受限时的降级

若当前 Agent 环境无网络权限，或 `awwwards.com` 不可达/触发人机验证：

- 不得编造 Awwwards 链接，也不得尝试绕过访问限制或人机验证。
- 在说明中明确标注「当前环境无法实时访问 awwwards.com」，改为依据 [已归档 Awwwards 参考](family-library/README.md#awwwards-参考) 与现有原生界面组件完成设计对齐。
