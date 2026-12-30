-- iptv_auth.lua — LuCI 控制器
module("luci.controller.iptv_auth", package.seeall)

local function sys_exec(cmd)
    local sys = require "luci.sys"
    return (sys.exec(cmd) or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("\n", "")
end

-- POSIX 单引号：sys.exec 走 ash -c，Lua %q 双引号里 $() 会被展开
local function sh_quote(s)
    return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

local function protect_uci_config()
    os.execute("chmod 600 /etc/config/iptv-auth 2>/dev/null")
end

-- 只读文件尾部若干字节再切行：避免把数 MB 的历史日志整份读进内存。
-- 返回最后 max_lines 行（从中间截断时丢弃首个残行），无文件返回 nil。
local function read_tail_lines(path, max_lines, max_bytes)
    local fs = require "nixio.fs"
    local size = fs.stat(path, "size") or 0
    if size <= 0 then return nil end
    local start = size > max_bytes and (size - max_bytes) or 0
    local f = io.open(path, "rb")
    if not f then return nil end
    if start > 0 then f:seek("set", start) end
    local data = f:read("*a") or ""
    f:close()
    local lines, pos = {}, 1
    while pos <= #data do
        local nl = data:find("\n", pos, true)
        if not nl then
            lines[#lines + 1] = data:sub(pos)
            break
        end
        lines[#lines + 1] = data:sub(pos, nl - 1)
        pos = nl + 1
    end
    if start > 0 and #lines > 0 then table.remove(lines, 1) end
    local from = math.max(1, #lines - max_lines + 1)
    local out = {}
    for i = from, #lines do out[#out + 1] = lines[i] end
    if #out == 0 then return nil end
    return table.concat(out, "\n") .. "\n"
end

-- ===================== 版本工具（get_info 与 OTA 共用） =====================

local function get_current_version()
    -- 兼容 apk（iStoreOS 25.12+）与 opkg（传统 OpenWrt）双包管理器
    local fs = require "nixio.fs"
    local cache = "/tmp/iptv-auth-pkgver"
    local db = "/lib/apk/db/installed"
    if not fs.access(db) then db = "/usr/lib/opkg/status" end
    local c_mtime = fs.stat(cache, "mtime")
    local d_mtime = fs.stat(db, "mtime")
    if c_mtime and d_mtime and c_mtime >= d_mtime then
        local v = fs.readfile(cache)
        if v and v ~= "" then return (v:gsub("%s+", "")) end
    end
    if sys_exec("command -v apk") ~= "" then
        local raw = sys_exec("apk list --installed 2>/dev/null | grep '^iptv-auth-' | head -1")
        local ver = raw:match("^iptv%-auth%-(%S+)%s") or ""
        if ver ~= "" then fs.writefile(cache, ver) end
        return ver
    end
    local raw = sys_exec("opkg list-installed 2>/dev/null | grep '^iptv-auth ' | head -1")
    local ver = raw:match("^iptv%-auth%s+%-%s+(%S+)") or raw:match("%-%s+(%S+)") or ""
    if ver ~= "" then fs.writefile(cache, ver) end
    return ver
end

local function parse_ver(v)
    -- 解析 major.minor.patch 与可选 -rN 修订号（r5/r6/r7/r8 基础版本相同，必须比 rev）
    local major, minor, patch = (v or ""):match("(%d+)%.(%d+)%.(%d+)")
    local rev = tonumber((v or ""):match("%-r(%d+)")) or 0
    return tonumber(major) or 0, tonumber(minor) or 0, tonumber(patch) or 0, rev
end

local function is_newer(latest, current)
    local lmaj, lmin, lpat, lrev = parse_ver(latest)
    local cmaj, cmin, cpat, crev = parse_ver(current)
    if lmaj ~= cmaj then return lmaj > cmaj end
    if lmin ~= cmin then return lmin > cmin end
    if lpat ~= cpat then return lpat > cpat end
    return lrev > crev
end

local function normalize_ota_changelogs(parsed)
    -- version.json 的 changelogs 数组（最近 4 条）；旧文件只有 changelog 时回退为单条
    local list = {}
    if type(parsed) ~= "table" then return list end
    if type(parsed.changelogs) == "table" then
        for _, item in ipairs(parsed.changelogs) do
            if type(item) == "table" then
                list[#list + 1] = {
                    version = item.version or "",
                    date = item.date or "",
                    text = item.text or item.changelog or ""
                }
            end
            if #list >= 4 then break end
        end
    end
    if #list == 0 and parsed.changelog and parsed.changelog ~= "" then
        list[1] = {
            version = parsed.version or "",
            date = parsed.date or "",
            text = parsed.changelog
        }
    end
    return list
end

-- r20 精确恢复：按设备架构取 version.json 键名（DISTRIB_ARCH 优先，uname 兜底）
local function ota_arch_key()
    local fs = require "nixio.fs"
    local raw = fs.readfile("/etc/openwrt_release") or ""
    local arch = raw:match("DISTRIB_ARCH%s*=%s*'([^']*)'") or ""
    if arch == "" then
        local uname = sys_exec("uname -m 2>/dev/null")
        arch = (uname:gsub("%s+", ""))
    end
    if arch == "x86_64" or arch == "amd64" then return "x86_64" end
    if arch:match("^aarch64") or arch == "arm64" or arch == "armv8" then return "aarch64" end
    if arch:match("^arm") or arch:match("^armv7") or arch:match("arm_cortex") then return "armv7" end
    if arch:match("^mipsel") then return "mipsel_24kc" end
    return ""
end

-- 按设备架构取 version.json 里的下载地址。未知架构返回 nil：绝不回落到
-- parsed.url（那是 x86_64 包，装到别的架构上必然跑不起来）。
local function ota_pick_url(parsed, prefix)
    local key = ota_arch_key()
    if key == "" then return nil end
    return parsed[prefix .. key]
end

local function load_packaged_changelogs()
    local fs = require "nixio.fs"
    local json = require "luci.jsonc"
    local raw = fs.readfile("/usr/share/iptv-auth/changelogs.json")
    if not raw or #raw == 0 then return {} end
    local parsed = json.parse(raw)
    return normalize_ota_changelogs(parsed)
end

local function iptv_instances_running()
    local out = { auth = false, rtp2 = false }
    local fh = io.popen('ubus call service list \'{"name":"iptv-auth"}\' 2>/dev/null')
    if not fh then return out end
    local raw = fh:read("*a")
    fh:close()
    if not raw or raw == "" then return out end
    local ok, json = pcall(require, "luci.jsonc")
    if not ok then return out end
    local parsed = json.parse(raw)
    local inst = parsed and parsed["iptv-auth"] and parsed["iptv-auth"].instances
    if type(inst) ~= "table" then return out end
    out.auth = inst["iptv-auth"] and inst["iptv-auth"].running == true
    out.rtp2 = inst["rtp2httpd"] and inst["rtp2httpd"].running == true
    return out
end

function index()
    if not require("nixio.fs").access("/usr/bin/iptv-auth.py") then
        return
    end
    local e = entry({"admin", "services", "iptv_auth"}, firstchild(), _("IPTV 代理"), 25)
    e.dependent = false
    entry({"admin", "services", "iptv_auth", "status"}, template("iptv_auth/status"), _("运行状态与日志"), 10)
    entry({"admin", "services", "iptv_auth", "config"}, template("iptv_auth/config"), _("鉴权与代理配置"), 30)
    entry({"admin", "services", "iptv_auth", "log"}, call("get_log")).leaf = true
    entry({"admin", "services", "iptv_auth", "info"}, call("get_info")).leaf = true
    entry({"admin", "services", "iptv_auth", "history_list"}, call("get_history_list")).leaf = true
    entry({"admin", "services", "iptv_auth", "history_log"}, call("get_history_log")).leaf = true
    entry({"admin", "services", "iptv_auth", "restart_services"}, call("restart_services")).leaf = true
    entry({"admin", "services", "iptv_auth", "service_switch"}, call("service_switch")).leaf = true
    entry({"admin", "services", "iptv_auth", "clear_log"}, call("clear_log")).leaf = true
    entry({"admin", "services", "iptv_auth", "clear_history"}, call("clear_history")).leaf = true
    entry({"admin", "services", "iptv_auth", "run_now"}, call("run_now")).leaf = true
    entry({"admin", "services", "iptv_auth", "scan_extra_now"}, call("scan_extra_now")).leaf = true
    entry({"admin", "services", "iptv_auth", "probe_live"}, call("probe_live")).leaf = true
    entry({"admin", "services", "iptv_auth", "get_config"}, call("get_config")).leaf = true
    entry({"admin", "services", "iptv_auth", "save_config"}, call("save_config")).leaf = true
    entry({"admin", "services", "iptv_auth", "interfaces"}, call("get_interfaces")).leaf = true
    entry({"admin", "services", "iptv_auth", "get_sniffer"}, call("get_sniffer")).leaf = true
    entry({"admin", "services", "iptv_auth", "set_sniffer"}, call("set_sniffer")).leaf = true
    entry({"admin", "services", "iptv_auth", "clients"}, call("get_clients")).leaf = true
    entry({"admin", "services", "iptv_auth", "rtp2httpd_check"}, call("get_rtp2httpd_versions")).leaf = true
    entry({"admin", "services", "iptv_auth", "rtp2httpd_update"}, call("do_rtp2httpd_update")).leaf = true
    entry({"admin", "services", "iptv_auth", "rtp2httpd_update_status"}, call("get_rtp2httpd_update_status")).leaf = true
    entry({"admin", "services", "iptv_auth", "ota_check"}, call("check_ota_update")).leaf = true
    entry({"admin", "services", "iptv_auth", "ota_do"}, call("do_ota_update")).leaf = true
    entry({"admin", "services", "iptv_auth", "ota_status"}, call("get_ota_status")).leaf = true
    entry({"admin", "services", "iptv_auth", "ota_auto_check"}, call("run_ota_auto_check")).leaf = true
end

function get_log()
    local http = require "luci.http"
    local fs = require "nixio.fs"
    http.prepare_content("text/plain; charset=utf-8")
    local log_file = "/var/log/iptv-auth/iptv-auth.log"
    if fs.access(log_file) then
        local content = fs.readfile(log_file)
        if content then
            -- 活跃日志由 iptv-auth.py 维护为最近 500 条，直接全量返回
            http.write(content)
            return
        end
    end
    http.write("暂无日志")
end

function run_now()
    -- 手动立即执行：写标志文件，iptv-auth.py 主循环 5 秒内检测并执行
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local ok = sys.call("touch /tmp/iptv-auth-runnow")
    http.write(json.stringify({ok = (ok == 0), message = "已触发执行，将在 5 秒内开始（EPG 抓取需数分钟）"}))
end

function probe_live()
    -- 抽检一路：走本机 rtp2httpd 读前几 KB，不重启服务
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local name = http.formvalue("name") or ""
    local cmd
    if name ~= "" then
        cmd = "python3 /usr/bin/iptv-auth.py --probe-live " .. sh_quote(name)
    else
        cmd = "python3 /usr/bin/iptv-auth.py --probe-live"
    end
    local out = sys.exec(cmd) or ""
    out = out:gsub("^%s+", ""):gsub("%s+$", "")
    if out == "" then
        local json = require "luci.jsonc"
        http.write(json.stringify({ok = false, error = "抽检无输出"}))
        return
    end
    http.write(out)
end

-- 数据盘根目录：读 iptv-auth 启动时写入的 /var/run/iptv-auth-dataroot
-- （自动识别真实数据盘；老版本无此文件时回退 /mnt/data）
local function iptv_data_root()
    local fsx = require "nixio.fs"
    local p = fsx.readfile("/var/run/iptv-auth-dataroot")
    if p then
        p = p:gsub("%s+$", "")
        if p:match("^/[A-Za-z0-9%._/-]+$") then
            return p
        end
    end
    return "/mnt/data"
end

function scan_extra_now()
    -- 手动立即全量扫描补充频道：写标志，主循环 5 秒内拉起 iptv-auth-scan.py
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local ok = sys.call("touch /tmp/iptv-auth-scan-now")
    http.write(json.stringify({
        ok = (ok == 0),
        message = "已触发全量扫描，约 5 秒内开始。日志：" .. iptv_data_root() .. "/iptv-auth/phoenix-scan/scan.log"
    }))
end

function clear_log()
    -- 清除实时日志（活跃日志文件）
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local ok = sys.call(": > /var/log/iptv-auth/iptv-auth.log 2>/dev/null")
    http.write(json.stringify({ok = (ok == 0), message = "实时日志已清除"}))
end

function clear_history()
    -- 清除指定日期历史日志
    local http = require "luci.http"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local date = http.formvalue("date") or ""
    if not date:match("^%d%d%d%d%-%d%d%-%d%d$") then
        http.write(json.stringify({ok = false, message = "日期非法"}))
        return
    end
    local f = iptv_data_root() .. "/iptv-auth/logs/history-" .. date .. ".log"
    require("nixio.fs").unlink(f)
    http.write(json.stringify({ok = true, message = ("已清除 %s 的历史日志"):format(date)}))
end

function restart_services()
    -- 重启全部 IPTV 服务（iptv-auth 鉴权 + rtp2httpd 直播代理）
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local ok = sys.call("/etc/init.d/iptv-auth restart >/dev/null 2>&1")
    http.write(json.stringify({ok = (ok == 0), message = (ok == 0) and "所有服务已重启" or "重启失败"}))
end

function service_switch()
    -- 服务总开关：on 开启（写 UCI + 启动服务），off 关闭（写 UCI + 停止服务）
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local op = http.formvalue("op") or ""
    if op == "on" then
        sys.call("uci set iptv-auth.main.enabled='1'")
        sys.call("uci commit iptv-auth")
        protect_uci_config()
        local ok = sys.call("/etc/init.d/iptv-auth start >/dev/null 2>&1")
        http.write(json.stringify({ok = (ok == 0), enabled = true, message = "服务已开启"}))
    elseif op == "off" then
        sys.call("uci set iptv-auth.main.enabled='0'")
        sys.call("uci commit iptv-auth")
        protect_uci_config()
        sys.call("/etc/init.d/iptv-auth stop >/dev/null 2>&1")
        http.write(json.stringify({ok = true, enabled = false, message = "服务已关闭"}))
    else
        http.write(json.stringify({ok = false, message = "参数非法"}))
    end
end

function get_history_list()
    -- 列出历史日志日期（<数据盘>/iptv-auth/logs/history-YYYY-MM-DD.log）
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local root = iptv_data_root():gsub("([^%w%._/-])", "\\%1")
    local out = sys.exec("ls -1 " .. root .. "/iptv-auth/logs/history-*.log 2>/dev/null | sed 's/.*history-//; s/\\.log$//'") or ""
    local dates = {}
    for d in out:gmatch("[%d%-]+") do
        table.insert(dates, d)
    end
    -- 倒序（最新在前）
    for i = 1, math.floor(#dates / 2) do
        dates[i], dates[#dates - i + 1] = dates[#dates - i + 1], dates[i]
    end
    http.write(json.stringify(dates))
end

function get_history_log()
    local http = require "luci.http"
    local fs = require "nixio.fs"
    http.prepare_content("text/plain; charset=utf-8")
    local date = http.formvalue("date") or ""
    -- 严格格式校验：仅允许 YYYY-MM-DD
    if not date:match("^%d%d%d%d%-%d%d%-%d%d$") then
        http.write("日期格式非法")
        return
    end
    local f = iptv_data_root() .. "/iptv-auth/logs/history-" .. date .. ".log"
    if fs.access(f) then
        local lines = read_tail_lines(f, 1000, 512 * 1024)
        if lines then
            http.write(lines)
            return
        end
    end
    http.write("该日期无历史日志")
end

function get_info()
    local http = require "luci.http"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")

    -- 读取状态文件
    local status_file = "/var/log/iptv-auth/status.json"
    local info = {last_run = "", next_run = "", channels = 0, auth_ok = false}
    if fs.access(status_file) then
        local content = fs.readfile(status_file)
        if content then
            local json = require "luci.jsonc"
            local parsed = json.parse(content)
            if parsed then
                info = parsed
            end
        end
    end

    -- 服务状态：以 procd 为唯一事实来源（pgrep -x/-f 在 busybox 上不可靠，
    -- -f 会自匹配 shell 包装进程）
    local running = iptv_instances_running()
    info.iptv_auth_running = running.auth
    info.rtp2httpd_running = running.rtp2

    -- 总开关状态
    local enabled = require("luci.sys").exec("uci -q get iptv-auth.main.enabled 2>/dev/null") or ""
    info.enabled = (enabled:match("^%s*0%s*$") == nil)

    -- 插件版本（OpenWrt 25.12 用 apk，24.10 及以下回退 opkg）
    info.version = get_current_version()
    if info.version == "" then info.version = "unknown" end

    -- OTA 更新检测（cron 每 12h 由 iptv-auth-ota-check.sh 抓取缓存，此处读缓存判断，
    -- 判断逻辑复用 is_newer，与手动「检查更新」保持单一逻辑源）
    local json = require "luci.jsonc"
    local ota = { available = false, has_update = false, latest = "", current = info.version,
                  date = "", changelog = "", changelogs = {}, url = "", ipk_url = "", last_check = "" }
    local ota_cache = "/tmp/iptv-auth-ota-version.json"
    if fs.access(ota_cache) then
        local c = fs.readfile(ota_cache)
        if c and #c > 0 then
            local parsed = json.parse(c)
            if parsed and parsed.version then
                ota.available = true
                ota.latest = parsed.version
                ota.date = parsed.date or ""
                ota.changelog = parsed.changelog or ""
                ota.changelogs = normalize_ota_changelogs(parsed)
                ota.url = ota_pick_url(parsed, "url_") or ""
                ota.ipk_url = ota_pick_url(parsed, "ipk_url_") or ""
                ota.has_update = (ota.url ~= "" or ota.ipk_url ~= "")
                    and is_newer(parsed.version, info.version or "")
            end
        end
    end
    if #(ota.changelogs or {}) == 0 then
        ota.changelogs = load_packaged_changelogs()
    end
    ota.last_check = sys_exec("uci -q get iptv-auth.main.ota_last_check 2>/dev/null")
    info.ota = ota

    http.write(json.stringify(info))
end

-- ===================== rtp2httpd 在线更新 =====================
local UPDATE_STATUS_FILE = "/tmp/rtp2httpd-update.json"

function get_rtp2httpd_versions()
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"

    -- 当前版本：从二进制 --help 横幅解析（手动换二进制后也能如实显示）
    local current = sys.exec("/usr/bin/rtp2httpd --help 2>&1 | grep -oE '[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.]+)?' | head -1") or ""
    current = current:gsub("%s+", "")

    local api = "https://gitee.com/bcyyt/my-openwrt/raw/main/packages/rtp2httpd/version.json"

    local latest = ""
    local err = ""
    local out = sys.exec("curl -sL -m 15 " .. sh_quote(api) .. " 2>/dev/null") or ""
    if out ~= "" then
        latest = out:match('"version"%s*:%s*"([^"]+)"') or ""
    end
    if latest == "" then
        err = "无法访问本仓库 version.json（Gitee 公开仓）"
    end

    local official = ""
    local official_api = "https://api.github.com/repos/stackia/rtp2httpd/releases/latest"
    local off_out = sys.exec("curl -sL -m 15 " .. sh_quote(official_api) .. " 2>/dev/null") or ""
    if off_out ~= "" then
        official = off_out:match('"tag_name"%s*:%s*"v?([^"]+)"') or ""
        official = official:gsub("^v", "")
    end
    http.write(json.stringify({current = current, latest = latest, official = official, error = err}))
end

function do_rtp2httpd_update()
    local http = require "luci.http"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"

    local ver = http.formvalue("version") or "latest"
    -- 严格消毒：只允许 latest 或 数字开头的版本串（允许 3.17.2-r1 这类修订号）
    if ver ~= "latest" and (#ver > 32 or not ver:match("^[%w][%w%.%-]*$")) then
        http.write(json.stringify({started = false, error = "版本号格式非法"}))
        return
    end
    -- 并发保护：状态为 running 且未过期（10分钟）则拒绝
    if fs.access(UPDATE_STATUS_FILE) then
        local c = fs.readfile(UPDATE_STATUS_FILE)
        if c and c:find('"state":"running"', 1, true) then
            local mtime = fs.stat(UPDATE_STATUS_FILE, "mtime")
            if mtime and (os.time() - mtime <= 600) then
                http.write(json.stringify({started = false, error = "已有更新任务在进行中"}))
                return
            end
        end
    end
    -- 不预写占位状态：脚本启动后立即接管（避免与脚本自身的并发检查互踩）
    -- r13：setsid 启动，防会话结束连带杀死更新进程
    require("luci.sys").call(string.format(
        "setsid /usr/bin/rtp2httpd-update.sh %s >/tmp/rtp2httpd-update.log 2>&1 &", sh_quote(ver)))
    http.write(json.stringify({started = true}))
end

function get_rtp2httpd_update_status()
    local http = require "luci.http"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local info = {state = "idle", message = "", version = ""}
    if fs.access(UPDATE_STATUS_FILE) then
        local c = fs.readfile(UPDATE_STATUS_FILE)
        if c then
            local parsed = json.parse(c)
            if parsed then info = parsed end
        end
        -- 陈旧 running 检测：状态文件超过 10 分钟未变化则视为失败（脚本被杀等异常）
        if info.state == "running" then
            local mtime = fs.stat(UPDATE_STATUS_FILE, "mtime")
            if mtime and (os.time() - mtime > 600) then
                info.state = "failed"
                info.message = "更新任务超时未完成（状态10分钟无变化），请重试；详情见 /tmp/rtp2httpd-update.log"
            end
        end
    end
    http.write(json.stringify(info))
end

-- ===================== 配置读写（自定义模板用） =====================
local CONFIG_KEYS = {
    "iptv_server", "epg_entry", "userid", "authenticator", "stbip", "lasttermno",
    "password", "stbmac", "stbua",
    "eds",
    "usergroupnmb", "epggroupnmb", "usertoken", "stbid",
    "live_port", "replay_port", "web_port", "r2h_token", "upstream_interface",
    "rtp2h_workers", "rtp2h_maxclients", "rtp2h_rcvbuf", "rtp2h_bufpool",
    "rtp2h_verbose",
    "catchup_seamless", "catchup_seek_window",
    "rtp2h_if_multicast", "rtp2h_if_fcc", "rtp2h_if_rtsp", "rtp2h_if_http",
    "filter_pip", "filter_keywords", "filter_keep", "extra_channels", "interval", "epg_enabled",
    "phoenix_scan_interval_days",
    "ota_url",
    "wan_domain",
    "replay_m3u_enabled",
    "logo_rewrite"
}

function get_config()
    local http = require "luci.http"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local result = {}
    local ok, cursor = pcall(function() return require("luci.model.uci").cursor() end)
    if ok and cursor then
        -- 单次读取整份配置，替代每个字段一次 uci 子进程（35 次 fork → 0 次）
        cursor:foreach("iptv-auth", "iptv-auth", function(s)
            if s[".name"] ~= "main" then return end
            for _, key in ipairs(CONFIG_KEYS) do
                local v = s[key]
                if type(v) == "table" then v = table.concat(v, " ") end
                if type(v) == "boolean" then v = v and "1" or "0" end
                result[key] = tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("\n", "")
            end
        end)
    else
        local sys = require "luci.sys"
        for _, key in ipairs(CONFIG_KEYS) do
            local val = sys.exec(string.format("uci -q get iptv-auth.main.%s 2>/dev/null", key)) or ""
            result[key] = val:gsub("^%s+", ""):gsub("%s+$", ""):gsub("\n", "")
        end
    end
    for _, key in ipairs(CONFIG_KEYS) do
        if result[key] == nil then result[key] = "" end
    end
    http.write(json.stringify(result))
end

-- 保存配置时的数值范围校验：与配置页前端保持一致，
-- 防止绕过前端直接 POST 写入非法值导致服务起不来。
local NUMERIC_RULES = {
    live_port             = { 1, 65535, "直播端口", "1-65535" },
    replay_port           = { 1, 65535, "回看端口", "1-65535" },
    web_port             = { 1, 65535, "内容端口", "1-65535" },
    rtp2h_workers         = { 1, 16, "工作线程数", "1-16" },
    rtp2h_maxclients      = { 1, 256, "最大客户端数", "1-256" },
    rtp2h_verbose         = { 0, 4, "日志级别", "0-4" },
    interval              = { 1, 24, "执行间隔（小时）", "1-24" },
    phoenix_scan_interval_days = { 1, 90, "全量扫描间隔（天）", "1-90" },
    catchup_seek_window   = { 60, 86400, "回看 Range Seek 窗口", "60-86400" },
    rtp2h_rcvbuf          = { 65536, 268435456, "接收缓冲", "65536-268435456" },
    rtp2h_bufpool         = { 1024, 1048576, "缓冲池", "1024-1048576" },
}

-- 需要重启服务才生效的键（init.d 启动时从 UCI 读取）
local RESTART_KEYS = {
    live_port = true, replay_port = true, upstream_interface = true,
    web_port = true,
    rtp2h_workers = true, rtp2h_maxclients = true, rtp2h_rcvbuf = true,
    rtp2h_bufpool = true, rtp2h_verbose = true, r2h_token = true,
    rtp2h_if_multicast = true, rtp2h_if_fcc = true,
    rtp2h_if_rtsp = true, rtp2h_if_http = true,
    logo_rewrite = true,
}

-- 需要重新生成播放列表的键（iptv-auth.py 每次执行时读取）
local PLAYLIST_KEYS = {
    iptv_server = true, epg_entry = true, userid = true, authenticator = true, stbip = true,
    password = true, stbmac = true, stbua = true,
    eds = true,
    lasttermno = true, usergroupnmb = true, epggroupnmb = true,
    usertoken = true, stbid = true,
    catchup_seamless = true, catchup_seek_window = true,
    filter_pip = true, filter_keywords = true, filter_keep = true, extra_channels = true,
    epg_enabled = true, wan_domain = true, replay_m3u_enabled = true,
}

-- 只需让 iptv-auth.py 重新载入配置的键（调度类，不触发任务）
local RELOAD_KEYS = {
    interval = true, phoenix_scan_interval_days = true,
}

function save_config()
    local http = require "luci.http"
    local sys = require "luci.sys"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    -- 只更新表单里实际提交的字段：缺失字段保持原值。此前缺失即写空串，
    -- 任何只带部分字段的请求都会把账号等配置清空。
    local pending, need_restart, need_regen, need_reload = {}, false, false, false
    for _, key in ipairs(CONFIG_KEYS) do
        local val = http.formvalue(key)
        if val ~= nil then
            local rule = NUMERIC_RULES[key]
            if rule and val ~= "" then
                local n = tonumber(val)
                if not n or n ~= math.floor(n) or n < rule[1] or n > rule[2] then
                    http.write(json.stringify({ok = false,
                        error = ("%s必须在 %s 之间"):format(rule[3], rule[4])}))
                    return
                end
                val = tostring(math.floor(n))
            end
            if key == "epg_entry" and val ~= "" and not val:match("^https?://") then
                http.write(json.stringify({ok = false,
                    error = "EPG 入口必须是 http:// 或 https:// 地址"}))
                return
            end
            if key == "iptv_server" and val ~= "" and not val:match("^https?://") then
                http.write(json.stringify({ok = false,
                    error = "IPTV 鉴权服务器必须是 http:// 或 https:// 地址"}))
                return
            end
            if key == "eds" and val ~= "" and not val:match("^https?://") then
                http.write(json.stringify({ok = false,
                    error = "EDS 必须是 http:// 或 https:// 地址"}))
                return
            end
            if key == "stbmac" and val ~= "" then
                local hex = val:gsub("[^0-9a-fA-F]", ""):upper()
                if #hex ~= 12 then
                    http.write(json.stringify({ok = false,
                        error = "盒子 MAC 格式不正确（12 位十六进制）"}))
                    return
                end
                val = hex:sub(1,2) .. ":" .. hex:sub(3,4) .. ":" .. hex:sub(5,6) .. ":"
                    .. hex:sub(7,8) .. ":" .. hex:sub(9,10) .. ":" .. hex:sub(11,12)
            end
            if key == "stbua" and val ~= "" then
                val = val:gsub("[%c]", " "):gsub(" +", " "):gsub("^%s+", ""):gsub("%s+$", "")
                if #val > 256 then val = val:sub(1, 256) end
            end
            pending[#pending + 1] = { key = key, val = val }
            if RESTART_KEYS[key] then need_restart = true end
            if PLAYLIST_KEYS[key] then need_regen = true end
            if RELOAD_KEYS[key] then need_reload = true end
        end
    end
    if #pending == 0 then
        http.write(json.stringify({ok = false, error = "没有可保存的字段"}))
        return
    end
    -- 提交前留一份上一版配置，误操作时可人工回滚
    fs.copy("/etc/config/iptv-auth", "/etc/iptv-auth-config.bak")
    -- 单次 commit：逐条写入内存后统一提交（原来每条一个 uci 子进程）
    local ok, cursor = pcall(function() return require("luci.model.uci").cursor() end)
    if ok and cursor then
        for _, item in ipairs(pending) do
            cursor:set("iptv-auth", "main", item.key, item.val)
        end
        cursor:commit("iptv-auth")
    else
        for _, item in ipairs(pending) do
            sys.exec("uci set iptv-auth.main." .. item.key .. "=" .. sh_quote(item.val))
        end
        sys.call("uci commit iptv-auth")
    end
    protect_uci_config()
    -- 只有真正影响进程启动参数的改动才重启，其余只让常驻进程重载，
    -- 避免改一个镜像前缀就打断正在播放的直播/回看
    if need_restart then
        sys.call("/etc/init.d/iptv-auth restart >/dev/null 2>&1")
        http.write(json.stringify({ok = true, message = "配置已保存，服务已重启"}))
    elseif need_regen then
        sys.call("touch /tmp/iptv-auth-regen")
        http.write(json.stringify({ok = true, message = "配置已保存，正在重新生成播放列表（约 5 秒内开始）"}))
    elseif need_reload then
        sys.call("touch /tmp/iptv-auth-reload")
        http.write(json.stringify({ok = true, message = "配置已保存，立即生效"}))
    else
        http.write(json.stringify({ok = true, message = "配置已保存，立即生效"}))
    end
end

-- ===================== 连接的客户端（IP + 设备标识） =====================
-- 常见厂商 OUI 前缀（小写），覆盖 IPTV 播放场景常见设备；识别不到显示 MAC
local OUI_VENDORS = {
    ["dc:4f:22"] = "小米", ["84:f3:eb"] = "小米", ["64:09:80"] = "小米",
    ["f8:2f:b2"] = "小米", ["34:ce:00"] = "小米", ["68:db:87"] = "小米",
    ["0c:1d:af"] = "小米", ["50:ec:50"] = "小米", ["8c:be:be"] = "小米",
    ["00:1b:63"] = "苹果", ["ac:de:48"] = "苹果", ["f0:18:98"] = "苹果",
    ["98:10:e8"] = "苹果", ["a4:83:e7"] = "苹果", ["d8:96:95"] = "苹果",
    ["14:99:e2"] = "苹果", ["dc:2b:61"] = "苹果", ["f4:06:69"] = "苹果",
    ["3c:07:54"] = "苹果", ["88:66:a5"] = "苹果", ["b0:48:1a"] = "苹果",
    ["18:c5:8a"] = "华为", ["34:6b:d3"] = "华为", ["58:2f:40"] = "华为",
    ["c4:0b:cb"] = "华为", ["00:9a:cd"] = "华为", ["10:1b:54"] = "华为",
    ["88:28:b3"] = "华为", ["28:6e:d4"] = "华为", ["04:33:89"] = "华为",
    ["50:01:bb"] = "三星", ["8c:77:12"] = "三星", ["14:7d:c5"] = "三星",
    ["4c:bc:a5"] = "三星", ["78:47:1d"] = "三星", ["b4:79:a7"] = "三星",
    ["e4:12:1d"] = "三星", ["f0:25:b7"] = "三星", ["30:fc:68"] = "三星",
    ["a4:50:46"] = "OPPO", ["3c:bd:d8"] = "OPPO", ["7c:1c:4e"] = "一加",
    ["8c:1d:96"] = "vivo", ["88:53:2d"] = "vivo", ["20:82:c0"] = "vivo",
    ["94:db:c9"] = "vivo", ["34:ce:fa"] = "荣耀", ["50:8f:4c"] = "荣耀",
    ["28:3c:e4"] = "荣耀", ["50:2b:73"] = "TP-Link", ["d8:07:b6"] = "TP-Link",
    ["a4:2b:b0"] = "TP-Link", ["00:e0:4c"] = "Realtek", ["52:54:00"] = "QEMU/KVM",
    ["00:25:9c"] = "海康威视", ["c0:56:e3"] = "海康威视", ["20:76:93"] = "天猫精灵",
}

function get_clients()
    -- 当前连接的客户端（IP + 设备标识）：
    -- 优先读 iptv-auth.py 的 watchers.json（mtime≤20s）；过期才 netstat/logread/M3U。
    -- 内容端口（web_port 可改，默认 2000：台标/EPG/回看列表）始终从 /proc/net/tcp 统计。
    local http = require "luci.http"
    local sys = require "luci.sys"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"

    local conns, order = {}, {}
    local function ensure(rip)
        local c = conns[rip]
        if not c then
            c = { count = 0, tset = {}, chset = {}, chlist = {} }
            conns[rip] = c
            order[#order + 1] = rip
        end
        return c
    end
    local function add_channel(c, name)
        if not name or name == "" or c.chset[name] then return end
        c.chset[name] = true
        c.chlist[#c.chlist + 1] = name
    end
    local function ingest_watch_map(map, counts, typ)
        if type(map) ~= "table" then return end
        for ip, ch in pairs(map) do
            if type(ip) == "string" and ip ~= "" then
                local c = ensure(ip)
                c.tset[typ] = true
                if type(ch) == "string" and ch ~= "" then
                    for name in ch:gmatch("[^、]+") do
                        add_channel(c, name)
                    end
                end
                local n = tonumber(counts and counts[ip]) or 1
                if n < 1 then n = 1 end
                c.count = c.count + n
            end
        end
    end
    local used_watchers = false
    do
        local wpath = "/var/log/iptv-auth/watchers.json"
        local mtime = fs.stat(wpath, "mtime")
        if mtime and (os.time() - mtime) <= 20 then
            local parsed = json.parse(fs.readfile(wpath) or "")
            if type(parsed) == "table" then
                ingest_watch_map(parsed.live, parsed.live_conns, "直播")
                ingest_watch_map(parsed.replay, parsed.replay_conns, "回看")
                -- r14：内容端口（web_port，LuCI 可改）转十六进制匹配 /proc/net/tcp
                local wp = (sys.exec("uci -q get iptv-auth.main.web_port 2>/dev/null") or ""):gsub("%s", "")
                local wpn = tonumber(wp)
                if not wpn or wpn < 1 or wpn > 65535 then wpn = 2000 end
                local want = string.format("%04X", wpn)
                local f = io.open("/proc/net/tcp")
                if f then
                    f:read("*l")
                    for line in f:lines() do
                        local lp, rh, _, st = line:match("^%s*%d+:%s+%x+:(%x+)%s+(%x+):(%x+)%s+(%x+)")
                        if st == "01" and lp and lp:upper() == want and rh and #rh == 8 then
                            local a = tonumber(rh:sub(7, 8), 16)
                            local b = tonumber(rh:sub(5, 6), 16)
                            local c = tonumber(rh:sub(3, 4), 16)
                            local d = tonumber(rh:sub(1, 2), 16)
                            if a then
                                local ip = string.format("%d.%d.%d.%d", a, b, c, d)
                                if ip ~= "127.0.0.1" and ip ~= "0.0.0.0" then
                                    local cl = ensure(ip)
                                    cl.count = cl.count + 1
                                    cl.tset["网页"] = true
                                end
                            end
                        end
                    end
                    f:close()
                end
                used_watchers = true
            end
        end
    end
    local by_chid = {}
    if not used_watchers then
    local live_port = (sys.exec("uci -q get iptv-auth.main.live_port 2>/dev/null") or "23234"):gsub("%s", "")
    local web_port = (sys.exec("uci -q get iptv-auth.main.web_port 2>/dev/null") or "2000"):gsub("%s", "")
    if web_port == "" or not web_port:match("^%d+$") then web_port = "2000" end
    local lan_ip = (sys.exec("uci -q get network.lan.ipaddr 2>/dev/null") or ""):gsub("%s", "")
    local port_label = { ["554"] = "回看", [web_port] = "IPTV静态" }
    local self_ips = { ["127.0.0.1"] = true, ["::1"] = true }
    if lan_ip ~= "" then self_ips[lan_ip] = true end
    local addr_out = sys.exec("ip -o addr show 2>/dev/null") or ""
    for ip in addr_out:gmatch("inet6?%s+([^/%s]+)") do
        self_ips[ip] = true
    end
    local function host_port(addr)
        local port = addr:match(":(%d+)$")
        if not port then return nil, nil end
        local host = addr:sub(1, #addr - #port - 1)
        host = host:gsub("^%[(.*)%]$", "%1")
        local mapped = host:match("^::ffff:(%d+%.%d+%.%d+%.%d+)$")
        if mapped then host = mapped end
        return host, port
    end

    local by_mcast = {}
    local m3u = fs.readfile("/etc/iptv-auth/Lan.m3u") or ""
    local cur_name = ""
    for line in m3u:gmatch("[^\r\n]+") do
        local n = line:match('tvg%-name="([^"]+)"')
        if n and n ~= "" then cur_name = n end
        local chid = line:match("/PLTV/(ch[%w%-_]+)%.smil")
        if chid and cur_name ~= "" then by_chid[chid] = cur_name end
        -- 内网列表走 http://路由器:23234/rtp/<组播>，也兼容旧的 rtp:// 直连写法
        local mcast = line:match("rtp://([%d%.]+:%d+)")
            or line:match("/rtp/([%d%.]+:%d+)")
            or line:match("udp://([%d%.]+:%d+)")
        if mcast and cur_name ~= "" then by_mcast[mcast] = cur_name end
    end

    local function channel_from_service(url)
        if type(url) ~= "string" or url == "" then return "" end
        local chid = url:match("/PLTV/(ch[%w%-_]+)%.smil")
        if chid then return by_chid[chid] or chid end
        local mcast = url:match("/rtp/([%d%.]+:%d+)") or url:match("/udp/([%d%.]+:%d+)")
        if mcast then return by_mcast[mcast] or mcast end
        local path = url:gsub("%?.*$", ""):gsub("/+$", "")
        path = path:gsub("/catchup$", "")
        local last = path:match("([^/]+)$")
        if last and last ~= "rtp" and last ~= "udp" and last ~= "rtsp" and last ~= "http" and last ~= "catchup" then
            last = last:gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16) or 0)
            end)
            return by_mcast[last] or last
        end
        return ""
    end

    local function is_replay_url(url)
        return url:match("^/rtsp/") or url:match("/PLTV/")
            or url:match("/catchup") or url:match("[?&]playseek=")
    end
    local function is_media_url(url)
        if type(url) ~= "string" or url == "" then return false end
        local path = url:gsub("%?.*$", ""):gsub("/+$", ""):lower()
        if path == "" or path == "/" then return false end
        local last = path:match("([^/]+)$") or ""
        if last == "status" or last == "playlist.m3u" or last == "epg.xml"
            or last == "epg.xml.gz" or last == "favicon.ico" then
            return false
        end
        if path:match("^/status") or path:match("^/logo") then return false end
        if last:match("%.m3u$") or last:match("%.xml$") or last:match("%.gz$")
            or last:match("%.png$") or last:match("%.jpg$") or last:match("%.ico$")
            or last:match("%.css$") or last:match("%.js$") then
            return false
        end
        return true
    end

    -- 1. 回看 554 / 网页（内容端口）；收集直播端口外部连接
    local ns = sys.exec("netstat -tn 2>/dev/null") or ""
    local live_conns = {}
    for line in ns:gmatch("[^\r\n]+") do
        if line:match("ESTABLISHED") then
            local laddr, raddr = line:match("%s+(%S+:%d+)%s+(%S+:%d+)%s+")
            if laddr and raddr then
                local _, lport = host_port(laddr)
                local rip, rport = host_port(raddr)
                if rip and lport and not self_ips[rip] then
                    if lport == live_port then
                        live_conns[#live_conns + 1] = { ip = rip, port = rport }
                    elseif port_label[lport] then
                        local c = ensure(rip)
                        c.count = c.count + 1
                        c.tset[port_label[lport]] = true
                    end
                end
            end
        end
    end

    -- 2. 从 rtp2httpd 日志匹配正在播放的 URL，不请求 /status/sse
    if #live_conns > 0 then
        local url_cache = "/tmp/iptv-auth-rtp2h-urls.json"
        local url_map = nil
        local mtime = fs.stat(url_cache, "mtime")
        if mtime and (os.time() - mtime) < 15 then
            url_map = json.parse(fs.readfile(url_cache) or "")
        end
        if type(url_map) ~= "table" then
            url_map = {}
            local logs = sys.exec("logread -e 'requested URL' -l 400 2>/dev/null") or ""
            for line in logs:gmatch("[^\r\n]+") do
                local ip, port, url = line:match("New client %[([^%]]+)%]:(%d+) requested URL: (%S+)")
                if not ip then
                    ip, port, url = line:match("New client ([%d%.]+):(%d+) requested URL: (%S+)")
                end
                if ip then
                    local mapped = ip:match("^::ffff:(%d+%.%d+%.%d+%.%d+)$")
                    if mapped then ip = mapped end
                end
                if ip and url and is_media_url(url) and not self_ips[ip] then
                    url_map[ip .. ":" .. port] = url
                end
            end
            fs.writefile(url_cache, json.stringify(url_map) or "{}")
        end
        for _, peer in ipairs(live_conns) do
            local url = url_map[peer.ip .. ":" .. (peer.port or "")]
            if url and is_media_url(url) then
                local c = ensure(peer.ip)
                c.count = c.count + 1
                if is_replay_url(url) then
                    c.tset["回看"] = true
                else
                    c.tset["直播"] = true
                end
                add_channel(c, channel_from_service(url))
            end
        end
    end
    end
    -- 3. MAC 地址（ip neigh）
    local macs = {}
    local nb = sys.exec("ip neigh show 2>/dev/null") or ""
    for line in nb:gmatch("[^\r\n]+") do
        local ip, mac = line:match("^(%S+)%s+dev%s+%S+%s+lladdr%s+(%S+)")
        if ip and mac then macs[ip] = mac:lower() end
    end

    -- 4. 回看客户端档案（UA/频道/最近时间，由 iptv-auth.py 记录）
    local profiles = {}
    local raw = fs.readfile("/var/log/iptv-auth/clients.json")
    if raw and #raw > 0 then
        local parsed = json.parse(raw)
        if type(parsed) == "table" then profiles = parsed end
    end

    -- 4.5 实时速率（rtp2httpd SSE 首包：每连接 currentBandwidth，按 IP 累加 bps）
    local sse_rate = {}
    do
        local lp = (sys.exec("uci -q get iptv-auth.main.live_port 2>/dev/null") or "23234"):gsub("%s", "")
        if lp == "" or not lp:match("^%d+$") then lp = "23234" end
        local r2h_token = (sys.exec("uci -q get iptv-auth.main.r2h_token 2>/dev/null") or ""):gsub("[^%w%-]", "")
        local sse = sys.exec(string.format(
            "curl -s -m 1.5 'http://127.0.0.1:%s/status/sse?r2h-token=%s' 2>/dev/null | grep -m1 '^data:'",
            lp, r2h_token)) or ""
        local payload = sse:gsub("^%s*data:%s*", ""):gsub("[\r\n]+$", "")
        local parsed = json.parse(payload)
        if type(parsed) == "table" and type(parsed.clients) == "table" then
            for _, cl in ipairs(parsed.clients) do
                -- clientAddr 形如 IPv4 "1.2.3.4:56"、IPv6 "[240e:...]:56"、本地 "localhost"
                local addr = tostring(cl.clientAddr or "")
                local ip = addr:match("^(%d+%.%d+%.%d+%.%d+)")
                if not ip then ip = addr:match("^%[(.-)%]") end
                local bw = tonumber(cl.currentBandwidth) or 0
                if ip and ip ~= "" then sse_rate[ip] = (sse_rate[ip] or 0) + bw end
            end
        end
    end

    -- 5. 组装（类型固定顺序：直播 > 回看 > 网页）
    local out = {}
    for _, ip in ipairs(order) do
        local c = conns[ip]
        local mac = macs[ip] or ""
        local vendor = ""
        if mac ~= "" then
            local second = mac:sub(2, 2)
            if second == "2" or second == "6" or second == "a" or second == "e" then
                vendor = "随机 MAC（隐私标识）"
            else
                vendor = OUI_VENDORS[mac:sub(1, 8)] or ""
            end
        end
        local p = profiles[ip]
        if type(p) ~= "table" then p = {} end
        local types = {}
        if c.tset["直播"] then types[#types + 1] = "直播" end
        if c.tset["回看"] then types[#types + 1] = "回看" end
        if c.tset["网页"] then types[#types + 1] = "网页" end
        local replay_ch = p.channel or ""
        if replay_ch ~= "" and by_chid[replay_ch] then
            replay_ch = by_chid[replay_ch]
        end
        local watching = table.concat(c.chlist, "、")
        if watching == "" then watching = replay_ch end
        out[#out + 1] = {
            ip = ip,
            conns = c.count,
            rate = sse_rate[ip] or 0,
            types = types,
            mac = mac,
            vendor = vendor,
            ua = p.ua or "",
            channel = replay_ch,
            watching = watching,
            last = p.last or 0
        }
    end
    http.write(json.stringify({ ok = true, clients = out }))
end

-- ===================== OTA 在线热更新 =====================

-- OTA 走 Gitee 公开仓网页 raw（会 302 到 raw.giteeusercontent.com，必须跟跳转）
local function ota_curl(url)
    local sys = require "luci.sys"
    url = tostring(url or "")
    if not url:match("^https?://") then
        return "", url
    end
    local resp = sys.exec("curl -sL -m 15 " .. sh_quote(url) .. " 2>/dev/null") or ""
    return resp, url
end

function run_ota_auto_check()
    -- 手动触发自动检测（与 cron 同逻辑：更新缓存与检测时间戳）
    local http = require "luci.http"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local rc = require("luci.sys").call("/usr/bin/iptv-auth-ota-check.sh >/dev/null 2>&1")
    http.write(json.stringify({ ok = (rc == 0), message = (rc == 0 and "检测完成，已更新缓存" or "检测失败（无法访问 OTA 服务器）") }))
end

function check_ota_update()
    -- 检查是否有新版本：fetch version.json → 解析 → 版本比对
    local http = require "luci.http"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"

    local ota_url = (sys.exec("uci -q get iptv-auth.main.ota_url 2>/dev/null") or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if ota_url == "" then
        http.write(json.stringify({ ok = false, error = "未配置 OTA 更新地址" }))
        return
    end
    if not ota_url:match("^https?://") then
        http.write(json.stringify({ ok = false, error = "OTA 地址仅支持 http/https" }))
        return
    end

    local resp = ota_curl(ota_url)
    if resp == "" then
        http.write(json.stringify({ ok = false, error = "无法访问 OTA 服务器（Gitee 公开仓）" }))
        return
    end

    local parsed = json.parse(resp)
    if not parsed or not parsed.version then
        http.write(json.stringify({ ok = false, error = "version.json 格式无效" }))
        return
    end

    require("nixio.fs").writefile("/tmp/iptv-auth-ota-version.json", resp)

    local current = get_current_version()
    local latest = parsed.version
    local has_update = is_newer(latest, current)
    local apk_url = ota_pick_url(parsed, "url_") or ""
    local ipk_url = ota_pick_url(parsed, "ipk_url_") or ""
    if ota_arch_key() == "" then
        http.write(json.stringify({
            ok = false,
            error = "当前设备架构不受支持，无法在线更新，请手动下载安装包"
        }))
        return
    end
    if apk_url == "" and ipk_url == "" then
        http.write(json.stringify({
            ok = false,
            error = "version.json 未提供本架构的安装包地址"
        }))
        return
    end
    http.write(json.stringify({
        ok = true,
        current = current,
        latest = latest,
        has_update = has_update,
        url = apk_url,
        ipk_url = ipk_url,
        date = parsed.date or "",
        changelog = parsed.changelog or "",
        changelogs = normalize_ota_changelogs(parsed)
    }))
end

function do_ota_update()
    -- 执行在线更新：后台启动 ota 脚本下载安装
    local http = require "luci.http"
    local fs = require "nixio.fs"
    local sys = require "luci.sys"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"

    local apk_url = http.formvalue("url") or ""
    local ipk_url = http.formvalue("ipk_url") or ""
    local ver = http.formvalue("version") or ""
    if ver == "" then
        http.write(json.stringify({ ok = false, error = "缺少版本号" }))
        return
    end
    if #ver > 32 or not ver:match("^[%w][%w%.%-]*$") then
        http.write(json.stringify({ ok = false, error = "版本号格式非法" }))
        return
    end
    if apk_url == "" and ipk_url == "" then
        http.write(json.stringify({ ok = false, error = "缺少下载地址" }))
        return
    end

    -- 并发保护
    local status_file = "/tmp/iptv-auth-ota.json"
    if fs.access(status_file) then
        local c = fs.readfile(status_file)
        if c and c:find('"state":"running"', 1, true) then
            local mtime = fs.stat(status_file, "mtime")
            if mtime and (os.time() - mtime <= 300) then
                http.write(json.stringify({ ok = false, error = "已有更新任务在进行中" }))
                return
            end
        end
    end

    -- 严格消毒 URL：只允许 http/https
    if apk_url ~= "" and not apk_url:match("^https?://") then
        http.write(json.stringify({ ok = false, error = "APK URL 协议非法" }))
        return
    end
    if ipk_url ~= "" and not ipk_url:match("^https?://") then
        http.write(json.stringify({ ok = false, error = "IPK URL 协议非法" }))
        return
    end

    -- r13：setsid 启动，升级进程脱离本会话进程组——关页面/rpcd 重启不再连带杀死
    -- 升级进程（r12 实测：SIGHUP 杀掉 apk add 中途 → /lib/apk/db/lock 死锁残留）
    sys.call("setsid /usr/bin/iptv-auth-ota.sh " .. sh_quote(apk_url) .. " " .. sh_quote(ipk_url)
        .. " " .. sh_quote(ver) .. " >/tmp/iptv-auth-ota.log 2>&1 &")
    http.write(json.stringify({ ok = true, message = "更新任务已启动" }))
end

function get_ota_status()
    -- 轮询 OTA 更新进度
    local http = require "luci.http"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")
    local json = require "luci.jsonc"
    local info = { state = "idle", message = "", version = "" }
    local status_file = "/tmp/iptv-auth-ota.json"
    if fs.access(status_file) then
        local c = fs.readfile(status_file)
        if c then
            local parsed = json.parse(c)
            if parsed then info = parsed end
        end
        if info.state == "running" then
            local mtime = fs.stat(status_file, "mtime")
            if mtime and (os.time() - mtime > 300) then
                info.state = "failed"
                info.message = "更新任务超时（5分钟无变化），请重试"
            end
        end
    end
    http.write(json.stringify(info))
end

function get_interfaces()
    -- 本机网络接口列表（供“上游接口”下拉选择）：
    -- nixio.getifaddrs 的 packet 族枚举全部接口，inet 族取 IPv4，
    -- /sys/class/net/<if>/operstate 取连接状态；过滤回环/容器/隧道等虚拟接口
    local http = require "luci.http"
    local json = require "luci.jsonc"
    local fs = require "nixio.fs"
    local nixio = require "nixio"
    local seen, names, ip4 = {}, {}, {}
    for _, v in ipairs(nixio.getifaddrs()) do
        if v.name then
            if v.family == "packet" and not seen[v.name] then
                seen[v.name] = true
                names[#names + 1] = v.name
            elseif v.family == "inet" then
                ip4[v.name] = v.addr or ""
            end
        end
    end
    table.sort(names)
    local list = {}
    for _, name in ipairs(names) do
        -- 排除回环 / Docker / 隧道 / 虚拟接口，避免干扰 IPTV 线路选择
        if not (name == "lo" or name:match("^docker") or name:match("^veth")
            or name:match("^dummy") or name:match("^tun") or name:match("^tap")
            or name:match("^wg") or name:match("^sit") or name:match("^gre")
            or name:match("^erspan") or name:match("^ip6tnl") or name:match("^ip6gre")
            or name:match("^siit") or name:match("^teql") or name:match("^ifb")) then
            local st = fs.readfile("/sys/class/net/" .. name .. "/operstate") or ""
            list[#list + 1] = { name = name, ip = ip4[name] or "", state = st:gsub("%s+", "") }
        end
    end
    http.prepare_content("application/json")
    http.write(json.stringify(list))
end

local function sniff_skip_iface(name)
    if not name or name == "lo" or name == "br-stbsniff" then return true end
    return name:match("^br%-") or name:match("^pppoe%-") or name:match("^docker")
        or name:match("^veth") or name:match("^dummy") or name:match("^tun")
        or name:match("^tap") or name:match("^wg") or name:match("^sit")
        or name:match("^gre") or name:match("^erspan") or name:match("^ip6tnl")
        or name:match("^ip6gre") or name:match("^siit") or name:match("^teql")
        or name:match("^ifb") or name:match("^imq") or name:match("^bond")
        or name:match("^wlan") or false
end

local function sniff_port_ok(name)
    if type(name) ~= "string" or #name < 1 or #name > 15 then return false end
    if not name:match("^[A-Za-z][A-Za-z0-9._%-]*$") then return false end
    if sniff_skip_iface(name) then return false end
    return true
end

local function sniff_list_ifaces()
    local fs = require "nixio.fs"
    local nixio = require "nixio"
    local seen, names, ip4 = {}, {}, {}
    for _, v in ipairs(nixio.getifaddrs()) do
        if v.name then
            if v.family == "packet" and not seen[v.name] then
                seen[v.name] = true
                names[#names + 1] = v.name
            elseif v.family == "inet" then
                ip4[v.name] = v.addr or ""
            end
        end
    end
    table.sort(names)
    local list = {}
    for _, name in ipairs(names) do
        if not sniff_skip_iface(name) then
            local st = fs.readfile("/sys/class/net/" .. name .. "/operstate") or ""
            list[#list + 1] = { name = name, ip = ip4[name] or "", state = st:gsub("%s+", "") }
        end
    end
    return list
end

local function sniff_read_state()
    local fs = require "nixio.fs"
    local json = require "luci.jsonc"
    local raw = fs.readfile("/tmp/stbsniffer-state.json")
    if not raw or raw == "" then return {} end
    local st = json.parse(raw)
    if type(st) == "table" and type(st.boxes) == "table" then
        return st.boxes
    end
    return {}
end

local function sniff_clear_state()
    local fs = require "nixio.fs"
    fs.writefile("/tmp/stbsniffer-state.json", "{\"boxes\":{}}\n")
end

local function sniff_uci_ports()
    local raw = require("luci.sys").exec("uci -q get stbsniffer.main.ports") or ""
    local ports = {}
    for p in raw:gmatch("%S+") do
        ports[#ports + 1] = p
    end
    return ports
end

function get_sniffer()
    local http = require "luci.http"
    local json = require "luci.jsonc"
    local sys = require "luci.sys"
    local enabled = (sys.exec("uci -q get stbsniffer.main.enabled") or ""):match("1") and true or false
    local running = sys.call("/etc/init.d/stbsniffer running >/dev/null 2>&1") == 0
    http.prepare_content("application/json")
    http.write(json.stringify({
        ok = true,
        enabled = enabled,
        running = running,
        ports = sniff_uci_ports(),
        ifaces = sniff_list_ifaces(),
        boxes = enabled and sniff_read_state() or {}
    }))
end

function set_sniffer()
    -- 启用/关闭立即写 UCI 并启停服务，不走鉴权配置的保存按钮
    local http = require "luci.http"
    local json = require "luci.jsonc"
    local sys = require "luci.sys"
    local fs = require "nixio.fs"
    http.prepare_content("application/json")
    local want = http.formvalue("enabled") == "1"
    local ports = {}
    local seen = {}
    for p in (http.formvalue("ports") or ""):gmatch("[^,;%s]+") do
        if not sniff_port_ok(p) then
            http.write(json.stringify({ ok = false, error = "网口名非法: " .. p }))
            return
        end
        if not seen[p] then
            seen[p] = true
            ports[#ports + 1] = p
        end
    end
    if want then
        if #ports == 0 then
            http.write(json.stringify({ ok = false, error = "请先勾选网口" }))
            return
        end
        for _, p in ipairs(ports) do
            if not fs.stat("/sys/class/net/" .. p) then
                http.write(json.stringify({ ok = false, error = "网口不存在: " .. p }))
                return
            end
        end
    end
    sys.call("uci -q get stbsniffer.main >/dev/null 2>&1 || uci set stbsniffer.main=main")
    sys.call("uci -q delete stbsniffer.main.ports")
    for _, p in ipairs(ports) do
        sys.call("uci add_list stbsniffer.main.ports=" .. p)
    end
    sys.call("uci set stbsniffer.main.enabled=" .. (want and "1" or "0"))
    sys.call("uci commit stbsniffer")
    local ok, message
    if want then
        ok = sys.call("/etc/init.d/stbsniffer restart >/dev/null 2>&1")
        local running = sys.call("/etc/init.d/stbsniffer running >/dev/null 2>&1") == 0
        if ok ~= 0 or not running then
            sys.call("uci set stbsniffer.main.enabled=0")
            sys.call("uci commit stbsniffer")
            sys.call("/etc/init.d/stbsniffer stop >/dev/null 2>&1")
            sys.call("/etc/init.d/iptv-auth restart >/dev/null 2>&1")
            http.write(json.stringify({
                ok = false,
                enabled = false,
                running = false,
                ports = ports,
                error = "启用失败，请检查网口后重试"
            }))
            return
        end
        message = "已启用抓号，鉴权与代理已暂停"
    else
        sys.call("/etc/init.d/stbsniffer stop >/dev/null 2>&1")
        sniff_clear_state()
        ok = 0
        message = "已关闭抓号，鉴权与代理将恢复"
    end
    local running = sys.call("/etc/init.d/stbsniffer running >/dev/null 2>&1") == 0
    http.write(json.stringify({
        ok = true,
        enabled = want,
        running = running,
        ports = ports,
        boxes = want and sniff_read_state() or {},
        message = message
    }))
end
