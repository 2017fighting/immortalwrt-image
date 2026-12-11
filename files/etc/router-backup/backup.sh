#!/bin/sh
#
# router-backup —— 路由器配置的定时快照，远端是 Cloudflare R2 的一个私有桶。
#
# 取舍与依据见 docs/adr/0006-router-backup.md；恢复步骤见 docs/restore-router.md。
#
# 用法：
#   router-backup run          备份一次（cron 的默认入口）
#   router-backup status       最近一次结果（含日志尾部）
#   router-backup test-alert   只发一条 Slack 测试消息，不碰备份
#
# 输入：
#   /etc/router-backup/backup.conf     非敏感默认值（随镜像分发）
#   /etc/router-backup/secrets.conf    R2 凭据 / 加密口令 / Slack webhook URL
#                                      （**不进仓库**、0600、sysupgrade 保留）
#
# 产出（每次一条记录，两个对象）：
#   daily/immortalwrt-router-<stamp>.tar.gz.enc
#       加密后的 bundle：config.tar.gz（sysupgrade -b）+ manifest.txt（包清单）
#   monthly/immortalwrt-router-<YYYYMM>.tar.gz.enc
#       每月 1 号多存一份，供"上个月还没坏"的回滚点
#
set -u

BASE=/etc/router-backup
CONF=$BASE/backup.conf
SECRETS=$BASE/secrets.conf
LOG=/root/router-backup.log
STATUS=/root/router-backup.status
SENTINEL=/root/router-backup.sha
LOCK=/tmp/router-backup.lock

[ -r "$CONF" ] && . "$CONF"
[ -r "$SECRETS" ] && . "$SECRETS"

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

set_status() { # <result> <detail> <bytes>
	{
		echo "last_run_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
		echo "result=$1"
		echo "detail=$2"
		echo "bytes=${3:-0}"
		echo "log=$LOG"
	} >"$STATUS"
}

# 告警：发到 Slack incoming webhook（ADR-0010）。POST {"text": …} 到 webhook URL，
# 正文是纯 mrkdwn 文本。URL 就是全部凭据（没有账号 / topic / ACL 之分），所以它
# 只住在 secrets.conf 里；一个 sender 一个 URL，这边这一个只代表 router-backup。
#
# 为什么是 curl -f + 显式状态码：没有 -f，404（URL 被吊销）/ 403 对 curl 是「传输
# 成功」，日志会写「已送达」而告警其实没出去 —— 这条通道只在失败时用，错一次可能
# 很久都没人发现。-f 失败时 curl 丢弃响应体、仍输出 -w 的状态码，所以日志里有码没 body。
# --retry 只吃瞬时错误（超时 / 429 / 5xx / 连接层），对 4xx 不重试：URL 坏了重试没用。
# 发送失败只记日志，绝不改变备份本身的退出码（die() 调用它后 exit 1，退出码来自 die）。
# NOTIFY_RESULT 给 test-alert 用：ok / 未配置 / 失败原因 —— 人手验证通道时，命令的
# 最后一句话必须说实话。
NOTIFY_RESULT=''

# 把任意文本变成 JSON 字符串的字面内容（不含两端引号）。路由器上没有 jq，
# jsonfilter 只会解析不会生成，所以转义是手写的：
#   1. 换行 / 回车 / tab → 「 · 」（JSON 字符串里这三样裸着是非法的，Slack 会回 invalid_payload）
#   2. 先按字节截断，再转义（反过来会把 \\" 切成两半）
#   3. 控制字符全删（tr 的八进制区间在 busybox 里可靠，且不碰 ≥0x80 的字节）
#
# 截断不靠 sed 的 $ 锚点也不靠 cut -c / awk 的 substr：实测 busybox 上前两者对无尾换行的
# 末行不触发、后两者按字符而非字节计数。head -c N 是按字节的、准的；尾部不完整的 UTF-8
# 序列按前导字节声明的长度剥掉（hexdump 读最后 4 字节，逐字节回溯到前导字节）。
NOTIFY_MAX_BYTES=4000 # Slack 单条 text 上限 40000 字符，这边留足余量（现实中正文只有一两百字节）

json_escape() { # stdin → JSON 字面内容
	# 相邻的 \r \t \n 合成一个分隔符（rclone 的多行报错常带缩进 tab）：tr -s 压重。
	# 不在正则里写 \036* —— busybox sed 对内嵌字面字符 + * 的空匹配处理与本机 GNU sed 不同（实测）。
	tr '\n\r\t' '\036\036\036' |
		tr -s '\036' |
		sed -e "s/$(printf '\036')/ · /g" -e 's/\\/\\\\/g' -e 's/"/\\"/g' |
		tr -d '\000-\010\013\014\016-\037'
}

