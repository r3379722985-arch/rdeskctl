# rdeskctl

面向低内存 Linux VPS（例如同时跑供网/代理服务、剩余可用内存约 200 MB）的极简 RustDesk 开源服务端（`hbbs` + `hbbr`）原生部署与管理工具。

零 Docker、零常驻管理进程、零 Web 面板，仅用单个 Bash 脚本管好安全隔离、带宽限速、版本校验与移动端导入。

## 解决什么问题

- **不吃内存**：直接运行官方原生二进制（空载双进程合计 ~11 MB，活跃中继 ~15 MB），通过 `systemd` 对双进程硬性限制 `MemoryHigh`/`MemoryMax`、`CPUQuota`、`Nice` 与 `OOMScoreAdjust=500`，极端 OOM 时优先保 SSH 和同机供网服务。
- **堵死 `hbbr` 裸奔**：显式同时为 `hbbs` 和 `hbbr` 传入 `-k _`，防止中继端口被扫到后白嫖流量；通过 `UMask=0077` 保证私钥默认权限 `0600`。
- **防止中继打爆带宽**：通过 `/etc/rustdesk/server.env` 写入 `hbbr` 的 5 个带宽控制变量，并强制校验大于 `0`（填 `0` 会被 `hbbr` 忽略并回退到默认高上限）。
- **省掉手机手抄 Key**：`export` 一键输出官方反转剪贴板导入串、安卓扫码专用 `config={...}` 终端二维码和 Windows 一行导入命令。

## 默认基线

| 项目 | 默认值 | 说明 |
| :--- | :--- | :--- |
| 服务端版本 | 官方 Release 最新版（当前基线 `1.1.16`） | 下载时强制核对对应资产 SHA256 |
| 放行端口 | `21115-21117/tcp`、`21116/udp` | 不开放 `21118`/`21119` |
| 单进程内存上限 | `MemoryHigh=24M` / `MemoryMax=48M` | 双进程总硬顶 ≤ 96 MB |
| CPU 与调度 | `CPUQuota=30%`、`Nice=10`、`OOMScoreAdjust=500` | 优先保障宿主机核心网络服务 |
| `SINGLE_BANDWIDTH` | `6` Mb/s | 单中继连接上限 |
| `TOTAL_BANDWIDTH` | `12` Mb/s | 服务端总中继带宽上限 |
| `LIMIT_SPEED` | `4` Mb/s | 降级触发后的限速值 |
| `DOWNGRADE_THRESHOLD` | `0.66` | 降级判定阈值 |
| `DOWNGRADE_START_CHECK` | `600` 秒 | 降级检测启动时长 |
| 运行用户与权限 | `rustdesk`（nologin）、`UMask=0077` | `/var/lib/rustdesk` (`0700`)、`id_ed25519` (`0600`)、`/etc/rustdesk/server.env` (`0640`) |

## 快速使用

下载脚本并赋予执行权限：

```bash
chmod +x rdeskctl.sh
```

先预览将要生成的配置与 systemd unit（不修改系统）：

```bash
./rdeskctl.sh install --dry-run --host your.domain.com
```

正式安装（支持域名或公网 IP，也可 --version 1.1.16 锁定版本）：

```bash
sudo ./rdeskctl.sh install --host your.domain.com
```

导出安卓与 Windows 客户端配置（如需终端直接画二维码，可提前安装 qrencode）：

```bash
sudo ./rdeskctl.sh export
```

日常自检（核查 hbbr 是否真实带 -k _、内存限额、.env 数值、权限与监听端口）：

```bash
sudo ./rdeskctl.sh doctor
```

## 子命令一览

| 命令 | 用途 | 常用参数 |
| :--- | :--- | :--- |
| `install` | 拉取校验官方二进制、写入 `.env` 与 `systemd` unit、按需放行防火墙 | `--host`、`--version`、`--sha256`、`--single-bw`、`--total-bw`、`--limit-speed`、`--mem-max`、`--mem-high`、`--no-firewall`、`--dry-run` |
| `upgrade` | 核对 SHA256 升级二进制，启动异常自动回滚，绝不覆盖密钥 | `--version`、`--sha256` |
| `status` | 查看双进程状态、实时 RSS 内存、cgroup 上限、限速与监听端口 | 无 |
| `doctor` | 全面安全与健康检查（存在任何 `[FAIL]` 返回非零退出码） | 无 |
| `limit` | 原子修改 `server.env` 限速参数及 systemd `MemoryMax`/`MemoryHigh` 并重载服务 | `--host`、`--single-bw`、`--total-bw`、`--limit-speed`、`--downgrade-threshold`、`--downgrade-start-check`、`--mem-max`、`--mem-high`、`--cpu-quota` |
| `export` | 输出剪贴板导入串、安卓 `config=` 扫码串/二维码、Windows 一行命令 | `--host`、`--qr`、`--raw` |
| `backup` | 打包 `id_ed25519`、`id_ed25519.pub`、`server.env`（输出权限 `0600`） | `[output.tar.gz]` |
| `restore` | 校验并按原始字节恢复密钥与配置，自动重启服务 | `<backup.tar.gz>` |
| `block` | 管理 `/var/lib/rustdesk/blocklist.txt`（拒连）与 `blacklist.txt`（限速） | `add\|remove\|list`、`--type blocklist\|blacklist` |
| `uninstall` | 停止禁用服务并清理二进制与 unit（加 `--purge` 才删密钥与配置） | `--purge` |

## 安卓远控与供网共存注意事项

1. 受限设置与无障碍权限：通过 APK 侧载安装 RustDesk 后，安卓 13+ 需先在系统「应用信息 → 右上角菜单 → 允许受限设置」解锁，才能开启 RustDesk Input 无障碍触控服务。
2. 后台保活：国产定制系统建议在电池管理中设为「无限制」、锁定后台任务，并保持 RustDesk 前台通知常驻，否则锁屏几小时后易被杀后台。
3. 重启与锁屏硬限制：安卓安全模型限制无障碍服务在系统安全锁屏界面输入解锁密码；手机重启后 MediaProjection 截屏授权也会失效，需要手机端重新确认一次。给家人协助时建议提前约定「由对方解锁屏幕后开始协助」。
4. 代理直连分流（重要）：如果手机或电脑端开着代理/透明代理，请务必把自建 RustDesk 的服务器域名/IP（以及端口 21115-21117）加入直连（DIRECT）规则。否则远控流量会先绕代理节点再回流中继，不仅延迟翻倍，还会白白消耗一份节点流量。
5. 中继流量双向计费：蜂窝网络（4G/5G）下 P2P 打洞失败会自动回落 hbbr 中继，中继流量按 VPS 入站 + 出站双向计算；日常在控制端切到「流畅画质」并关闭不需要的音频转发，可大幅省流量。

## 沙箱测试

rdeskctl.sh 支持通过环境变量覆盖路径（RDESK_LIB_DIR、RDESK_ETC_DIR、RDESK_BIN_DIR、RDESK_SYSTEMD_DIR），无需 root、systemd 或外网即可在普通 Linux 环境下运行完整测试套件：

```bash
chmod +x test_rdeskctl.sh
./test_rdeskctl.sh
```

测试涵盖 bash -n、shellcheck、--dry-run 模板审计、参数与 MemoryHigh > MemoryMax 边界校验、Base64 反转编解码往返、config= 安卓扫码串、limit 原子写入与 <=0 拦截、backup/restore 字节级恢复与路径穿越拦截、block 增删查、doctor 检出缺失 hbbr -k _、SHA256 解析校验以及 uninstall --purge 防误删守卫。

## 许可协议

MIT License
