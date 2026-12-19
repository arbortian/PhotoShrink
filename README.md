# 照片缩小（PhotoShrink）

给 AI 看的学习资料照片批量处理工具（macOS 原生应用，零第三方依赖）。

专门解决 iPhone 拍试卷、讲义、笔记照片发给 AI 时「体积太大上传慢」「桌面杂乱倾斜」「薄纸背面透字」三个问题。

## 主要功能

- **拖拽即用**：把单张照片、多张照片或整个文件夹拖进窗口即可预览与批量处理，支持 HEIC / JPG / PNG 等常见格式。
- **类系统「预览」三栏实时预览**：
  - 左栏：照片列表与缩略图
  - 中间：实时预览画布，支持 **效果 / 原图 / 并排对比** 及缩放查看小字和公式
  - 右栏：色阶直方图（可拖动黑场 / 中间调 / 白场三角）+ 曝光、对比度、清晰度滑杆，所见即所得
- **去透字**：用色阶把薄纸背面透过来的浅灰字洗成白纸，参数自动记住，下次打开直接沿用。
- **裁纸、拉正**：自动识别纸张边界并做透视校正，不额外篡改原图明暗。
- **安全输出到原位置**：
  - 原图不改动
  - 默认输出 `原文件名_缩小.jpg` 到原照片同一文件夹
  - 重名时不覆盖，自动递增为 `_缩小-1.jpg`、`_缩小-2.jpg`、`_缩小-3.jpg`

## 安装使用（推荐）

前往 [Releases](https://github.com/arbortian/PhotoShrink/releases) 下载最新版本的安装包 **`PhotoShrink-1.0.0-Universal.dmg`**：

1. 双击打开 `.dmg` 镜像；
2. 将左侧 **照片缩小（PhotoShrink）** 图标拖入右侧 **Applications（应用程序）** 文件夹；
3. 从「应用程序」或聚焦搜索启动即可使用。

> 本安装包为 **Apple Silicon & Intel 通用架构（Universal Binary）**，已通过 **Developer ID 签名与 Apple 官方公证（Notarized）**，macOS 13.0+ 可直接安装运行，无 Gatekeeper 拦截弹窗。

## 从源码编译与打包

系统要求：macOS 13.0+，已安装 Xcode Command Line Tools。

```bash
# 1. 编译并签名 Universal .app（输出至 dist/PhotoShrink.app）
./scripts/build_app.sh

# 本地快速单架构调试编译
BUILD_UNIVERSAL=0 ./scripts/build_app.sh

# 2. 制作带拖拽安装界面的发布版 DMG（输出至 dist/PhotoShrink-1.0.0-Universal.dmg）
./scripts/build_dmg.sh

# 3. 提交 Apple 公证并装订票据
./scripts/notarize.sh dist/PhotoShrink-1.0.0-Universal.dmg
```

也支持通过根目录快捷脚本一键执行：

```bash
./build.sh            # 本地单架构编译
./build.sh --dmg      # 编译 Universal .app 并打包 DMG
./build.sh --release  # 编译、打包 DMG 并执行 Apple 公证
```
