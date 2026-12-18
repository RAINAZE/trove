#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""版本号的唯一来源（N-15）。

版本号原来在四处各写一份，改一处忘一处 —— 同一个安装里 Electron 外壳、浏览器扩展、
macOS 包信息和 HTTP 服务标识能各不相同：

    src/electron-shell/package.json     "version": "0.1.0"
    extension/manifest.json             "version": "0.1.0"
    tools/build_mac_app.sh              CFBundleShortVersionString / CFBundleVersion
    src/m1-viewer/server.py             server_version = "eagle-m1/3.0"

以后只改本文件的 VERSION，然后跑：

    python -X utf8 tools/sync_version.py

把版本写进上面三个文件（server.py 直接 import SERVER_ID，不需要同步工具碰它，
所以 HTTP 头里的标识永远跟这里一致）。
"""

VERSION = "1.0.0"

# HTTP Server 头里的服务标识。与 VERSION 刻意分开：它是**历史契约**（前端、扩展与
# 测试都在看这个字符串），格式是 <产品>-<模块>/<接口版本>，跟着 API 走，不跟安装包走。
SERVER_ID = "eagle-m1/3.0"

APP_NAME = "Trove"
