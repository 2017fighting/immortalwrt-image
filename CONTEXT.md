# immortalwrt-image

本仓库是一个**镜像配方**：用纯声明式的配置层把钉住的上游 ImmortalWrt 发布版变成个人固件。与 [openwrt-feeds](https://github.com/2017fighting/openwrt-feeds)（产出包 feed）平级的姊妹上下文。

## Language

**配方**:
本仓库的全部内容——seed 配置、files 覆盖层、feed 引用、钉点的总和。描述"固件长什么样"，不包含任何 ImmortalWrt 源码。
_Avoid_: build plan（那是 openwrt-feeds 侧 SDK 打包的描述；本仓库构建的是镜像）、配置仓库（太泛）

**上游**:
官方 immortalwrt/immortalwrt 仓库。配方在 CI 里直接 checkout 它的钉住 tag，不经过任何中间 fork；2017fighting/immortalwrt 从此不参与构建（纯个人镜像，可有可无）。
_Avoid_: fork（易被理解为携带定制提交的 fork）

**内置**:
包在镜像构建期间从源码编译并安装进固件，出厂即有、不依赖网络。本仓库对自有 feed 包的默认预装方式。
_Avoid_: 预装（与"预置"混淆）

**预置**:
把信任与入口烘进镜像——feed 公钥和注册行，使设备开机即可在线 `apk` 升级。与"内置"互补，不互斥。
_Avoid_: 预装（与"内置"混淆）

**预置注册**:
`files/etc/apk/repositories.d/` 下那两行手写的清单（openwrt-feeds Pages 与 daeuniverse），指向我们自己的二进制 feed，与公钥一起构成"预置"。与 distfeeds 行是两条独立通路：一个管"我们自己的包从哪儿来"，另一个管"上游的包从哪儿来"，改一处不影响另一处。改 feed 版本 = 改这里的 URL（如 `25.12.4`），改完要重新出镜像。
_Avoid_: 仓库列表（太泛，会把 distfeeds 行也算进来）

**distfeeds 行**:
镜像里 `/etc/apk/repositories.d/distfeeds.list` 的每一行。**生成物，不是配方内容**——base-files 安装时按 feeds.conf 的 feed 名逐条拼出来，所以 feed 一进 `feeds.conf` 就默认多一行。只允许出现上游真发布了的 6 条（target packages + base/luci/packages/routing/telephony），多一行就是 404 行（ADR-0008）。
_Avoid_: 仓库清单、更新源（都太泛）；也别把它叫"预置"——预置是手写的那两个文件

**出厂仓库**:
`CONFIG_VERSION_REPO`——所有 distfeeds 行的前缀（host + `releases/<版本>`）。现钉 `mirrors.vsean.net` 且版本段用 `%V` 随钉点走。换域名是策略变更（改 seed + 跑一轮构建，ADR-0008），不是配方修缮，也不是设备侧的活儿。
_Avoid_: 下载源；"镜像站"只指域名那一段，出厂仓库还包含版本段

**natmap**:
官方 packages feed 的端口映射工具，镜像里只取它的 `/usr/bin/natmap`（外加它自带的 `/etc/init.d/natmap` 与 `/etc/config/natmap`，默认不自启）。punchd 是它唯一的调用者：每个 punch 起一个 `natmap` 子进程把端口绑上。名字相近的 **natmapt** 是旧的自有包（init/UCI + 5 个脚本子包 + LuCI 状态页），已随 openwrt-feeds `docs/adr/0002` 删除；两者抢同一批文件，所以老设备要先卸 natmapt 才能装 punchd。
_Avoid_: 把 natmap 与 natmapt 混着说（前者是上游二进制，后者是已退役的壳）

**双信任域**:
两把互不通用的签名钥匙：镜像签名域（key-build 对，签镜像自带的包索引，换钥对存量设备零影响）与 feed 签名域（openwrt-feeds 的 APK_SIGN_KEY，签 Pages 二进制 feed）。
_Avoid_: "签名密钥"不加点名域

**feed 钉点**:
`feeds.extra` 里的源 feed 行（`src-git <name> <url>^<commit>`）——现两行：openwrtfeeds（只剩 punchd；它 exec 的 `natmap` 是**官方 packages feed** 的包，不在这一行里）与 daeuniverse（honk 的打包层；honk 源码另钉在 pins.env 的 HONK_TAG，由 build.sh 克隆进 feed 包的 ./src）。nikki 桥曾随 openwrt-feeds `docs/adr/0001` 拆掉、只剩一行；honk 落地（ADR-0004）后 daeuniverse 成为第二条源 feed。升级 = 改 `^commit`（daeuniverse 行还要同步核对 HONK_TAG 配套）；上游拆包时钉点必须同步跳过去（新包在旧 commit 里不存在）。
_Avoid_: 桥（现在没有桥了，别把钉点行叫桥）

**钉**:
配方对构建对象版本的唯一声明（上游 tag、工具链、feed 钉点 commit 都钉在一处）。钉动则配方动；不动则产物可复现。
_Avoid_: 锁定（含义漂移）

**配方修订号**:
同一钉点下配方自身变更的序号（发布 tag `v<上游tag>-r<N>` 中的 `r<N>`）。区分"上游变了"和"我变了"。

**数据面**:
代理引擎在内核侧接管流量的那一层——现役是 honk：TC/TCX 挂载点加 `daens` 命名空间（ADR-0004）；退场的 mihomo 曾用 TUN 加 `auto-route`/`auto-redirect`。与"核"（用户态的代理进程）分开说：换核不一定换数据面，反之亦然。
_Avoid_: 转发层（那指 nft/ip rule 手写的转面，与数据面是两种实现路径）

**门**:
镜像里预先打开的内核能力开关（如 `CONFIG_KERNEL_DEBUG_INFO_BTF`、`CONFIG_KERNEL_FUNCTION_TRACER`）。门的现役使用者是 honk（ADR-0004）——BTF 是启动硬前提（ADR-0002），ftrace 是 UDP 接收追踪回退的挂接点（ADR-0007）。开它不改变未跑引擎时的任何运行时行为。
_Avoid_: 预留、预置（"预置"在本文里专指 feed 公钥与注册）

**Notification Webhook**:
路由器备份失败时，消息离开设备的路径：**sender**（路由器）向一个由第三方服务签发的 URL 发一条 POST，之后的一切——传输、手机端、历史——都归那个服务（现役是 Slack 的 incoming webhook，ADR-0010）。URL 就是全部凭据，一个 **sender** 一个 URL，所以这里没有账号、topic、订阅者，也没有任何东西被本配方托管或发布。它取代了自建的推送服务器（bark、ntfy），理由是**哪一端需要连通**：服务器要接收端回连到本家，而漫游中的手机正是连不回来的那一端；webhook 只要发送端能出站，那本来就是每天上传在走的同一条路。
_Avoid_: "push server"（那是退役的形状，也是让人想把它要回来的词）；topic、publisher token（URL 没有这些，分开靠 URL 本身）；"推送"（它描述的是服务器把消息送到手机，而 webhook 是把消息交给别人代送）
