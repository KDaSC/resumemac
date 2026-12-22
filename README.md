# Codex 续航 · 自动版

> **项目尚未完善。欢迎自愿提出建议或提交 Pull Request，帮忙继续完善。**
### 待验证的完善方向

以下是静态审阅发现的潜在问题，尚未构建、运行或复现：

**构建兼容性**：说明要求 Swift 5.9+，但 ResumeMacApp.swift 使用了 macOS 26 的 glassEffect；旧 SDK 可能无法编译。

**续跑记账**：Codex 在后台时，未提交的尝试可能仍被计数，导致同一回合之后不再被选择（Controller.swift、Desktop.swift）。

**错误处理**：thread/read 的非超时错误可能直接跳过该任务，使本次扫描静默漏掉它（RPC.swift）。



macOS 14+ / Apple Silicon。在原生玻璃支持版本上使用 Liquid Glass。使用同机官方 ChatGPT/Pub Codex CLI，不使用 API Key。只在 App 内主动开启后才续跑。
1. 解压并打开。定位已登录的 Codex 账号；需要登录时点「连接 ChatGPT」，只在 OpenAI 官方浏览器页面输入。
2. 选原任务或开启「全部自动续跑」。如果新 App 请求辅助功能，在系统设置仅授权此 App。
3. 只在明确中断的专用测试对话试用。默认不开启，停止时可点「暂停」。
4. 若遇到「没找到原任务专属的消息框」，说明当前客户端没有露出足够的可验证界面结构。它不会转向全局键盘输入。不要用真实正在工作的聊天盲试。
5. 两边都有内容会保留草稿；允许系统通知才能收到独立提醒。后台额度通过 Codex App Server 获取，第一次即查，无已知重置时间则每小时；到已知重置后一分钟再查。
6. 只确认未提交时重试一次；操作结果不明后等待人工核对。日志不含聊天原文、密码和令牌。
## 安装：从源码构建

需要 Apple Silicon Mac、macOS 14 或更新版本，以及可运行 Swift 5.9 或更新版本的 Xcode 或命令行工具。使用前安装官方 Codex 客户端并完成登录。

```bash
git clone https://github.com/KDaSC/resumemac.git
cd resumemac
bash scripts/package.sh
open "dist/Codex 续航 · 自动版.app"
```

构建会先运行测试，并在 `dist/` 生成应用和 ZIP。应用是本机临时签名，未经 Apple 公证；不用关闭系统安全设置。当前没有预编译安装包；真实对话自动续跑仍需真机验证。

## 0.4.2 验收记录的口径
读取超时现在标出具体步骤；第一次读取超时只调度一次重查，不补发；连续超时才通知。默认不自动阅读全部历史的每一页，分页分批处理。macOS 接口（真实登录 UI、辅助功能目标和发送）不能由 Linux 检验；不能拿云端用例结果替代真机证据。

