#!/bin/sh
# fetch.sh — 统一下载入口，兼容 curl / uclient-fetch / wget
# 用法: iptv_fetch <url> <输出文件|\-> [超时秒数]
#   <输出文件> 写文件；- 则写 stdout。
# 返回 0 表示下载命令成功（是否为空由调用方判断）。
iptv_fetch() {
	_f_url="$1"
	_f_out="$2"
	_f_to="${3:-20}"

	[ -n "$_f_url" ] || return 1
	case "$_f_url" in
		http://*|https://*) ;;
		*) return 1 ;;
	esac

	if command -v curl >/dev/null 2>&1; then
		if [ "$_f_out" = "-" ]; then
			curl -sfL -m "$_f_to" "$_f_url" 2>/dev/null
		else
			curl -sfL -m "$_f_to" -o "$_f_out" "$_f_url" 2>/dev/null
		fi
		return $?
	fi

	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -T "$_f_to" -O "$_f_out" "$_f_url" 2>/dev/null
		return $?
	fi

	if command -v wget >/dev/null 2>&1; then
		if [ "$_f_out" = "-" ]; then
			wget -q -T "$_f_to" -O - "$_f_url" 2>/dev/null
		else
			wget -q -T "$_f_to" -O "$_f_out" "$_f_url" 2>/dev/null
		fi
		return $?
	fi

	return 1
}

# iptv_ver_newer A B：A 比 B 新则返回 0（major.minor.patch 与可选 -rN）
_iptv_ver_nums() {
	_v=$1
	_v=${_v#v}
	_v=${_v#V}
	_base=${_v%%-*}
	_rev=0
	case "$_v" in
		*-r[0-9]*)
			_rev=${_v##*-r}
			_rev=${_rev%%[!0-9]*}
			;;
	esac
	_maj=${_base%%.*}
	_rest=${_base#*.}
	_min=0
	_pat=0
	if [ "$_rest" != "$_base" ]; then
		_min=${_rest%%.*}
		_r2=${_rest#*.}
		if [ "$_r2" != "$_rest" ]; then
			_pat=${_r2%%[!0-9]*}
		fi
		_min=${_min%%[!0-9]*}
	fi
	_maj=${_maj%%[!0-9]*}
	[ -n "$_maj" ] || _maj=0
	[ -n "$_min" ] || _min=0
	[ -n "$_pat" ] || _pat=0
	[ -n "$_rev" ] || _rev=0
	echo "$_maj $_min $_pat $_rev"
}

iptv_ver_newer() {
	_va=$1
	_vb=$2
	set -- $(_iptv_ver_nums "$_va")
	_l1=$1 _l2=$2 _l3=$3 _l4=$4
	set -- $(_iptv_ver_nums "$_vb")
	_c1=$1 _c2=$2 _c3=$3 _c4=$4
	[ "$_l1" -gt "$_c1" ] && return 0
	[ "$_l1" -eq "$_c1" ] || return 1
	[ "$_l2" -gt "$_c2" ] && return 0
	[ "$_l2" -eq "$_c2" ] || return 1
	[ "$_l3" -gt "$_c3" ] && return 0
	[ "$_l3" -eq "$_c3" ] || return 1
	[ "$_l4" -gt "$_c4" ]
}
