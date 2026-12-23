# Android MCP 服务

Android 版云取提供本机 MCP HTTP 服务，地址为 `http://127.0.0.1:8765/mcp`。服务只监听手机的回环地址，不对局域网开放；每个请求需要在 `Authorization` 请求头中携带 `Bearer <Token>`。

## 使用

1. 安装 GitHub Actions 的 **YunGet MCP Build** 工作流产出的 APK（构建产物是调试签名，与正式版签名不同，不能作为正式版原位升级）。
2. 打开桌面上的「云取 MCP」，复制地址和 Token。在 MCP 客户端中添加 HTTP 服务并填写 Bearer Token。
3. 需要按需唤醒时，由已授权的本机调用方启动 `com.yunget.app.X/com.yunget.app.mcp.McpWakeService` 前台服务；服务空闲十分钟后自动停止。部分 Android 版本限制后台启动前台服务，此时可在前台打开云取后重试。

目前提供 `yunget_resolve`（解析分享链接）、`yunget_download`（下载）、`yunget_tasks`（查看任务）和 `yunget_task_control`（暂停、恢复、取消）。下载操作使用云取已有的网盘登录状态。请妥善保管 Token；在「云取 MCP」页面可以重置它。

源码构建使用仓库根目录的 `scripts/ci-build.sh`；GitHub Actions 的 `.github/workflows/mcp-build.yml` 会执行这个脚本并上传 APK 作为工作流产物。构建依赖 TurboDL 0.7.1 的源码、Maven 库及 Android 原生库，脚本会在 CI 中准备它们。
