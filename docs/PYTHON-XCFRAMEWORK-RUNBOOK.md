# DS-Bot iOS 原生 Python（路线 C：BeeWare Python.xcframework）构建手册

本手册说明如何在 macOS 本机或 GitHub Actions CI 中将 BeeWare `Python-Apple-support` 提供的 `Python.xcframework` 链接进 `DSBotStandalone`，彻底替代在 iOS NodeMobile `--jitless` 下不可用的 Pyodide WASM 运行时。

## 1. 依赖获取与 SHA-256 校验（需联网）

在仓库根目录执行：

```bash
python3 scripts/prepare-python-xcframework.py
```

脚本会从 `beeware/Python-Apple-support` 官方 Release 拉取 `3.15-b3`（`Python-3.15-iOS-support.b3.tar.gz`，38.2 MB），核对 SHA-256（`429080dcfab3778b75bbc6548cbfd754dc943cfc6092a92b72022541ff3212a0`），解压至 `ios/Vendor/Python.xcframework`（该目录应保持 `.gitignore` 不入库），并自动裁剪 BeeWare PEP 730 布局下 `Python.xcframework/lib/python3.15/` 内的 `test/`、`idlelib/`、`tkinter/`、`turtledemo/`、`ensurepip/`、`lib2to3/`、`pydoc_data/` 与 `*.pyc`（若找不到 `encodings/__init__.py` 则直接报错退出，不再静默跳过）。嵌入阶段（`ios/project.yml`）会将 `Python.framework`、`lib/python3.15/` 与 `ios-arm64/lib-arm64/python3.15/lib-dynload/*.so` 统一放入 `Frameworks/Python.framework/lib/python3.15/`（作为 `PyConfig.home` 与显式 `module_search_paths` 根目录）。

## 2. XcodeGen 与 xcodebuild 链接参数（需 macOS Xcode）

`ios/project.yml` 保持默认 `DSBOT_PYTHON_NATIVE_ENABLED=0`（未下载 `Python.xcframework` 时仍可零报错编译）。启用原生 Python 构建时传入以下编译参数：

```bash
cd ios
xcodegen generate

# 真机 arm64 构建示例
xcodebuild \
  -project DSBotStandalone.xcodeproj \
  -scheme DSBotStandalone \
  -configuration Release \
  -sdk iphoneos \
  DSBOT_PYTHON_NATIVE_ENABLED=1 \
  DSBOT_PYTHON_SWIFT_CONDITIONS=DSBOT_PYTHON_NATIVE_ENABLED \
  DSBOT_PYTHON_FRAMEWORK_DIR='$(SRCROOT)/Vendor/Python.xcframework/ios-arm64' \
  DSBOT_PYTHON_INCLUDE_DIR='$(SRCROOT)/Vendor/Python.xcframework/ios-arm64/Python.framework/Headers' \
  DSBOT_PYTHON_LINK_FLAGS='-framework Python -lbz2' \
  build
```

> 模拟器构建把 `ios-arm64` 替换为 `ios-arm64_x86_64-simulator`。

## 3. 调用链与隔离设计

- **原生 Bot 会话**：`LocalAgentHost.swift` 的 `pythonRunner` 检测到 `EmbeddedPythonRunner.isAvailable == true` 时，直接调用 `EmbeddedPythonRunner.shared.execute(...)` → `EmbeddedPythonBridge.c`（PEP 587 `PyConfig_InitIsolatedConfig` + `install_signal_handlers = 0`，避免破坏 iSH 的 `SIGUSR2` 与 NodeMobile 信号处理）。
- **Web 工作台 `python_exec` 与后台 `python_job_start`**：`python-execution.mjs` 与 `ios-python-jobs.mjs` 在 `DS_BOT_IOS_HOST === '1'` 时优先走 `rpc.request('native.python.execute', ...)` 路由至同一个 `EmbeddedPythonRunner.shared`，取消时走 `native.python.cancel` → `PyThreadState_SetAsyncExc(tid, PyExc_KeyboardInterrupt)`。

## 4. `pyodide-data-pack` / `python-runtime/` 的去留

- **过渡期**：保留 `scripts/prepare-python-runtime.py` 不删除，桌面/非 iOS 测试环境不受影响。
- **正式切换后**：CI 打包 IPA 时不再调用 `prepare-python-runtime.py`，也不再将 `python-runtime/`（约 15–20 MB 死 WASM 资产）打入 App Bundle。扣除这 15–20 MB 后，引入裁剪版 `Python.xcframework` 的**净 IPA 体积增量约 20–35 MB**（远低于 35–60 MB 上限）。

## 5. 需要联网 / CI / 真机验证的清单

1. **联网验证**：`python3 scripts/prepare-python-xcframework.py` 下载与 SHA-256 校验（当前离线沙箱未联网实跑）。
2. **macOS Xcode 编译验证**：确认 `Python.framework` 头文件 `#include <Python/Python.h>` 与 `-framework Python -lbz2` 在 Xcode 26.6 链接通过，且未触发 iOS 签名/嵌入错误。
3. **iPhone 真机验证**：
   - `python_exec` 执行 `import sys, math, json; print(sys.version, math.factorial(20))` 成功返回；
   - `python_job_start` 审批后后台运行并经 `job_output` 读回输出；
   - 死循环 `while True: pass` 在超时或手动取消时能被 `PyThreadState_SetAsyncExc` 干净打断且不拖垮 App/iSH。
