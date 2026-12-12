# 小记 Jotter

轻量的本地待办与笔记桌面应用。数据完全存储在本机，无需登录、无需联网，打开即用。

基于 Tauri 2 + Vue 3 + TypeScript 构建，安装包约 3.7 MB。

![Tech](https://img.shields.io/badge/Tauri-2-24C8DB) ![Tech](https://img.shields.io/badge/Vue-3-4FC08D) ![Tech](https://img.shields.io/badge/TypeScript-6.0-3178C6) ![Platform](https://img.shields.io/badge/Windows-x64-0078D4)

<!-- 截图占位：准备好截图后取消注释并替换路径
![主界面](docs/screenshot-main.png)
-->

## 功能特性

### 待办
- 三种状态流转：未开始 / 进行中 / 已完成
- 智能分组展示（按状态与截止时间自动归组，已完成默认折叠，可展开）
- 多种排序：智能分组 / 按截止时间 / 按创建时间 / 按状态
- 截止与提醒时间设置

### 文件夹（待办与笔记各自独立）
- 两级结构：顶层文件夹 + 子文件夹
- 筛选条提供「全部 / 未分类」与各文件夹，选中父文件夹会**聚合显示其子文件夹内容**，并标出条目所属的子文件夹
- **拖动条目到文件夹标签上即可移动**，拖到「未分类」即移出文件夹
- 集中的「文件夹管理」面板：新建、新建子文件夹、重命名、上移/下移、拖拽排序、拖不动时可转为顶层
- 删除文件夹会先提示它下面有几个子文件夹、多少条内容，并可选择把内容**移到未分类**或**移到指定文件夹**
- 文件夹名最长 60 字

### 笔记
- 富文本编辑：加粗、斜体、下划线、删除线、高亮、文字颜色、标题、列表、引用、分割线
- 粘贴 Markdown 自动转换为富文本
- 代码块：语法高亮（highlight.js）、语言选择、块内折叠、一键复制
- 图片：剪贴板粘贴、拖拽插入（自动缩放并转码为 WebP，体积约为原来的 1/5 ~ 1/10）
- 图片交互：单击选中（显示蓝色选中框，Delete 可删除），双击放大预览
- 超链接插入与点击打开
- 文内查找（Ctrl+F）与全局搜索
- 从代码块复制内容粘贴时自动转为纯文本，避免嵌套代码块

### 应用
- 系统托盘常驻：点关闭隐藏到托盘，托盘左键唤起，右键菜单退出
- 深色 / 浅色主题一键切换，偏好自动记忆
- 设置面板：版本信息、数据体积（内容/图片分别统计）、数据目录一键打开
- **分文件存储 + 增量写入**：改一条只写那一条，不会因为库变大而越存越慢
- 写入分块 + 完整性校验 + 原子替换，中断或崩溃不会留下半截文件
- 加载失败时自动停止写盘并提示，杜绝「用空数据覆盖真实数据」

## 下载安装

前往 [Releases](https://github.com/zhuafagithub/Jotter/releases) 下载 `Jotter_x.y.z_x64-setup.exe`，双击安装即可。

要求：Windows 10/11 x64（应用内置 WebView2 运行时检测，系统缺少时会自动提示安装）。

## 数据存储

所有数据保存在本机的一个文件夹里（分文件存储，改一条只写一条）：

```
%APPDATA%\Jotter_xiaoji\
├── index.json                 # 元数据：文件夹树 + 每条待办/笔记的标题、状态、时间等
├── index.json.bak             # 上一次的索引备份
├── items\todo\<id>.html       # 单条待办正文
├── items\note\<id>.html       # 单条笔记正文
└── images\<hash>.<ext>        # 粘贴的图片（按内容命名，同一张图只存一份）
```

- 不上传、不联网、无任何遥测
- 正文与图片分开存：图片不再以 base64 塞在正文里，单篇正文可以很小，图片也不会重复膨胀
- 改一条笔记只写那一个正文文件；`index.json` 只有元数据（1000 条约 200KB）
- 写入都是「临时文件 → 校验 → 原子替换」，中断不会损坏已有数据
- 备份：直接复制整个 `Jotter_xiaoji` 文件夹
- 从 v0.1.x（单文件 `data.json`）升级时，**首次启动会自动迁移**：拆成上面的结构、把内嵌的 base64 图片抽成 `images/` 文件，旧库改名 `data.v2-backup.json` 留档
- 需要便携使用或切换多份数据时，可用环境变量指定数据目录：
  ```powershell
  $env:JOTTER_DATA_DIR = "D:\我的笔记\JotterData"
  ```

## 从源码构建

前置要求：

- [Node.js](https://nodejs.org/) 20.19+ 或 22.12+
- [Rust](https://rustup.rs/) stable（MSVC 工具链）
- Windows 10/11

```bash
# 安装依赖
npm install

# 开发调试（热更新）
npm run tauri dev

# 打包 Windows 安装程序
npm run tauri build
```

构建产物位于 `src-tauri/target/release/bundle/nsis/Jotter_x.y.z_x64-setup.exe`。

## 项目结构

```
sticky-notes/
├── src/                  # 前端（Vue 3 + TypeScript）
│   ├── components/       # 界面组件（导航 / 列表 / 编辑器 / 排序等）
│   ├── stores/           # 数据与界面状态
│   ├── composables/      # 主题等组合式函数
│   └── styles/           # 全局样式与主题变量
├── src-tauri/            # 后端（Rust / Tauri 2）
│   ├── src/lib.rs        # 数据持久化与系统托盘
│   └── icons/            # 应用图标（由 scripts/gen-icon.mjs 生成）
└── scripts/              # 图标生成等辅助脚本
```

## 技术栈

| 层 | 技术 |
| --- | --- |
| 桌面框架 | Tauri 2（Rust） |
| 前端框架 | Vue 3 + Vite |
| 富文本编辑 | TipTap 2 |
| 代码高亮 | lowlight / highlight.js |
| 图标 | lucide |

## 关于作者

万发（[zhuafagithub](https://github.com/zhuafagithub)）
