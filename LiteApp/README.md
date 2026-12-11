# LiteCam

只做三件事的 70mai 记录仪客户端：**连设备 → 看实时画面 → 翻录像**。
按 `../70mai记录仪连接协议.md` 里逆出来的 CGI 协议实现，没有任何第三方依赖（SwiftUI + URLSession + AVKit）。

## 功能

| 页面 | 能力 |
|---|---|
| 连接 | 自动探测 `192.168.0.1 / 192.168.1.1 / 192.72.1.1`，读 `getdeviceattr.cgi` 拿型号/固件 |
| 实时 | 拉 `http://<ip>/cgi-bin/liveMJPEG`，自己解析 multipart 里的 JPEG 帧 |
| 录像 | `getfilelist.cgi` 列文件，点一条走 `http://<ip>/sd<path>` 下载，AVPlayer 播放 |
| 设置 | 主机、connectKey、签名开关、拉流路径、授权码、日志 |

## 签名

```
signkey = md5( "<cgi>?&-k=v...&-timestamp=<ms>" + key )
key = connectKey 为空时用固定盐 73VpsAfdety8FDd0
```

`client.cgi` / `UserconfirmByBanya.cgi` 用盐；其它业务命令用 connectKey（设备授权后下发）。
不确定的设备可以在设置里关掉「请求签名」直连试。

## 已知不确定点（真机要现场校准）

1. `getfilelist.cgi` 的 `start/end/type` 取值：目前传 `0 / now / 0|1`
2. 列表 JSON 的包裹层级：解析器做了宽松匹配（`items` / `filelist` / `files` / 任意数组）
3. 实时流路径：默认 `liveMJPEG`，不同机型可能是 `liveRTSP`（RTSP 需要播放器，本版没做）
4. 授权：`UserconfirmByBanya.cgi` 需要 `value` 授权码，部分机型不需要

UI 里的「日志」就是给现场调参用的，每次请求的 URL 和错误都会打出来。

## 构建

推 `main` 触发 `.github/workflows/build-lite.yml`：macos-15-intel → xcodegen → xcodebuild（不签名）→ 未签名 IPA。
包名 `com.otrecaxj.cam`，最低 iOS 16。
