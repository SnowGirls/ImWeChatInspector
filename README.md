# ImWeChatInspector

> ⚠️ **本项目仅用于个人学习与研究，禁止用于任何入侵、窃取、监控或商业用途。使用前请务必阅读许可协议LICENSE与本文末【免责声明】。**

一个原生 macOS（SwiftUI）程序，用于 **导出/浏览** WeChat 本地沙盒里的数据库副本，以及预览、导出、复制 WeChat 本地聊天/收藏里的表情包。本项目使用 `WeChatSqlcipherKeyDumper` 运行时Dump出 DB Keys (只需获取一次后面重复使用)。

![截图](https://raw.githubusercontent.com/SnowGirls/ImWeChatInspector/refs/heads/master/screenshots/screenshot-emoji.png)


## 构建

```bash
bash scripts/build.sh Release  # Release | Debug
# 或直接用 Xcode 打开 ImWeChatInspector.xcodeproj 按 ⌘ + R
```

构建产物：`build/Build/Products/<Config>/ImWeChatInspector.app`

环境要求：macOS、Xcode Command Line Tools（`clang`/`codesign`）、本机安装 WeChat（默认 `/Applications/WeChat.app`）。`sqlcipher` 首次抓取时通过 Homebrew 安装（`brew install sqlcipher`）。

---

## 免责声明

1. 本项目**仅供个人学习、研究与技术交流**，用于理解本地数据库结构、SQLCipher 与应用自身数据管理机制。
2. 本项目**不是** WeChat/腾讯官方产品，与腾讯公司**没有任何关联、授权或背书**。“WeChat”“微信”等名称与商标归腾讯公司所有，此处仅为指代性使用。
3. 使用者必须**仅对自己合法持有、自己有权访问的账号与设备**上的数据使用本项目。**严禁**用于未经授权访问他人数据、窃取隐私、规避安全机制、监控、批量采集或其他任何违法违规行为。
4. 使用者应自行评估并承担使用本项目可能产生的**全部法律责任与风险**，包括但不限于违反 WeChat 用户协议、软件许可协议、以及所在国家或地区的法律法规。作者不对任何直接或间接后果负责。
5. 本项目按“现状（AS IS）”提供，**不提供任何明示或暗示的担保**（包括但不限于适用性、无侵权、可用性）。作者不保证其正确性、安全性或持续可用。
6. 作者保留随时修改、暂停或终止本项目的权利。
7. 本项目采用 MIT 许可证（MIT License）授权。

> 许可协议仅授予对本项目**代码**的使用权限，**不构成**对 WeChat/腾讯的数据库、密钥、表情资源或任何第三方内容的任何授权。使用者在使用相关第三方内容时须自行遵守其各自的权利与协议。

