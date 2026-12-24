# CC 远程可信设备配对协议

3.0 的配对把设备身份与发现地址、设备名和直连短口令分开。Bonjour、IP、设备名以及同一 iCloud 账号只能用于发现或显示提示，不能单独建立信任。

## 首次确认

控制端在已经通过 Tailscale HTTPS 或直连口令认证的会话中调用 `POST /api/pairing/request`，发送 `deviceID`、显示用 `name` 和 Curve25519 Signing 公钥 `publicKey`。控制端先生成 32 字节随机 `Nc`，只发送 `SHA256("cc-pair-commit-v1\n" + clientPublicKey + Nc)` 承诺。主机生成五分钟有效的 `requestID` 和 32 字节随机 `Nh`，返回 `Nh` 与主机公钥。控制端随后调用 `/reveal` 发送 `Nc`，主机校验承诺后才发布本地待确认通知。双方确认码使用 `SHA256("cc-pair-sas-v2\n" + hostPublicKey + clientPublicKey + Nh + Nc)` 的前 6 位十进制结果在本地派生。没有承诺的旧控制端直接拒绝配对并继续使用口令流程。请求只保存在运行时内存，过期后必须重新发起。

主机本地 UI 读取 `GET /api/pairing` 的 `pending` 数组。用户核对设备名和指纹后，主机本地调用 `POST /api/pairing/<requestID>/confirm`，可带上确认码。只有本机请求可以确认或撤销，远程控制端不能替用户点击确认。

## 用口令登录后直接记住

直连（局域网口令）访问的 `GET /api/status` 带 `pairingByPasscode: true` 时，控制端可以在 `/reveal` 的请求体里再带上用户这次输入的 `passcode` 和当前 Unix 秒数 `timestamp`。主机照常核对承诺，再检查以下条件，全部满足就直接设为可信，不弹核对窗口：

- 请求来自直连，靠口令登录，没有设备签名头；
- 口令与主机当前口令一致；
- 时间相差不超过 60 秒；
- 设备编号还没有被记住，或已记住且公钥相同。

响应为 `{"requestID","revealed":true,"trusted":true}`。不满足时 `trusted` 为 `false`，`reason` 是 `passcode`、`clock`、`device`、`storage` 或 `unavailable`，请求随即作废，控制端照常用口令连接。口令 cookie 的值就是口令，主机分不出新旧登录，所以必须由控制端明确带上 `passcode`；网页端不带，不会被记住。没有 `passcode` 的请求仍走上面的核对流程。

控制端应在发 offer 之前完成这一步，会话才归到这台设备，移除时才能断开。

记住新设备后，主机发布 `TailRemotePairingChanged`，`action` 为 `remembered`，界面必须提示用户。知道口令的人连一次就会被长期记住，重置口令并不会移除它们，所以重置时默认同时移除所有已记住的设备。直连是普通 HTTP，同一网络里能抓包的人也能看到口令。

## 同一 Tailscale 账号直接记住

经 Tailscale 访问的 `GET /api/status` 带 `pairingByAccount: true` 时，控制端可以在 `/reveal` 里带 `account: true` 和 `timestamp`，不能同时带 `passcode`。主机当场重新读取 Tailscale 状态，按转发来的地址找到对方设备。双方 `UserID` 相同、都没有标签、对方不是分享来的设备时，不用口令也不弹核对窗口，直接设为可信。时间和设备编号的要求与口令方式相同，响应也相同，`reason` 多一个 `account`。

带标签的设备共用同一个 `UserID`，所以必须排除。记住之后同样要提示用户。

主机移除设备后，同一账号的设备仍能从 Tailscale 不用口令连接。控制端遇到 `pairing_revoked`，或用户自己忘记了主机，就不应再按账号自动记住它，除非用户重新输口令或在主机上点了允许。

## 存储与后续证明

主机的 Curve25519 私钥和受信任控制端公钥存放在 Keychain，使用 `ThisDeviceOnly` 可访问级别。控制端的设备私钥、设备 ID 和主机公钥同样存放在控制端 Keychain，Keychain account 使用主机公钥的完整 SHA-256 指纹，不使用主机 URL。地址变化只要主机指纹不变就继续信任。文件设置、URL、二维码和日志不保存私钥、长期口令或完整配对 URL。

受信任控制端在 API 请求中发送以下头部。签名内容为 `timestamp + "\n" + nonce + "\n" + method + "\n" + path?query + "\n" + SHA-256(body)`，签名算法为 Curve25519 Signing。时间戳允许前后 60 秒，主机使用单调时钟保留 nonce 至少 125 秒，重复 nonce 会拒绝。直连网关先限速，再以真实读取的请求体摘要验签。

- `X-TailRemote-Device-ID`
- `X-TailRemote-Device-Timestamp`
- `X-TailRemote-Device-Nonce`
- `X-TailRemote-Device-Signature`

## 主机端待确认通知

主机在收到并验证 `/reveal` 后发布 `Notification.Name("TailRemotePairingPending")`，`object` 是 `HostController`，`userInfo` 含 `requestID`、`deviceID`、`name`、`fingerprint`、`code` 和 `expiresAt`。主机 UI 应在主线程观察这个通知并展示本地确认弹窗。确认或撤销后发布 `Notification.Name("TailRemotePairingChanged")`，其中 `action` 为 `confirmed` 或 `revoked`，并含 `deviceID`。如果 UI 尚未安装观察者，也可以在主机界面打开时调用 `GET /api/pairing` 读取 `pending`。确认接口仍只接受主机本地请求。

## 已知限制

媒体协商响应现在带有 `X-TailRemote-Host-Signature`，主机用自己的配对私钥签名 `cc-offer-answer-v1`、sessionID、offer SDP 哈希、answer SDP 哈希和控制端 nonce，已配对控制端用 Keychain 中的 `hostPublicKey` 校验，并拒绝包含多个不同指纹的 SDP。已知限制是状态、配对和媒体协商以外的普通 HTTP 响应没有独立签名，旧主机或未配对控制端会跳过主机响应校验。首次配对仍应通过已认证的 Tailscale HTTPS 或用户可核对的主机本地确认完成。
