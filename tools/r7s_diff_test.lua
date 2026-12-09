-- 差分算法单元测试（与 build/r7s/koreader-port/r7s-buffer-restore-patch.lua 里的一致）
-- 目的：在上真机之前先证明「包围盒算得对」+「耗时可接受」。
--
-- 覆盖**两套实现**：
--   A. `ffi.C.memcmp`（指针比较，零分配）—— 补丁的默认路径；
--   B. 字符串比较（fallback）—— 没有 libc memcmp 时用。
local ffi = require("ffi")

local failures = 0
local function check(name, cond, extra)
    if cond then
        print(string.format("  ok   %s", name))
    else
        failures = failures + 1
        print(string.format("  FAIL %s%s", name, extra and ("  -- " .. tostring(extra)) or ""))
    end
end

local function row_first_diff(a, b, off, stride)
    local lo, hi = 1, stride
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if a:sub(off + 1, off + mid) == b:sub(off + 1, off + mid) then
            lo = mid + 1
        else
            hi = mid
        end
    end
    return lo - 1
end

local function row_last_diff(a, b, off, stride)
    local lo, hi = 0, stride
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        local s = off + stride - mid
        if a:sub(s + 1, off + stride) ~= b:sub(s + 1, off + stride) then
            hi = mid
        else
            lo = mid + 1
        end
    end
    return stride - lo
end

local W, H = 1872, 1404
local stride = W
local n = stride * H

math.randomseed(20261030)
local buf = ffi.new("uint8_t[?]", n)
for i = 0, n - 1 do buf[i] = math.random(0, 255) end
local A = ffi.string(buf, n)

-- 模拟「widget 在 UI (10,10)-(410,110) 画了一块黑」：
-- UI → 内存坐标（rotation 3）：memory = (UI_y, h - (UI_x + UI_w), UI_h, UI_w)
--   ⇒ memory rect = (10, 1404-(10+400)=994, 100, 400)
local bx0, by0, bw, bh = 10, 994, 100, 400
local BUF2 = ffi.new("uint8_t[?]", n)
ffi.copy(BUF2, buf, n)
for y = by0, by0 + bh - 1 do
    for x = bx0, bx0 + bw - 1 do
        BUF2[y * stride + x] = (BUF2[y * stride + x] + 1) % 256
    end
end
local B = ffi.string(BUF2, n)

local function diff_bbox(a, b)
    local minx, maxx, miny, maxy
    for y = 0, H - 1 do
        local off = y * stride
        if a:sub(off + 1, off + stride) ~= b:sub(off + 1, off + stride) then
            local f = row_first_diff(a, b, off, stride)
            local l = row_last_diff(a, b, off, stride)
            if not minx or f < minx then minx = f end
            if not maxx or l > maxx then maxx = l end
            if not miny then miny = y end
            maxy = y
        end
    end
    return minx, maxx, miny, maxy
end

local t0 = os.clock()
local minx, maxx, miny, maxy = diff_bbox(A, B)
local dt = os.clock() - t0
print(string.format("bbox  x %d..%d  y %d..%d", minx, maxx, miny, maxy))
print(string.format("expect x %d..%d  y %d..%d", bx0, bx0 + bw - 1, by0, by0 + bh - 1))
assert(minx == bx0 and maxx == bx0 + bw - 1, "x 范围不对")
assert(miny == by0 and maxy == by0 + bh - 1, "y 范围不对")
print("bbox OK  (单次 " .. string.format("%.1f", dt * 1000) .. " ms)")

-- 整块相同 ⇒ 没有差异
local minx2 = diff_bbox(A, A)
assert(minx2 == nil, "相同缓冲不该报差异")
print("same-buffer OK")

-- 边界用例：只有第 0 个字节不同 / 只有最后一个字节不同 / 中间单个字节
local function one_byte_diff(idx)
    local C = ffi.new("uint8_t[?]", n)
    ffi.copy(C, buf, n)
    C[idx] = (C[idx] + 1) % 256
    local s = ffi.string(C, n)
    local x0, x1, y0, y1 = diff_bbox(A, s)
    local ex = idx % stride
    local ey = math.floor(idx / stride)
    assert(x0 == ex and x1 == ex, "单字节差分定位错: " .. tostring(x0) .. "," .. tostring(x1) .. " 期望 x=" .. ex)
    assert(y0 == ey and y1 == ey, "单字节差分行定位错: " .. tostring(y0) .. " 期望 y=" .. ey)
end
one_byte_diff(0)
one_byte_diff(n - 1)
one_byte_diff(1000 * stride + 500)
print("single-byte edge cases OK")

