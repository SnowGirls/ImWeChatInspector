# ImWeChatInspector

> ⚠️ **本项目仅用于个人学习与研究，禁止用于任何入侵、窃取、监控或商业用途。使用前请务必阅读文末【免责声明】与【许可协议】。**

一个原生 macOS（SwiftUI）小程序，用于**离线浏览**由配套抓取流水线 `WeChatSqlcipherKeyDumper` 导出的 WeChat 本地数据库副本，并预览、导出收藏的表情。App 本身不做密钥提取与解密，只以**只读**方式打开已经解密好的 `*_decrypted.db`。

本项目与腾讯（Tencent）无任何隶属关系，也不是官方产品。“WeChat”“微信”为腾讯公司商标，此处仅作事实性指代。

## 功能

- **账号概览**：识别本地导出的账号目录，读取账号信息与头像。
- **数据库浏览**：展开库与表，分页表格（100 行/页）、文本列过滤、导出 CSV。
- **Emoji 表情**：按「全部 / 我的表情 / 聊天表情 / 表情包」筛选，按时间倒序（最新在前），多选后导出原图（png/gif/jpg/webp）。
  聊天表情来自消息库（`local_type = 47`），与 `emoticon.db` 重复的以 `emoticon.db` 为准。
- **一键抓取**：位于概览页下半部分，拉起内置的抓取流水线，捕获密钥、镜像并解密数据库（依赖 `WeChatSqlcipherKeyDumper`）；日志连续追加。
- **设置**：可开关「刷新后自动复制最新聊天表情」（默认开启）。

## 构建

```bash
bash scripts/build.sh            # Release
bash scripts/build.sh Debug      # Debug
# 或直接用 Xcode 打开 ImWeChatInspector.xcodeproj 按 ⌘R
```

产物：`build/Build/Products/<Config>/ImWeChatInspector.app`（ad-hoc 签名，无沙盒）。

构建会把 `scripts/*.sh` 与预编译的 universal dylib 放进
`Contents/Resources/WeChatSqlcipherKeyDumper/`（只打包二进制与脚本，不含 C 源码）。
App 首次运行时复制到 `~/Library/Application Support/ImWeChatInspector/WeChatSqlcipherKeyDumper/` 再执行；
抓取产物写到同级的 `out/`，与流水线分开。

环境要求：macOS、Xcode Command Line Tools（`clang`/`codesign`）、本机安装 WeChat
（默认 `/Applications/WeChat.app`）。`sqlcipher` 首次抓取时通过 Homebrew 安装（`brew install sqlcipher`）。

## 使用

1. **概览**：抓取工具固定使用 App 内置流水线；数据目录默认 `~/Library/Application Support/ImWeChatInspector/out/`。概览页下半部分即「一键抓取」，点「开始抓取」后会提示退出原版 WeChat，随后以 `DYLD_INSERT_LIBRARIES=weixin-key-dumper.dylib` 启动一个 WeChat runtime 副本；在副本里登录并打开几个会话后，脚本捕获密钥、镜像并解密，App 自动刷新。
2. **数据库**：在侧边栏展开库与表，右侧浏览、过滤、导出 CSV。
3. **Emoji 表情**：多选后导出表情原图。
4. **设置**：开关刷新后自动复制最新聊天表情。

## 数据与安全

- 数据库只读打开，绝不写回原始加密库或镜像。
- `wechat_db_keys.json` 含明文密钥，应用不会上传它；请勿将 `out/` 目录、`*.db`、`*.dylib`、密钥文件提交到任何仓库。
- App 不启用 App Sandbox / Hardened Runtime（需要拉起带 `DYLD_INSERT_LIBRARIES` 的 WeChat 副本），**仅适合本机源码构建自用**。
- 表情图片解析顺序：本地缓存 → 库内 `thumb/cdn/extern/encrypt_url`（必要时用 `aes_key` 解密）。
- 部分商店表情需要访问第三方接口补全下载链接；头像/表情可能回退在线地址。

## 已知限制

- FTS 虚拟表（`*_fts`）依赖 WeChat 私有分词器，用系统 SQLite 查询会报 `SQL logic error`；导出不受影响。
- 表格里的 BLOB 只显示字节数，CSV 中为 `<blob N bytes>` 占位。
- 表情缓存镜像是抓取时的快照，之后新下载的表情需重新抓取才能本地预览。
- 聊天表情依赖 libzstd 解压消息：构建时会把 libzstd 打进 `Contents/Frameworks`（构建机需装 Homebrew `zstd`，或自备 `Support/libzstd.1.dylib`），运行时优先加载 App 内置副本；未缓存到本地缩略图的表情会显示「无预览」。
- 抓取最多等 900 秒（可调整），超时后已捕获的部分仍会保存。

## 自检

```bash
./build/Build/Products/Release/ImWeChatInspector.app/Contents/MacOS/ImWeChatInspector --selftest
```

---

## 免责声明

1. 本项目**仅供个人学习、研究与技术交流**，用于理解本地数据库结构、SQLCipher 与应用自身数据管理机制。
2. 本项目**不是** WeChat/腾讯官方产品，与腾讯公司**没有任何关联、授权或背书**。“WeChat”“微信”等名称与商标归腾讯公司所有，此处仅为指代性使用。
3. 使用者必须**仅对自己合法持有、自己有权访问的账号与设备**上的数据使用本项目。**严禁**用于未经授权访问他人数据、窃取隐私、规避安全机制、监控、批量采集或其他任何违法违规行为。
4. 使用者应自行评估并承担使用本项目可能产生的**全部法律责任与风险**，包括但不限于违反 WeChat 用户协议、软件许可协议、以及所在国家或地区的法律法规。作者不对任何直接或间接后果负责。
5. 本项目按“现状（AS IS）”提供，**不提供任何明示或暗示的担保**（包括但不限于适用性、无侵权、可用性）。作者不保证其正确性、安全性或持续可用。
6. 作者保留随时修改、暂停或终止本项目的权利。

## 许可协议（License）

**本项目采用 MIT 许可证（MIT License）授权。**

```
MIT License

Copyright (c) 2026 ImWeChatInspector contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

> 许可协议仅授予对本项目**代码**的使用权限，**不构成**对 WeChat/腾讯的数据库、密钥、表情资源或任何第三方内容的任何授权。使用者在使用相关第三方内容时须自行遵守其各自的权利与协议。
