--[[- md5.lua —— 纯 Lua MD5（CC 端必需）

B 站的 wbi 签名要求 `md5(query + mixin_key)`，而 CC:T 的 Cobalt 没有内置
md5 函数（已核实 bios.lua 与 CobaltLuaMachine 均未注册），所以自带一份。

实现按 RFC 1321。CC 的 Lua 是 32 位整数语义 + bit32，直接用位运算；
标准 Lua 5.2 下 bit32 也存在，因此同一份代码两边都能跑。
]]

local M = {}

local floor = math.floor
local char, byte, rep, format = string.char, string.byte, string.rep, string.format
local concat = table.concat

local band, bor, bxor = bit32.band, bit32.bor, bit32.bxor
local bnot = bit32.bnot
local lshift, rshift = bit32.lshift, bit32.rshift
local rol = bit32.lrotate or function(x, n)
    return bor(lshift(x, n), rshift(x, 32 - n))
end

-- 每轮左移量
local S = {
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
}

-- K[i] = floor(abs(sin(i)) * 2^32)，预先算好避免运行时依赖 math.sin 精度
local K = {
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
    0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
    0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
    0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
    0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
    0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
    0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
    0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
    0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
}

--- 把字符串补齐到 64 字节整数倍并追加长度
local function pad(msg)
    local len = #msg
    local bits = len * 8
    local pad_len = 64 - ((len + 9) % 64)
    if pad_len == 64 then pad_len = 0 end

    local lo = bits % 4294967296
    local hi = floor(bits / 4294967296)

    -- 长度用小端 64 位写入
    local len_bytes = {
        char(band(lo, 0xFF), band(rshift(lo, 8), 0xFF), band(rshift(lo, 16), 0xFF), band(rshift(lo, 24), 0xFF)),
        char(band(hi, 0xFF), band(rshift(hi, 8), 0xFF), band(rshift(hi, 16), 0xFF), band(rshift(hi, 24), 0xFF)),
    }
    return msg .. "\128" .. rep("\0", pad_len) .. concat(len_bytes)
end

--- 计算 md5，返回 32 位小写十六进制
function M.sum(msg)
    msg = tostring(msg or "")
    local data = pad(msg)
    local n = #data

    local a0, b0, c0, d0 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476

    local W = {}
    for chunk = 0, n / 64 - 1 do
        local base = chunk * 64
        -- 小端 32 位字
        for i = 1, 16 do
            local p = base + (i - 1) * 4 + 1
            local b1, b2, b3, b4 = byte(data, p, p + 3)
            W[i] = bor(b1, lshift(b2, 8), lshift(b3, 16), lshift(b4, 24))
        end

        local A, B, C, D = a0, b0, c0, d0

        for i = 1, 64 do
            local F, g
            if i <= 16 then
                F = bor(band(B, C), band(bnot(B), D))
                g = i - 1
            elseif i <= 32 then
                F = bor(band(D, B), band(bnot(D), C))
                g = (5 * (i - 1) + 1) % 16
            elseif i <= 48 then
                F = bxor(B, C, D)
                g = (3 * (i - 1) + 5) % 16
            else
                F = bxor(C, bor(B, bnot(D)))
                g = (7 * (i - 1)) % 16
            end

            F = band(F + A + K[i] + W[g + 1], 0xFFFFFFFF)
            A = D
            D = C
            C = B
            B = band(B + rol(F, S[i]), 0xFFFFFFFF)
        end

        a0 = band(a0 + A, 0xFFFFFFFF)
        b0 = band(b0 + B, 0xFFFFFFFF)
        c0 = band(c0 + C, 0xFFFFFFFF)
        d0 = band(d0 + D, 0xFFFFFFFF)
    end

    local function le_hex(x)
        return format("%02x%02x%02x%02x",
            band(x, 0xFF),
            band(rshift(x, 8), 0xFF),
            band(rshift(x, 16), 0xFF),
            band(rshift(x, 24), 0xFF))
    end

    return le_hex(a0) .. le_hex(b0) .. le_hex(c0) .. le_hex(d0)
end

return M
