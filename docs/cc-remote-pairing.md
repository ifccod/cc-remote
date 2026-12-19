# CC 远程可信设备配对协议

3.0 的配对把设备身份与发现地址、设备名和直连短口令分开。Bonjour、IP、设备名以及同一 iCloud 账号只能用于发现或显示提示，不能单独建立信任。

## 首次确认

控制端在已经通过 Tailscale HTTPS 或直连口令认证的会话中调用 `POST /api/pairing/request`，发送 `deviceID`、显示用 `name` 和 Curve25519 Signing 公钥 `publicKey`。主机生成五分钟有效的 `requestID` 和一次性确认码，并返回主机公钥及双方指纹。请求只保存在运行时内存，过期后必须重新发起。

主机本地 UI 读取 `GET /api/pairing` 的 `pending` 数组。用户核对设备名和指纹后，主机本地调用 `POST /api/pairing/<requestID>/confirm`，可带上确认码。只有本机请求可以确认或撤销，远程控制端不能替用户点击确认。

## 存储与后续证明

主机的 Curve25519 私钥和受信任控制端公钥存放在 Keychain，使用 `ThisDeviceOnly` 可访问级别。控制端的设备私钥、设备 ID 和主机公钥同样存放在控制端 Keychain，Keychain account 使用主机公钥的完整 SHA-256 指纹，不使用主机 URL。地址变化只要主机指纹不变就继续信任。文件设置、URL、二维码和日志不保存私钥、长期口令或完整配对 URL。

受信任控制端在 API 请求中发送以下头部。签名内容为 `timestamp + "\n" + nonce + "\n" + method + "\n" + path + "\n" + SHA-256(body)`，签名算法为 Curve25519 Signing。时间戳允许前后 60 秒，主机在内存中记录最近 60 秒的设备 nonce，重复 nonce 会拒绝，主机先验证签名再处理请求。

- `X-TailRemote-Device-ID`
- `X-TailRemote-Device-Timestamp`
- `X-TailRemote-Device-Nonce`
- `X-TailRemote-Device-Signature`

## 主机端待确认通知

主机在收到新的配对请求后发布 `Notification.Name("TailRemotePairingPending")`，`object` 是 `HostController`，`userInfo` 含 `requestID`、`deviceID`、`name`、`fingerprint` 和 `expiresAt`。主机 UI 应在主线程观察这个通知并展示本地确认弹窗。确认或撤销后发布 `Notification.Name("TailRemotePairingChanged")`，其中 `action` 为 `confirmed` 或 `revoked`，并含 `deviceID`。如果 UI 尚未安装观察者，也可以在主机界面打开时调用 `GET /api/pairing` 读取 `pending`。确认接口仍只接受主机本地请求。

## 已知限制

媒体协商响应现在带有 `X-TailRemote-Host-Signature`，主机用自己的配对私钥签名 `sessionID + "\n" + SDP 中的 a=fingerprint 行`，已配对控制端用 Keychain 中的 `hostPublicKey` 校验。已知限制是状态、配对和媒体协商以外的普通 HTTP 响应没有独立签名，旧主机或未配对控制端会跳过主机响应校验。首次配对仍应通过已认证的 Tailscale HTTPS 或用户可核对的主机本地确认完成。