-- 反解 UI 坐标（rotation 3：memory = (UI_y, h - (UI_x + UI_w), UI_h, UI_w)）
local function to_ui(px0, px1, py0, py1, mem_h)
    return { x = mem_h - py1 - 1, y = px0,
             w = py1 - py0 + 1, h = px1 - px0 + 1 }
end
local ui = to_ui(minx, maxx, miny, maxy, 1404)
print(string.format("UI rect = %d,%d,%d,%d", ui.x, ui.y, ui.w, ui.h))
assert(ui.x == 10 and ui.y == 10 and ui.w == 400 and ui.h == 100,
    "UI 反解不对：" .. tostring(ui.x) .. "," .. tostring(ui.y) .. "," ..
    tostring(ui.w) .. "," .. tostring(ui.h))
print("UI reverse-mapping OK")

-- 耗时（整块比 + 逐行比 + 二分）
t0 = os.clock()
for _ = 1, 10 do diff_bbox(A, B) end
print(string.format("diff cost = %.1f ms/次（本机 x86；设备 ARM 约慢 2~4 倍）",
    (os.clock() - t0) / 10 * 1000))

-- ============================================================ 实现 A：指针 memcmp
-- 补丁默认走这条（零分配）；上面那份是 fallback（字符串比较）。
-- ⚠️ `ffi.C.memcmp` 是 cdata 函数指针（`type()` 返回 "cdata"，不是 "function"）
--    ⇒ 探测要用「非 nil」判断。
print("\n=== 实现 A：ffi.C.memcmp（补丁默认，零分配）===")
local okc = pcall(function()
    ffi.cdef[[ int memcmp(const void *a, const void *b, size_t n); ]]
end)
local has = pcall(function() return ffi.C.memcmp ~= nil end)
check("memcmp 可用", okc and has)

local function first_diff_c(pa, pb, off, stride)
    local lo, hi = 1, stride
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if ffi.C.memcmp(pa + off, pb + off, mid) == 0 then lo = mid + 1 else hi = mid end
    end
    return lo - 1
end

local function last_diff_c(pa, pb, off, stride)
    local lo, hi = 0, stride
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if ffi.C.memcmp(pa + (off + stride - mid), pb + (off + stride - mid), mid) ~= 0 then
            hi = mid
        else
            lo = mid + 1
        end
    end
    return stride - lo
end

local function diff_bbox_c(a, b)
    local pa = ffi.cast("uint8_t*", a)
    local pb = ffi.cast("uint8_t*", b)
    local minx, maxx, miny, maxy
    for y = 0, H - 1 do
        local off = y * stride
        if ffi.C.memcmp(pa + off, pb + off, stride) ~= 0 then
            local f = first_diff_c(pa, pb, off, stride)
            local l = last_diff_c(pa, pb, off, stride)
            if not minx or f < minx then minx = f end
            if not maxx or l > maxx then maxx = l end
            if not miny then miny = y end
            maxy = y
        end
    end
    return minx, maxx, miny, maxy
end

local mx0, mx1, my0, my1 = diff_bbox_c(buf, BUF2)
print(string.format("bbox  x %d..%d  y %d..%d", mx0, mx1, my0, my1))
assert(mx0 == bx0 and mx1 == bx0 + bw - 1, "memcmp 路径 x 范围不对")
assert(my0 == by0 and my1 == by0 + bh - 1, "memcmp 路径 y 范围不对")
print("memcmp 路径 bbox OK")

t0 = os.clock()
for _ = 1, 10 do diff_bbox_c(buf, BUF2) end
print(string.format("memcmp diff cost = %.1f ms/次", (os.clock() - t0) / 10 * 1000))

-- ============================================================ 实现 A2：块粗扫 + 端点试探
-- 2026-10-30：真机实测「逐行二分 + 每行 3 个 pcall」在全屏 close 上要 180 ms
-- （`total=180 diff=180 pre=0 orig=0 post=0`）。改成：
--   ① 32 行一块，整块一次 memcmp ⇒ 没变的块直接跳过；
--   ② 行内先试探两端单字节 ⇒ 全屏 widget 2 次 memcmp 出结果，不走二分；
--   ③ 内层一个 pcall 都不包（闭包分配本身就是那 180 ms 的大头）。
-- 正确性用**逐字节暴力法**做基准，不信任何自证。
print("\n=== 实现 A2：块粗扫（补丁现用）===")

local BLOCK_ROWS = 32

local function row_extent_c2(pa, pb, off, stride)
    local f
    if ffi.C.memcmp(pa + off, pb + off, 1) == 0 then
        f = first_diff_c(pa, pb, off, stride)
    else
        f = 0
    end
    local l
    local last = off + stride - 1
    if ffi.C.memcmp(pa + last, pb + last, 1) == 0 then
        l = last_diff_c(pa, pb, off, stride)
    else
        l = stride - 1
    end
    return f, l