truncate_utf8() { # <max_bytes>; stdin → 前最多 N 字节，不切在多字节字符中间
	s=$(head -c "$1")
	[ -n "$s" ] || { printf '%s' "$s"; return; }
	# 末尾至多 4 字节的十六进制，一行一个，最新在最后
	hex=$(printf '%s' "$s" | tail -c 4 | hexdump -ve '1/1 "%02x\n"')
	nl=$(printf '%s\n' "$hex" | wc -l)
	# 从末尾回溯（b = 距末尾的字节数）到前导字节，读它声明的长度 need
	lead_from_end=1 need=1 b=1
	while [ "$b" -le "$nl" ]; do
		byte=$(printf '%s\n' "$hex" | sed -n "$((nl - b + 1))p")
		case "$byte" in
			[89ab][0-9a-f]) b=$((b + 1)); continue ;; # 延续字节：继续往前找
			c[2-9a-f] | d[0-9a-f]) need=2 ;;
			e[0-9a-f]) need=3 ;;
			f[0-4]) need=4 ;;
			*) need=1 ;; # 游离的非法字节：当 1 字节处理，不剥
		esac
		lead_from_end=$b
		break
	done
	[ "$b" -gt "$nl" ] && need=1 # 4 个延续字节却没前导：畸形输入，原样保留
	# 最后一个字符实际占 lead_from_end 字节；不足声明长度就是被切断了，整个剥掉
	[ "$lead_from_end" -lt "$need" ] && s=$(printf '%s' "$s" | head -c "-$lead_from_end")
	printf '%s' "$s"
}

