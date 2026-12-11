# 告警通道换成 Slack incoming webhook：ntfy 退役后的唯一要连通的是 sender

ADR-0006 把 router-backup 的失败告警发到自建 ntfy（`https://ntfy.raenzo.com/router`，
token 走 `Authorization` 头）。2026-12-11 home-ops 把 ntfy 整个退役了
（[home-ops ADR-0074](https://github.com/2017fighting/home-ops/blob/main/docs/adr/0074-ntfy-retired-push-leaves-the-cluster.md)），
退役当天路由器上 `ntfy.raenzo.com` 就不再解析（实测 `Could not resolve host`）——
一条**只在失败时用**的通道从此静默：备份失败照旧在日志里留 `ERROR`，但谁也不会知道。
这篇记接替它的通道，以及它和 ntfy/bark 两代在信任模型上的差别。

## 决策

- **通道是 Slack incoming webhook**：`POST {"text": …}` 到 Slack 签发的一个 URL，
  过了那一点全归 Slack——传输、手机端、历史。本仓库不部署、不发布、不备份任何东西，
  这正是 home-ops 那次退役想要的类别。代价是通知**内容**离开本家、由第三方读到；
  这条取舍在 home-ops ADR-0074 里已经拍板，本篇只是跟随。
- **为什么不是别的**：ntfy 的失败在**接收端**——它的 iOS 推送只是唤醒手机、让手机回来
  取正文，漫游中的手机到 Cloudflare 的那一跳不可靠。webhook 把这点倒过来：只有
  **sender**（路由器）需要出站，而那正是每天 700KB 上传已经在走的同一条路。
- **URL 即凭据，所以 URL 只住在 `secrets.conf`**（0600，不进仓库、不进镜像）。
  ntfy 有 server / topic / token 三件，Slack 只有一件：没有账号、ACL 或管理员能把
  publisher 分开，**分开靠的是一 sender 一 URL**（home-ops ADR-0074 定的六个之一，
  这边这一个只代表 `router-backup`）。因此 `backup.conf` 里的告警段整个删掉——
  随镜像分发的 0644 文件里不该有任何一个能发消息的值，而且
  `scripts/deploy-router-backup.sh` 每次都会覆盖它。
- **消息是单字段 mrkdwn 文本**：`{"text":"*路由器备份失败* — <host>: <detail>"}`。
  不用 Block Kit：路由器上没有 `jq`（`jsonfilter` 只解析不生成），每多一层结构就多一行
  手拼 JSON，而这条消息只需要一眼能分清"是哪台机器、出了什么事"。
- **JSON 转义与截断是手写的，按 busybox 的实测行为来**（路由器是 `/bin/busybox` 的
  sh/sed/awk/cut，本机的 GNU 行为不算数）：
  - `\n` `\r` `\t` 一律换成 ` · `（JSON 字符串里这三样裸着非法，Slack 回 `invalid_payload`）；
    相邻的压成一个。转义 `\` 与 `"` 在替换**之后**做。
  - 正文超 4000 **字节**时截断，且不切在多字节字符中间。实现只信 `head -c N`（按字节、准）：
    busybox 的 `sed` 对无尾换行的末行不触发 `$` 锚点，`cut -c` 与 `awk substr` 按**字符**
    计数——这三条都是测出来的，不是猜的。尾部不完整的 UTF-8 序列按前导字节声明的长度剥掉。
  - 现实中正文只有一两百字节（`die()` 拿到的是脚本自己拼的一句话，不含 rclone 的输出），
    截断是兜底，不是常态。
- **`curl -f` + 显式状态码，加 `--retry 3 --retry-delay 2`**。`-f` 是从 bark/ntfy 两代
  一路继承下来的教训：没有它，404（URL 被吊销）/ 403 对 curl 是"传输成功"，日志会写
  「已送达」而告警其实没出去。`-f` 失败时 curl 丢弃响应体、仍输出 `-w` 的状态码，所以
  日志里有码没 body。`--retry` 只吃瞬时错误（超时、429、5xx、连接层），对 4xx 不重试
  ——实测 DNS 失败重试到 3 次、HTTP 400 一次即停，正是想要的语义：URL 坏了重试没用。
- **发送失败只记日志，不改备份的退出码**（`die()` 调它之后 `exit 1`）。`test-alert`
  的最后一句话必须说实话：成功说"已发送"，否则说"没发出去：<原因>"并以非零退出。

## 验证（2026-12-11，设备上实测）

| 步骤 | 结果 |
|---|---|
| `router-backup test-alert` | `Slack 已送达（HTTP 200）`，`exit 0` |
| 故意失败：`backup.conf` 的桶名临时改错后 `router-backup run` | `exit 1`、`result=failed`；日志 `ERROR 上传 daily/… 失败` 的下一行是 `Slack 已送达（HTTP 200）`；锁已清、哨兵未推进 |
| 转 Webhook 前的坏 URL 探测（`{}`） | `HTTP 400` + `invalid_payload`，没有任何消息发出 |
| 转义/截断 19 个字节级用例（ASCII、CJK、emoji、2/3/4 字节字符的每个切点、控制字符、先截断后转义） | busybox 上全绿 |

第二条正是 home-ops #662 要求的"每个 fail-only 通道都要故意失败一次"：一条从未失败过
的告警通道是没测过的。

## Considered Options

- **保留 ntfy 的 server/topic/token 三件套形状，只换值**：Slack 没有这三件，硬留着会在
  `backup.conf` 里放一个永远为空、又解释不清的 `SLACK_TOPIC`。
- **Block Kit（加粗标题 + 分区正文）**：多十来行手拼 JSON，换来一条失败消息的排版。
- **自己写重试循环**：`curl --retry` 已经是想要的语义，多一层 shell 只多一处出错的地方。
- **把 rclone 的最后一句错误也带进消息**：消息会从一行变成多行且常带缩进 tab；现在的
  detail 已足够定位（去 `router-backup status` 看完整日志）。没做，是个独立的小改动。
- **用 `jsonfilter` 生成 JSON**：它是解析器，不生成。

## Consequences

- **`secrets.conf` 的一项换名字**：`NTFY_TOKEN` → `SLACK_WEBHOOK_URL`。缺它时
  `require_secrets` 照常以「缺少配置项」失败——但告警本身也发不出去（URL 就在那项里），
  只在日志里留 `ERROR`。`scripts/deploy-router-backup.sh` 的提示语跟着说了这一点。
- **escrow 两处要同步**：设备上的 `secrets.conf` 与 chezmoi 的
  `~/.config/router-backup/env`（`NTFY_ROUTER_TOKEN` → `SLACK_ROUTER_WEBHOOK_URL`）。
  轮换 = 在 Slack 里删掉这条 webhook 重发一条，然后两处跟着改；别的五个 sender 不受影响。
- **通知内容经过第三方**：失败消息里有主机名与失败原因（文件名、桶名），没有凭据。
  这是 webhook 这一类通道的共性，记在这里免得日后被当成漏洞发现。
- **路由器自身出站要能用**：这一次验证中途赶上 honk 的节点全部 dead（路由器自己发出的
  HTTPS 全部 `HTTP 000`，连 `www.cloudflare.com` 也是），几分钟后自愈。也就是说**数据面
  坏的时候告警也发不出去**——但那时每天的上传也一样会失败，两者同时哑，日志里都有据可查。
  这不是本次引入的耦合：ntfy 时代 LAN 内入口不经过数据面，webhook 时代经过；换来的是
  接收端不再需要能回到本家。
- **ADR-0006 的告警段改为指向本篇**；那篇的其余内容（R2、rclone、加密、保留策略）不变。