end

local function diff_bbox_block(pa, pb)
    local minx, maxx, miny, maxy
    local y = 0
    while y < H do
        local rows = math.min(BLOCK_ROWS, H - y)
        local off = y * stride
        if ffi.C.memcmp(pa + off, pb + off, rows * stride) ~= 0 then
            for r = 0, rows - 1 do
                local roff = off + r * stride
                if ffi.C.memcmp(pa + roff, pb + roff, stride) ~= 0 then
                    local f, l = row_extent_c2(pa, pb, roff, stride)
                    if not minx or f < minx then minx = f end
                    if not maxx or l > maxx then maxx = l end
                    if not miny then miny = y + r end
                    maxy = y + r
                end
            end
        end
        y = y + rows
    end
    return minx, maxx, miny, maxy
end

-- 基准：逐字节暴力（慢但不可能算错）
local function diff_bbox_brute(pa, pb)
    local minx, maxx, miny, maxy
    for y = 0, H - 1 do
        local off = y * stride
        for x = 0, stride - 1 do
            if pa[off + x] ~= pb[off + x] then
                if not minx or x < minx then minx = x end
                if not maxx or x > maxx then maxx = x end
                if not miny then miny = y end
                maxy = y
            end
        end
    end
    return minx, maxx, miny, maxy
end

local function make_buf(mutate)
    local b = ffi.new("uint8_t[?]", n)
    ffi.copy(b, buf, n)
    mutate(b)
    return b
end

local function same_box(a, b, c, d, ea, eb, ec, ed)
    return a == ea and b == eb and c == ec and d == ed
end

-- 场景 1：整屏都变了（前光对话框/菜单这类全屏 widget 的真实形状）
local full = make_buf(function(b)
    for i = 0, n - 1 do b[i] = (b[i] + 1) % 256 end
end)
local f0, f1, f2, f3 = diff_bbox_block(full, ffi.cast("uint8_t*", buf))
-- 注意：上面参数顺序是 (snapshot, current)。整屏均匀变化 ⇒ 包围盒就是整屏。
check("整屏差分 ⇒ 包围盒=整屏",
    same_box(f0, f1, f2, f3, 0, stride - 1, 0, H - 1),
    string.format("%s %s %s %s", tostring(f0), tostring(f1), tostring(f2), tostring(f3)))

-- 场景 2：局部矩形（稀疏）
local bx0b, by0b, bwb, bhb = 10, 994, 100, 400
local part = make_buf(function(b)
    for y = by0b, by0b + bhb - 1 do
        for x = bx0b, bx0b + bwb - 1 do
            b[y * stride + x] = (b[y * stride + x] + 7) % 256
        end
    end
end)
local p0, p1, p2, p3 = diff_bbox_block(part, ffi.cast("uint8_t*", buf))
check("局部矩形 ⇒ 包围盒精确",
    same_box(p0, p1, p2, p3, bx0b, bx0b + bwb - 1, by0b, by0b + bhb - 1),
    string.format("%s %s %s %s", tostring(p0), tostring(p1), tostring(p2), tostring(p3)))

-- 场景 3：相同缓冲 ⇒ 无差分
local s0 = diff_bbox_block(ffi.cast("uint8_t*", buf), ffi.cast("uint8_t*", buf))
check("相同缓冲 ⇒ 无差分", s0 == nil)

-- 场景 4：边界 —— 首字节 / 末字节 / 行中间单字节 / 块边界附近
local function single_byte(idx, label)
    local b = make_buf(function(bb) bb[idx] = (bb[idx] + 1) % 256 end)
    local x0, x1, y0, y1 = diff_bbox_block(b, ffi.cast("uint8_t*", buf))
    local ex, ey = idx % stride, math.floor(idx / stride)
    check("单字节 " .. label,
        same_box(x0, x1, y0, y1, ex, ex, ey, ey),
        string.format("got x%s..%s y%s..%s want x%d y%d",
            tostring(x0), tostring(x1), tostring(y0), tostring(y1), ex, ey))
end
single_byte(0, "首字节")
single_byte(n - 1, "末字节")
single_byte(1000 * stride + 500, "行中间")
single_byte(31 * stride + 3, "第 1 块末行")
single_byte(32 * stride + 3, "第 2 块首行")
single_byte(33 * stride + stride - 2, "块内行尾")

