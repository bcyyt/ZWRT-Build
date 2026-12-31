--[[
--vhusbd configuration page. Made by 981213
--
]] --
local fs = require "nixio.fs"


m = Map("vhusbd", translate("VirtualHere USB Server"), translatef(
            "可把网络设备上的USB设备映射到本地主机。启用后会自动激活服务端，到 http://www.virtualhere.com/usb_client_software 下载对应构架的客户端到本地主机运行"))

-- Basic config
m:section(SimpleSection).template = "vhusbd/status"

-- vhusbd
s = m:section(TypedSection, "vhusbd", translate("Settings"))
s.anonymous = true

switch = s:option(Flag, "enabled", translate("Enable"))
switch.rmempty = false

Access = s:option(Flag, "ExtAccess", translate("外网访问"))
Access.rmempty = false

return m
