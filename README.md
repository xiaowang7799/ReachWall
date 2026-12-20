# ReachWall · 半屏壁纸

在 iPhone 的「便捷访问」（Reachability）激活时，把当前主屏幕壁纸显示在上方空白区域；退出便捷访问后立即移除，不拦截触摸，也不改变 App 布局。

## 特性

- 自动读取当前主屏幕壁纸，无需手动选图；也可在设置面板中选择自定义壁纸图片。
- 按 SpringBoard 返回的实际下移距离布局。
- 仅注入 `com.apple.springboard`，没有常驻后台服务。
- 通过 PreferenceLoader 设置面板开关插件、选择自定义壁纸、恢复默认壁纸。
- 异步读取并解码壁纸；状态失效或快速退出时丢弃过期回调。
- CI 构建 Rootless 与 Roothide 安装包。

## 兼容性

实现依据公开的 iOS 14 与 iOS 17 SpringBoard Runtime Headers。Rootless / Roothide 包的最低系统版本为 iOS 15.0；工程也保留 Rootful iOS 14.0 的本地构建目标。不同系统版本仍应在真机上验证。

## 使用

1. 在 Sileo、Zebra 或包管理器中安装与越狱环境对应的 `.deb`。
2. 注销 SpringBoard。
3. 确认系统「设置 → 辅助功能 → 触控 → 便捷访问」已开启。
4. 打开系统「设置 → 半屏壁纸」，可开关插件、选择自定义壁纸图片（或清除已选恢复默认）。
5. 按系统原有手势进入便捷访问，即可看到壁纸。

卸载插件并注销即可完全恢复原样。

## 构建

```sh
export THEOS=/path/to/theos
sh build.sh rootless
sh build.sh roothide
# Rootful（iOS 14 可选）
sh build.sh rootful
# 一次构建全部
sh build.sh all
```

产物位于 `packages/`。GitHub Actions 会将 Rootless 与 Roothide 包上传到构建产物和 Release。