-- 场景 5：随机 40 组，与暴力法逐个比（这是真正的一致性证明）
do
    local bad = 0
    for t = 1, 40 do
        local b = ffi.new("uint8_t[?]", n)
        ffi.copy(b, buf, n)
        local k = math.random(1, 6)
        for _ = 1, k do
            local y0 = math.random(0, H - 1)
            local rows = math.random(1, 60)
            local x0 = math.random(0, stride - 1)
            local cols = math.random(1, 400)
            for y = y0, math.min(H - 1, y0 + rows - 1) do
                for x = x0, math.min(stride - 1, x0 + cols - 1) do
                    b[y * stride + x] = (b[y * stride + x] + t) % 256
                end
            end
        end
        local a0, a1, a2, a3 = diff_bbox_block(b, ffi.cast("uint8_t*", buf))
        local e0, e1, e2, e3 = diff_bbox_brute(b, ffi.cast("uint8_t*", buf))
        if not same_box(a0, a1, a2, a3, e0, e1, e2, e3) then
            bad = bad + 1
            print(string.format("    #%d got %s,%s,%s,%s want %s,%s,%s,%s", t,
                tostring(a0), tostring(a1), tostring(a2), tostring(a3),
                tostring(e0), tostring(e1), tostring(e2), tostring(e3)))
        end
    end
    check("随机 40 组 == 暴力法", bad == 0, bad .. " 组不一致")
end

-- 耗时对照：旧（逐行二分） vs 新（块粗扫） vs 暴力
local function bench(name, fn, ...)
    local args = { ... }
    fn(unpack(args))
    t0 = os.clock()
    for _ = 1, 20 do fn(unpack(args)) end
    local ms = (os.clock() - t0) / 20 * 1000
    print(string.format("  %-22s %7.2f ms/次 (x86)", name, ms))
    return ms
end
print("  整屏差分耗时：")
local old_ms = bench("旧: 逐行二分", diff_bbox_c, buf, full)
local new_ms = bench("新: 块粗扫", diff_bbox_block, full, ffi.cast("uint8_t*", buf))

-- 旧版真身：**每行 3 个 pcall + 3 个闭包**（补丁 2026-10-30 之前的写法）。
-- 真机 180 ms 里有一大块是这个结构造出来的分配/GC，本机 bench 必须把它复现出来，
-- 否则会重犯「bench 小堆 ⇒ 误排除」的错（handoff §10.3）。
local function diff_bbox_c_pcall(pa, pb)
    local minx, maxx, miny, maxy
    for y = 0, H - 1 do
        local off = y * stride
        local okm, d = pcall(function()
            return ffi.C.memcmp(pa + off, pb + off, stride)
        end)
        if not okm then return nil end
        if d ~= 0 then
            local okf, f = pcall(function() return first_diff_c(pa, pb, off, stride) end)
            local okl, l = pcall(function() return last_diff_c(pa, pb, off, stride) end)
            if not okf or not okl then return nil end
            if not minx or f < minx then minx = f end
            if not maxx or l > maxx then maxx = l end
            if not miny then miny = y end
            maxy = y
        end
    end
    return minx, maxx, miny, maxy
end
local pcall_ms = bench("旧真身: 逐行 pcall", diff_bbox_c_pcall, buf, full)
check("旧真身比纯算法更慢（闭包/分配是真的花钱）", pcall_ms > old_ms,
    string.format("plain=%.2f pcall=%.2f", old_ms, pcall_ms))
check("新实现比旧真身快 3 倍以上", new_ms * 3 < pcall_ms,
    string.format("new=%.2f pcall=%.2f", new_ms, pcall_ms))

-- 最坏形状：每行**只有中间一列带**不同 ⇒ memcmp 必须扫到中部，端点快路失效。
print("  行中间差分（端点快路失效）耗时：")
local midband = make_buf(function(b)
    for y = 0, H - 1 do
        for x = 800, 1000 do
            b[y * stride + x] = (b[y * stride + x] + 3) % 256
        end
    end
end)
local old_mid = bench("旧: 逐行二分", diff_bbox_c, buf, midband)
local new_mid = bench("新: 块粗扫", diff_bbox_block, midband, ffi.cast("uint8_t*", buf))
check("中间带也没有变慢", new_mid <= old_mid * 1.5,
    string.format("old=%.2f new=%.2f", old_mid, new_mid))
local m0, m1, m2, m3 = diff_bbox_block(midband, ffi.cast("uint8_t*", buf))
check("中间带包围盒正确", same_box(m0, m1, m2, m3, 800, 1000, 0, H - 1),
    string.format("%s %s %s %s", tostring(m0), tostring(m1), tostring(m2), tostring(m3)))

print("  局部差分耗时：")
bench("旧: 逐行二分", diff_bbox_c, buf, part)
bench("新: 块粗扫", diff_bbox_block, part, ffi.cast("uint8_t*", buf))
check("新实现明显更快（整屏）", new_ms < old_ms,
    string.format("old=%.2f new=%.2f", old_ms, new_ms))

if failures == 0 then
    print("\nALL OK")
else
    print(string.format("\n%d 项失败", failures))
    os.exit(1)
end
