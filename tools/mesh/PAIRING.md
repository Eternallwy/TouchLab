# 触界 TL5 单会话配对服务

本目录提供可独立部署的试点服务。它与旧的 SSH 反向通道和 UDP 443 实测入口分离。启动本地测试不会部署服务、访问生产主机或读取钥匙串。

## 本机验证

先按仓库说明准备 Go、Swift 和已校验的 Headscale。仓库根目录下依次运行以下命令。

```sh
bash tools/mesh/test.sh unit
python3 -B -m unittest discover -s tools/mesh -p 'test_pairing_service.py'
bash tools/mesh/pairing-check.sh
```

第三项只绑定回环地址。它使用临时 IP SAN 证书、Swift 配对客户端和测试构建的两个 Go 助手，验证错误指纹拒绝、建房、主机先入网、两次并发领取、UDP 认证探针、激活、续租、DERP 有序流、停止与资源回收。Pad 端领取由 Python 客户端模拟。测试版 Go 助手使用本地 JoinLab 注册，生产地址校验保持不变。公网、真实 Android 输入法、服务器资源占用和证书轮换需单独验证。

## 隔离部署

目标是已有公网 IPv4 的 Linux 主机，需支持 systemd 的 LoadCredential，Python 3.11 及以上，OpenSSL 位于 `/usr/bin/openssl`。使用现有非特权高端口方案，只为测试来源开放 TCP 8443、TCP 8444、UDP 8444。不要替换现有 443 监听或向公网暴露 Headscale 管理接口。设置主机级连接与流量限制。使用公司网络或有现成安全组时按测试出口地址限制访问。

1. 在服务器新建 root 管理的 `/opt/touchlab-pairing`。复制 `pairing_service.py`、`pairing_mesh.py`、`pairing_cert.py`、`headscale.py` 和 `relay_listener.py`。使用与服务器 CPU 匹配的 Headscale 0.29.9 Linux 发布产物，核对该发布的官方校验值，安装成同目录 `headscale`。目录和代码只能由管理员写，服务账户只需读取和执行。
2. 以下命令仅用于新试点实例。先设置 `PUBLIC_IPV4` 为经确认的服务器公网 IPv4。生成的是 **配对 API** 的 90 天 IP SAN 叶证书，打印指纹，不打印主机登记令牌。

```sh
umask 077
install -d -m 0700 /etc/touchlab-pairing
cd /etc/touchlab-pairing
python3 -E -s -B /opt/touchlab-pairing/pairing_cert.py "${PUBLIC_IPV4:?}" tls
python3 -c 'import secrets; open("host.token","x").write(secrets.token_urlsafe(32)+"\n")'
printf 'PUBLIC_IPV4=%s\n' "$PUBLIC_IPV4" > endpoint.conf
```

3. 将 `systemd/touchlab-pairing.service` 安装到 `/etc/systemd/system/`。运行 `systemd-analyze verify /etc/systemd/system/touchlab-pairing.service` 后执行 `systemctl daemon-reload` 和 `systemctl start touchlab-pairing`。首次试点先不设开机自启。通过独立可信通道核对公网 IP、API 端口、指纹并交付 host.token 到授权 Mac 的配对设置。令牌仅供主机使用，勿发进二维码、聊天或日志。
4. 先确认空闲时仅 TCP 8443 对外监听。建房返回后 TCP 和 UDP 8444 启动，头节点的注册和 DERP 均经受限 TLS 入口。逐项核验被拒绝邀请、第二次扫码、双屏控制、主动停止、服务重启和过期后的回收。记录时间、版本和脱敏指标后再决定是否启用常驻。
5. 到期前主动停止会话，确认状态为 idle，停止服务。用新目录生成新证书，替换凭据并同步 Mac 上的固定指纹后重启。登记令牌泄露时立即关停并轮换令牌。回退时先在 Mac 点停止，再停用试点服务和对应入站规则，移除 Mac 配对配置后使用原北京入口重新配对。不要复用旧二维码。

## 协议与故障处理

所有请求为 HTTPS POST、HTTP/1.1、Content-Type application/json，使用 Authorization Bearer。URL 不含凭据。API 证书由 Mac 事先登记，Pad 从码中取得 IP 和证书指纹。独立房间使用新证书与两枚单次组网凭据。每次销毁临时 Headscale 数据库、监听、密文片段缓存与绑定。MAC 和 Pad 使用不同的组网凭据；应用配对秘密只在本地生成并用于端到端认证。

| 路径 | 凭据 | 请求体与状态 |
| --- | --- | --- |
| /v1/create | 主机 | `{}` 返回 room、ticket、pin、port、key 和 120 秒有效期 |
| /v1/claim | 领取票据 | `{"room":"…"}` 一次性领取，仅返回本端组网参数，60 秒内待批准 |
| /v1/activate | 主机 | 同上，本地明确批准后进入 60 秒租约 |
| /v1/renew | 主机 | 同上，每 20 秒续期，建房后 15 分钟硬截止 |
| /v1/end | 主机 | 同上，撤销后返回零有效期 |
| /v1/status | 主机 | `{}` 仅读阶段和累计计数，不返回房间标识或凭据 |

返回 401 代表凭据错误，409 表示已占用或阶段不符，410 表示失效或已兑换，429 为限流，503 为服务不可用。请求超时后避免自动重放一次性票据。服务停止或外层租期结束不代表对端间的直连立即消失，端侧必须独立执行停止与租期校验。

有序流复用两端在 tsnet 内的 TCP 41781 角色握手，产品模式双方显式启用 `TOUCHLAB_SESSION=1`。应用只经子进程私有管道发送 `SESSION <标准带填充 Base64 密文>`。每帧 28…8192 字节，发送队列最多 8 条。连接保活不会更新任何应用输入资格。该流沿用 tsnet 的直连或 DERP，UDP 8444 专用于原实时控制、视频与补片。
