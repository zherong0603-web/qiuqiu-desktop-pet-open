# 球球桌面宠物 2.0

一只安静的 macOS 桌面球球：提醒喝水、站起来，也能显示 Codex 是否正在工作。默认不乱走、不循环摇头。

## 普通用户：下载后只做 3 件事

1. 下载 [球球安装包（Mac）](https://github.com/zherong0603-web/qiuqiu-desktop-pet-open/releases/latest/download/qiuqiu-desktop-pet-2.0.0-build203-beginner-macOS.zip)，双击 ZIP 解压。
2. 打开解压出来的文件夹，双击 **球球安装器.app**。
3. 如果 macOS 第一次拦截，右键“球球安装器.app”→“打开”→“打开”。看到桌面出现球球，就完成了。

适用 macOS 13 或更高版本，Apple 芯片和 Intel Mac 都可以。安装器不需要 Xcode、Python、管理员密码或网络。健康提醒默认开启，动作反馈和散步默认关闭，所以球球会保持安静。

这是临时签名包，不是 Apple 公证版。若系统仍拦截，到“系统设置 → 隐私与安全性”点击“仍要打开”。

更多操作：单击球球可打开“摸摸、喝水、站立、更多”；在“更多”里可以暂停健康提醒、打开登录启动或退出。

## 这个公开仓库包含什么

- `app/Sources/`：Swift/AppKit 源码。
- `app/Resources/`：运行所需的球球图集和清单。
- `app/Installer/`：面向新手的原生安装器。
- `app/build-app.sh`、`app/package-air.sh`：构建、自检和打包脚本。

为了保护个人隐私，公开仓库不包含参考照片、生成过程日志、本机绝对路径或私有迁移历史。运行所需的角色资源已随源码提供。

## 开发者：本地构建

需要 macOS、Xcode Command Line Tools 和 macOS 13+ SDK：

```zsh
./app/build-app.sh
./app/package-air.sh
```

构建产物在 `app/build/`；微信/浏览器友好的安装包在：

```text
app/dist/qiuqiu-desktop-pet-2.0.0-build203-beginner-macOS.zip
```

构建脚本会运行内置隐私、自检、图集和 Universal 2 检查。应用只读取 `~/.codex/sessions` 中的结构化元数据，不保存任务正文，不联网，也不申请通知或辅助功能权限。

## 许可证

源码和随仓库提供的运行资源按 [MIT License](LICENSE) 发布。
