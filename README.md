# Monitoring

轻量级 macOS 菜单栏系统监控（Apple Silicon / Intel 通用，无第三方依赖，单文件 Swift）。

菜单栏显示 5 个**相互独立**的状态项，各自可单独 Cmd+拖动排序、拖出菜单栏移除（位置与可见性自动记忆），但同属一个应用：

```
24%   79%   44%   61°C   ↑0.15 MB/s
CPU   MEM   SSD   SEN    ↓3.29 MB/s
```

- **CPU**：总体使用率（`host_statistics`，无堆分配）
- **MEM**：口径与活动监视器「已使用内存」一致（App 内存 + 联动 + 被压缩）
- **SSD**：启动卷已用百分比（可清除空间按可用计，与访达一致）
- **SEN**：CPU 温度传感器平均值（直接读 SMC，自动适配 M1–M4 的 Tp/Te/Tf 键；Intel 回退 TC0P）
- **↑/↓**：网络上/下行速率（字节/秒，一律 MB/s，与浏览器、迅雷的下载数字同口径；小数位数随量级变化：<10 两位、<100 一位、≥100 取整）。统计 en*（物理网卡）与 utun*/ipsec*
  （VPN/代理隧道）两组接口，每个方向取两组与进程级统计三者的较大值：
  走代理时同一流量在两层各记一次，取 max 避免翻倍；计数按接口做模 2³² 差分，回绕不出错。

  macOS 26 的 Wi-Fi 新数据通路（skywalk）不再维护物理网卡的入站字节计数
  （`netstat -ib` 的 en0 Ibytes 恒为 0），直连时下行改用 **nettop 进程级统计**
  （与开源应用 Stats 同方案）：每轮对 `nettop -P -L 1` 快照按进程名.pid 做交集差分，
  只统计两次快照都在的进程，避免进程行增删把历史累计算进一个采样窗口。
  TCP/UDP 都覆盖，回环不计入。

各状态项宽度随内容自适应，不留多余空隙；块与块之间的间隔是 macOS 的系统级菜单栏间距（所有应用一致）。

## NET 菜单功能

点击菜单栏 NET 块可使用：

- **网络测速**：国内端点（腾讯 CDN + 昆山杜克大学 Ookla 服务器，自动选延迟低者；
  开代理时国内域名也走直连，测的是真实宽带）。延迟取 5 次 HEAD 最小值；
  下行 4 路并发、上行 3 路并发各持续 10 秒，跑完自动补流；平均丢弃前 1.5s TCP 爬坡段，
  峰值用 1s 滑动窗口。测试中可随时点「停止」，结束后可「再测一次」。
  上行为流式上传（零字节临时文件 + `needNewBodyStream`），才能拿到逐次增量——
  `uploadTask(from: Data)` 的进度回调只在整体发送完成时触发一次。
- **流量统计**：近 1/2/5/12 小时的收发总量（GB）。按分钟分桶（720 桶环形），
  存 UserDefaults（`~/Library/Preferences/local.monitoring.plist`），重启不丢。
  口径：息屏与退出期间不统计。
- **正在联网的进程**：实时刷新窗口（每秒一帧），按流量降序列出各进程的
  实时 ↓/↑ 速率（含 pid），底部有合计行。

## 低资源占用设计

- 默认 2 秒刷新一次，带 500ms leeway 允许系统合并定时器唤醒（`Sources/main.swift` 中 `Config.interval` 可调）
- **nettop 按需采样**：空闲（接口出站 < 8 KB/s，下载/上传必有 ACK 上行，这是零成本的
  活动信号）且进程窗口未打开时，30 秒才轮询一次；一有流量或打开窗口立即恢复每 2 秒
- 息屏/锁屏自动暂停采样，亮屏恢复；全部状态项被拖出菜单栏时不采样
- 磁盘用量每 30 秒才查一次（变化慢）
- 数值未变化的块跳过重绘；采样在后台队列执行（nettop 约 25ms 不卡 UI）
- 无 Dock 图标（LSUIElement），纯 AppKit 手绘视图，无 SwiftUI 运行时开销

## 构建与安装

```sh
./build.sh
rm -rf /Applications/Monitoring.app && cp -R build/Monitoring.app /Applications/
open /Applications/Monitoring.app
```

应用带图标（CPU 芯片 + 活动波形），安装后可在「应用程序」文件夹 / 启动台中找到。

开机自启动：点击任意菜单栏状态项 → 勾选「开机自启动」（也可在 系统设置 → 通用 → 登录项 中添加）。

退出：点击任意一个状态项 → 退出。若全部状态项都被拖出菜单栏，重新打开应用会自动恢复显示。

图标源文件在 `tools/makeicon.swift`，重新生成：`swift tools/makeicon.swift . && iconutil -c icns AppIcon.iconset -o AppIcon.icns`。