notify() { # <text>
	NOTIFY_RESULT='未配置 SLACK_WEBHOOK_URL'
	[ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
	text="$(printf '%s' "$1" | truncate_utf8 "$NOTIFY_MAX_BYTES" | json_escape)"
	if http="$(curl -sS -m 15 --retry 3 --retry-delay 2 -f -o /dev/null -w '%{http_code}' \
		-X POST -H 'Content-Type: application/json' \
		--data-binary "{\"text\":\"$text\"}" "$SLACK_WEBHOOK_URL" 2>/dev/null)"; then
		log "Slack 已送达（HTTP ${http}）"
		NOTIFY_RESULT=ok
	else
		# http 为空 = 连状态码都没拿到（连不上 / 超时 / TLS）
		log "WARN Slack 推送失败（HTTP ${http:-000}）—— 告警本身没送出去"
		NOTIFY_RESULT="推送失败（HTTP ${http:-000}）"
	fi
	return 0
}

die() { # <detail>
	log "ERROR $*"
	set_status failed "$*" 0
	notify "*路由器备份失败* — $(uname -n): $*"
	exit 1
}

require_secrets() {
	miss=''
	[ -n "${R2_BUCKET:-}" ] || miss="$miss R2_BUCKET"
	[ -n "${R2_ENDPOINT:-}" ] || miss="$miss R2_ENDPOINT"
	[ -n "${R2_ACCESS_KEY_ID:-}" ] || miss="$miss R2_ACCESS_KEY_ID"
	[ -n "${R2_SECRET_ACCESS_KEY:-}" ] || miss="$miss R2_SECRET_ACCESS_KEY"
	[ -n "${BACKUP_PASSPHRASE:-}" ] || miss="$miss BACKUP_PASSPHRASE"
	[ -n "${SLACK_WEBHOOK_URL:-}" ] || miss="$miss SLACK_WEBHOOK_URL"
	[ -z "$miss" ] || die "缺少配置项:$miss（见 $BASE/secrets.conf.example）"

	# 凭据走环境变量而不是 rclone.conf：少一个落盘文件，也不会和 LuCI 的
	# rclone 面板抢同一个 [remote]。
	export RCLONE_CONFIG_R2_TYPE=s3
	export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
	export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
	export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
	export RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT"
	export RCLONE_CONFIG_R2_REGION=auto
	# 令牌只对这一个桶有 Object Read & Write：桶级探测（HeadBucket /
	# GetBucketVersioning）必然 403，直接关掉，别当失败。
	export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
}

rclone_r2() {
	rclone "$@" --log-level ERROR --retries 3 --retries-sleep 10s --contimeout 15s --timeout 3m --low-level-retries 10
}

do_run() {
	require_secrets
	mkdir "$LOCK" 2>/dev/null || die "另一份备份还在跑（$LOCK 存在）"

	work=''
	trap 'rm -rf "$work"; rmdir "$LOCK" 2>/dev/null' EXIT INT TERM
	work=$(mktemp -d /tmp/router-backup.XXXXXX) || die "mktemp 失败"

	stamp=$(date -u +%Y%m%dT%H%M%SZ)
	name="immortalwrt-router-$stamp.tar.gz.enc"

	# 1. 配置包：和 LuCI「生成备份」同一个来源，/etc 里 155 个文件约 700KB。
	sysupgrade -b "$work/config.tar.gz" >/dev/null 2>&1 || die "sysupgrade -b 失败"
	cfg_sha=$(sha256sum "$work/config.tar.gz" | awk '{print $1}')

	# 2. 清单：恢复时先看它决定要装哪些包，解密与否都能读（它也在加密包里）。
	{
		echo "# 随机镜像的配置快照清单"
		echo "created_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
		echo "hostname=$(uname -n)"
		echo "kernel=$(uname -srm)"
		echo "config_tar_sha256=$cfg_sha"
		echo
		echo "## /etc/openwrt_release"
		sed -n '/^DISTRIB_/p' /etc/openwrt_release 2>/dev/null
		echo
		echo "## apk feed"
		cat /etc/apk/repositories.d/*.list 2>/dev/null | grep -v '^#'
		echo
		echo "## apk list -I（重装用；升级只带配置不带包）"
		apk list -I 2>/dev/null
	} >"$work/manifest.txt"

	tar -czf "$work/bundle.tar.gz" -C "$work" config.tar.gz manifest.txt ||
		die "打包 bundle 失败"

	# 3. 加密：openssl 是镜像自带的 openssl-util，口令从 stdin 走（不进 ps）。
	printf '%s' "$BACKUP_PASSPHRASE" |
		openssl enc -aes-256-cbc -pbkdf2 -iter 300000 -md sha256 -salt \
			-in "$work/bundle.tar.gz" -out "$work/$name" -pass stdin ||
		die "openssl 加密失败"

	# 4. 配置没变就不上传（每月的 1 号除外：那天要留月归档）。
	if [ "$cfg_sha" = "$(cat "$SENTINEL" 2>/dev/null)" ] && [ "$(date +%d)" != '01' ]; then
		log "SKIP 配置未变（config.tar.gz sha256 $cfg_sha）"
		set_status skipped '配置未变，未上传' 0
		return 0
	fi

	# 5. 上传并**回读校验**：只看 exit code 不够，R2 上少一个字节也算失败。
	local_sha=$(sha256sum "$work/$name" | awk '{print $1}')
	rclone_r2 copyto "$work/$name" "r2:$R2_BUCKET/daily/$name" || die "上传 daily/$name 失败"
	remote_sha=$(rclone_r2 cat "r2:$R2_BUCKET/daily/$name" | sha256sum | awk '{print $1}')
	[ "$remote_sha" = "$local_sha" ] || die "回读校验不一致（本地 $local_sha / 远端 $remote_sha）"

	if [ "$(date +%d)" = '01' ]; then
		mname="immortalwrt-router-$(date -u +%Y%m).tar.gz.enc"
		rclone_r2 copyto "$work/$name" "r2:$R2_BUCKET/monthly/$mname" || die "上传 monthly/$mname 失败"
		log "OK 月归档 monthly/$mname"
	fi

	# 6. 清理：daily 滚动 RETENTION_DAYS 天，monthly 滚动 MONTHLY_KEEP_DAYS 天
	#    （≈6 个月各一份）。清理失败只算警告——备份已经落地了。
	rclone_r2 delete "r2:$R2_BUCKET/daily" --min-age "${RETENTION_DAYS:-14}d" ||
		log "WARN 清理 daily 失败（备份本身已成功）"
	rclone_r2 delete "r2:$R2_BUCKET/monthly" --min-age "${MONTHLY_KEEP_DAYS:-190}d" ||
		log "WARN 清理 monthly 失败（备份本身已成功）"

	printf '%s\n' "$cfg_sha" >"$SENTINEL"
	bytes=$(wc -c <"$work/$name")
	log "OK 上传 daily/$name（$bytes 字节，sha256 $local_sha）"
	set_status ok "daily/$name" "$bytes"
}

do_status() {
	if [ -r "$STATUS" ]; then cat "$STATUS"; else echo 'result=never'; fi
	echo '--- 最近 20 行日志 ---'
	tail -n 20 "$LOG" 2>/dev/null
	# 看状态不该触发告警：缺密钥时安静地跳过远端查询。
	if [ -n "${R2_ACCESS_KEY_ID:-}" ] && [ -n "${R2_SECRET_ACCESS_KEY:-}" ]; then
		require_secrets
		echo '--- 远端最近对象 ---'
		rclone_r2 lsf "r2:$R2_BUCKET/daily" 2>/dev/null | tail -n 5
		rclone_r2 lsf "r2:$R2_BUCKET/monthly" 2>/dev/null | tail -n 6
	else
		echo '--- 远端：没有 secrets.conf，跳过 ---'
	fi
}

case "${1:-run}" in
run | now)
	exec >>"$LOG" 2>&1
	do_run
	# 原地截断（保持 inode）：日志只留最后 500 行，overlay 上不积累。
	tail -n 500 "$LOG" >/tmp/router-backup.log.tmp && cat /tmp/router-backup.log.tmp >"$LOG"
	rm -f /tmp/router-backup.log.tmp
	;;
status) do_status ;;
test-alert)
	notify "*路由器备份测试* — 来自 $(uname -n) 的测试消息（ADR-0010 的通道验证）"
	if [ "$NOTIFY_RESULT" = ok ]; then
		echo "已发送（去 Slack 里看「路由器备份测试」）"
	else
		echo "没发出去：$NOTIFY_RESULT —— 看 $LOG 里的 WARN" >&2
		exit 1
	fi
	;;
*)
	echo "用法: $0 [run|status|test-alert]" >&2
	exit 2
	;;
esac
