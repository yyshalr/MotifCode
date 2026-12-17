# 从画布选中对象到保存源码

以一次填色为例。画面上的两个图形可能来自同一个绘制函数。修改函数里的颜色会同时影响两个图形，修改一次调用的结果则可能只影响选中的实例。编辑器需要先找到生成来源，再判断用户要求的范围能否单独修改。

[打开矢量图](./gen2-architecture.svg) · [编辑 Mermaid 源文件](./gen2-architecture.mmd)

![Gen2 从工程分析、对象定位到编辑、验证、保存和导出的数据流](./gen2-architecture.svg)

蓝色表示 Swift 与 WebKit，绿色表示 Node.js 子进程，紫色表示两端协作的流程与状态。虚线表示本次请求未继续。图中只画一次源码桥，后续跨进程通信仍沿用同一条连接。

## 运行与定位

[工作台](../Sources/MotifCodeApp/WorkbenchStore.swift) 维护工程、选择和预览状态。[WebKit 舞台](../Sources/MotifCodeApp/MotifStageWebView.swift) 执行作品。源码桥在用于观测的副本中[标记来源](../Tools/source-bridge/runtime/poc/origin-tracer.cjs)，再将真实节点和调用位置[关联到当前画面](../Tools/source-bridge/frame-evidence.cjs)。这些标记不应写入作品。

## 计划与修改

[Swift 客户端](../Sources/MotifCore/SourceBridgeClient.swift) 通过逐行 JSON 与 [Node 入口](../Tools/source-bridge/bridge.cjs) 交互。[操作规划器](../Tools/source-bridge/operation-planner.cjs) 检查目标、锁定状态、作用域和修订。属性变更经[源码翻译器](../Tools/source-bridge/source-translator.cjs)生成局部替换区间。共享引用或其他消费点可能限制可写范围。

时间编辑另需追踪[出现窗口与局部时钟](../Tools/source-bridge/placement-source.cjs)。[时间操作](../Tools/source-bridge/placement-edits.cjs) 区分移动、裁切、拉伸和分割。检查分割时，除了切点画面，还要比较两段各自的相位与再次编辑的结果。

## 候选与落盘

[事务管理器](../Tools/source-bridge/transaction-manager.cjs) 暂存候选，恢复已接受的工作区，等待宿主复核。[验证计划](../Tools/source-bridge/validation-plan.cjs) 与[离屏运行](../Sources/MotifCodeApp/OffscreenWKRenderer.swift)协助核对改动。接受候选后更新内存草稿，显式保存时再检查文件状态并通过[保存日志](../Tools/source-bridge/runtime/engine/save-journal.cjs)协调写盘。

手改源码与撤销重做走[源码桥各自的入口](../Tools/source-bridge/bridge.cjs)，与可视化补丁共用候选事务。复核通过后，Swift 客户端用 `transaction.resolve` 确认候选。验证失败、候选过期或版本变化时，原草稿继续有效。

[导出](../Sources/MotifCodeApp/WorkbenchStore.swift)从已接受的草稿取得快照。HTML 审片台由源码桥打包，PNG 序列由离屏 WebKit 渲染，视频编码可使用 FFmpeg。导出不会替代工程保存。

可从[实例隔离测试](../Tools/source-bridge/tests/instance-isolation.test.cjs)、[时间操作测试](../Tools/source-bridge/tests/timeline-edit.test.cjs)和[事务测试](../Tools/source-bridge/tests/transactions.test.cjs)阅读具体输入、断言与拒绝条件。
