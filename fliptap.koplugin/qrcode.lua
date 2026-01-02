-- Minimal QR Code generator (byte mode, ECC level L) + ASCII renderer.
-- Intended as a fallback when KOReader's QR widget is not available.
--
-- Notes:
-- - Supports versions 1..6 (ECC-L), which covers typical FlipTap controller URLs.
-- - Uses automatic mask selection (0..7) with penalty rules.
--
-- Public API:
--   local qr = require("qrcode")
--   local matrix = qr.encode_text("http://...")
--   local ascii = qr.render_ascii(matrix)

local M = {}

-- KOReader uses LuaJIT/Lua 5.1; use the bit library (Lua 5.3 bitwise operators are not available).
local ok_bit, bit = pcall(require, "bit")
if not ok_bit or not bit then
  error("qrcode.lua requires LuaJIT bit library")
end

local function band(a, b) return bit.band(a, b) end
local function bor(a, b) return bit.bor(a, b) end
local function bxor(a, b) return bit.bxor(a, b) end
local function lshift(a, b) return bit.lshift(a, b) end
local function rshift(a, b) return bit.rshift(a, b) end

-- ---- QR tables (ECC level L) ----
-- data_codewords and ecc_codewords for versions 1..6, 1 block each (Level L).
local VERSIONS_L = {
  [1] = { data = 19, ecc = 7 },
  [2] = { data = 34, ecc = 10 },
  [3] = { data = 55, ecc = 15 },
  [4] = { data = 80, ecc = 20 },
  [5] = { data = 108, ecc = 26 },
  [6] = { data = 136, ecc = 36 },
}

local function size_for_version(ver)
  return 17 + 4 * ver
end

-- ---- Bit buffer ----
local function bb_new()
  return { bits = {}, len = 0 }
end

local function bb_push_bits(bb, val, n)
  for i = n - 1, 0, -1 do
    bb.len = bb.len + 1
    bb.bits[bb.len] = band(rshift(val, i), 1) ~= 0
  end
end

local function bb_to_bytes(bb)
  local out = {}
  local nbits = bb.len
  local i = 1
  while i <= nbits do
    local b = 0
    for j = 0, 7 do
      local idx = i + j
      b = bor(lshift(b, 1), ((idx <= nbits and bb.bits[idx]) and 1 or 0))
    end
    out[#out + 1] = b
    i = i + 8
  end
  return out
end

-- ---- GF(256) (0x11D) ----
local GF_EXP, GF_LOG = {}, {}
do
  local x = 1
  for i = 0, 255 do
    GF_EXP[i] = x
    GF_LOG[x] = i
    x = lshift(x, 1)
    if band(x, 0x100) ~= 0 then
      x = bxor(x, 0x11D)
    end
  end
  for i = 256, 511 do
    GF_EXP[i] = GF_EXP[i - 256]
  end
end

local function gf_mul(a, b)
  if a == 0 or b == 0 then return 0 end
  return GF_EXP[(GF_LOG[a] + GF_LOG[b]) % 255]
end

local function rs_generator_poly(deg)
  local poly = { 1 }
  for i = 0, deg - 1 do
    local next_poly = {}
    for j = 1, #poly + 1 do next_poly[j] = 0 end
    for j = 1, #poly do
      next_poly[j] = bxor(next_poly[j], gf_mul(poly[j], GF_EXP[i]))
      next_poly[j + 1] = bxor(next_poly[j + 1], poly[j])
    end
    poly = next_poly
  end
  return poly
end

local function rs_compute_ecc(data, ecc_len)
  local gen = rs_generator_poly(ecc_len)
  local ecc = {}
  for i = 1, ecc_len do ecc[i] = 0 end
  for i = 1, #data do
    local factor = bxor(data[i], ecc[1])
    table.remove(ecc, 1)
    ecc[ecc_len] = 0
    if factor ~= 0 then
      for j = 1, ecc_len do
        ecc[j] = bxor(ecc[j], gf_mul(gen[j], factor))
      end
    end
  end
  return ecc
end

-- ---- QR matrix helpers ----
local function new_matrix(n)
  local m, res = {}, {}
  for y = 1, n do
    local row, rres = {}, {}
    for x = 1, n do
      row[x] = false
      rres[x] = false -- reserved?
    end
    m[y] = row
    res[y] = rres
  end
  return m, res
end

local function set_module(mat, res, x, y, v)
  mat[y][x] = v
  res[y][x] = true
end

local function draw_finder(mat, res, x, y)
  for dy = -1, 7 do
    for dx = -1, 7 do
      local xx, yy = x + dx, y + dy
      if yy >= 1 and yy <= #mat and xx >= 1 and xx <= #mat then
        local on = (dx >= 0 and dx <= 6 and dy >= 0 and dy <= 6 and (dx == 0 or dx == 6 or dy == 0 or dy == 6 or (dx >= 2 and dx <= 4 and dy >= 2 and dy <= 4)))
        set_module(mat, res, xx, yy, on)
      end
    end
  end
end

local function draw_timing(mat, res)
  local n = #mat
  for i = 9, n - 8 do
    local v = (i % 2) == 0
    if not res[7][i] then set_module(mat, res, i, 7, v) end
    if not res[i][7] then set_module(mat, res, 7, i, v) end
  end
end

local function draw_dark_module(mat, res, ver)
  -- (4*ver + 9, 8) in 1-indexed matrix coords
  set_module(mat, res, 4 * ver + 10, 8, true)
end

local function place_data(mat, res, all_codewords, mask)
  local n = #mat
  local bit_i = 0
  local function bit_at(i)
    local cw = all_codewords[math.floor(i / 8) + 1] or 0
    local shift = 7 - (i % 8)
    return band(rshift(cw, shift), 1) ~= 0
  end

  local function mask_bit(x, y, b)
    local xx, yy = x - 1, y - 1
    local m = false
    if mask == 0 then m = ((xx + yy) % 2) == 0
    elseif mask == 1 then m = (yy % 2) == 0
    elseif mask == 2 then m = (xx % 3) == 0
    elseif mask == 3 then m = ((xx + yy) % 3) == 0
    elseif mask == 4 then m = ((math.floor(xx / 3) + math.floor(yy / 2)) % 2) == 0
    elseif mask == 5 then m = (((xx * yy) % 2) + ((xx * yy) % 3)) == 0
    elseif mask == 6 then m = ((((xx * yy) % 2) + ((xx * yy) % 3)) % 2) == 0
    elseif mask == 7 then m = ((((xx + yy) % 2) + ((xx * yy) % 3)) % 2) == 0
    end
    return m and (not b) or b
  end

  local x = n
  local y = n
  local dir = -1
  while x > 1 do
    if x == 7 then x = x - 1 end
    for i = 1, n do
      local yy = y
      for dx = 0, 1 do
        local xx = x - dx
        if not res[yy][xx] then
          local b = bit_at(bit_i)
          bit_i = bit_i + 1
          mat[yy][xx] = mask_bit(xx, yy, b)
        end
      end
      y = y + dir
      if y < 1 or y > n then
        y = y - dir
        dir = -dir
        break
      end
    end
    x = x - 2
  end
end

local function format_bits(ecc_level_bits, mask)
  local data = bor(lshift(ecc_level_bits, 3), mask)
  local rem = lshift(data, 10)
  local gen = 0x537
  for i = 14, 10, -1 do
    if band(rshift(rem, i), 1) ~= 0 then
      rem = bxor(rem, lshift(gen, (i - 10)))
    end
  end
  local bits = bxor(bor(lshift(data, 10), band(rem, 0x3FF)), 0x5412)
  return band(bits, 0x7FFF)
end

local function draw_format(mat, res, bits)
  local n = #mat
  local function bit_at(i) return band(rshift(bits, i), 1) ~= 0 end
  -- around top-left
  local coords1 = {
    {9,1},{9,2},{9,3},{9,4},{9,5},{9,6},{9,7},{9,8},
    {8,9},{7,9},{6,9},{5,9},{4,9},{3,9},{2,9},
  }
  for i = 0, 14 do
    local c = coords1[i + 1]
    set_module(mat, res, c[1], c[2], bit_at(i))
  end
  -- top-right + bottom-left
  local coords2 = {
    {n,9},{n-1,9},{n-2,9},{n-3,9},{n-4,9},{n-5,9},{n-6,9},{n-7,9},
    {9,n-6},{9,n-5},{9,n-4},{9,n-3},{9,n-2},{9,n-1},{9,n},
  }
  for i = 0, 14 do
    local c = coords2[i + 1]
    set_module(mat, res, c[1], c[2], bit_at(i))
  end
end

local function penalty_score(mat)
  local n = #mat
  local score = 0

  -- Rule 1: runs
  local function score_runs(line)
    local run_color = line[1]
    local run_len = 1
    for i = 2, #line do
      if line[i] == run_color then
        run_len = run_len + 1
      else
        if run_len >= 5 then score = score + (run_len - 2) end
        run_color = line[i]
        run_len = 1
      end
    end
    if run_len >= 5 then score = score + (run_len - 2) end
  end

  for y = 1, n do score_runs(mat[y]) end
  for x = 1, n do
    local col = {}
    for y = 1, n do col[y] = mat[y][x] end
    score_runs(col)
  end

  -- Rule 2: 2x2 blocks
  for y = 1, n - 1 do
    for x = 1, n - 1 do
      local c = mat[y][x]
      if mat[y][x+1] == c and mat[y+1][x] == c and mat[y+1][x+1] == c then
        score = score + 3
      end
    end
  end

  -- Rule 3: finder-like patterns in rows/cols
  local function has_pat(arr, i)
    -- 1 0 1 1 1 0 1 with 4 zeros either side (approx)
    if i + 10 > #arr then return false end
    local p = {true,false,true,true,true,false,true,false,false,false,false}
    for j = 0, 10 do
      if arr[i + j] ~= p[j + 1] then return false end
    end
    return true
  end
  for y = 1, n do
    local row = mat[y]
    for i = 1, n - 10 do
      if has_pat(row, i) then score = score + 40 end
    end
  end
  for x = 1, n do
    local col = {}
    for y = 1, n do col[y] = mat[y][x] end
    for i = 1, n - 10 do
      if has_pat(col, i) then score = score + 40 end
    end
  end

  -- Rule 4: balance
  local dark = 0
  for y = 1, n do
    for x = 1, n do
      if mat[y][x] then dark = dark + 1 end
    end
  end
  local total = n * n
  local k = math.floor(math.abs((dark * 100 / total) - 50) / 5)
  score = score + k * 10

  return score
end

-- ---- Public: encode ----
function M.encode_text(text)
  text = tostring(text)

  -- Pick smallest version that fits
  local bytes = { string.byte(text, 1, #text) }
  local ver = nil
  for v = 1, 6 do
    local cap = VERSIONS_L[v].data
    -- byte mode: 4(mode) + 8(len) + 8*len + terminator/pad => estimate worst-case
    local bits_needed = 4 + 8 + (#bytes * 8)
    local cw_needed = math.floor((bits_needed + 7) / 8)
    if cw_needed <= cap then
      ver = v
      break
    end
  end
  if not ver then
    error("QR text too long for supported versions (1..6)")
  end

  local spec = VERSIONS_L[ver]

  -- Build data codewords (byte mode)
  local bb = bb_new()
  bb_push_bits(bb, 0x4, 4) -- mode: byte
  bb_push_bits(bb, #bytes, 8) -- length (versions 1..9)
  for i = 1, #bytes do bb_push_bits(bb, bytes[i], 8) end
  -- terminator
  bb_push_bits(bb, 0, 4)
  -- pad to byte
  while (bb.len % 8) ~= 0 do bb_push_bits(bb, 0, 1) end
  local data_bytes = bb_to_bytes(bb)
  -- pad codewords
  local pad = { 0xEC, 0x11 }
  local pi = 1
  while #data_bytes < spec.data do
    data_bytes[#data_bytes + 1] = pad[pi]
    pi = 3 - pi
  end

  local ecc = rs_compute_ecc(data_bytes, spec.ecc)
  local all = {}
  for i = 1, #data_bytes do all[#all + 1] = data_bytes[i] end
  for i = 1, #ecc do all[#all + 1] = ecc[i] end

  -- Build base matrix
  local n = size_for_version(ver)
  local base, res = new_matrix(n)
  draw_finder(base, res, 1, 1)
  draw_finder(base, res, n - 7 + 1, 1)
  draw_finder(base, res, 1, n - 7 + 1)
  draw_timing(base, res)
  draw_dark_module(base, res, ver)

  -- Try all masks and pick best
  local best_mat, best_score, best_mask = nil, nil, 0
  for mask = 0, 7 do
    local mat, r2 = new_matrix(n)
    -- copy base + reservations
    for y = 1, n do
      for x = 1, n do
        mat[y][x] = base[y][x]
        r2[y][x] = res[y][x]
      end
    end
    place_data(mat, r2, all, mask)
    local fmt = format_bits(1, mask) -- ECC level L = 01
    draw_format(mat, r2, fmt)
    local s = penalty_score(mat)
    if not best_score or s < best_score then
      best_score = s
      best_mat = mat
      best_mask = mask
    end
  end

  -- Return best matrix
  return best_mat
end

-- ---- Public: ASCII renderer ----
function M.render_ascii(matrix, opts)
  opts = opts or {}
  local quiet = opts.quiet or 4
  local scale = opts.scale or 2 -- horizontal scale; vertical uses 1 line per module
  local on = opts.on or "█"
  local off = opts.off or " "

  local n = #matrix
  local lines = {}

  local function row_str(y)
    local out = {}
    -- quiet zone left
    out[#out + 1] = string.rep(off, quiet * scale)
    for x = 1, n do
      out[#out + 1] = string.rep(matrix[y][x] and on or off, scale)
    end
    out[#out + 1] = string.rep(off, quiet * scale)
    return table.concat(out)
  end

  local quiet_row = string.rep(off, (n + quiet * 2) * scale)
  for _ = 1, quiet do lines[#lines + 1] = quiet_row end
  for y = 1, n do lines[#lines + 1] = row_str(y) end
  for _ = 1, quiet do lines[#lines + 1] = quiet_row end
  return table.concat(lines, "\n")
end

-- ---- Public: Half-block ASCII renderer (reduces height ~2x) ----
-- Uses Unicode half blocks to combine 2 QR rows into 1 text row.
-- This helps fit on smaller KOReader screens.
function M.render_ascii_halfblock(matrix, opts)
  opts = opts or {}
  local quiet = opts.quiet or 2
  local scale = opts.scale or 1 -- horizontal scale only

  local n = #matrix
  local lines = {}

  local function at(x, y)
    -- x,y are 1..n, return false for quiet-zone/out-of-bounds
    if x < 1 or x > n or y < 1 or y > n then return false end
    return matrix[y][x] and true or false
  end

  local function cell(top, bot)
    if top and bot then return "█" end
    if top and not bot then return "▀" end
    if not top and bot then return "▄" end
    return " "
  end

  -- We render from y = 1-quiet to n+quiet, stepping by 2 rows.
  local y = 1 - quiet
  while y <= n + quiet do
    local out = {}
    for _ = 1, quiet * scale do out[#out + 1] = " " end
    for x = 1, n do
      local c = cell(at(x, y), at(x, y + 1))
      out[#out + 1] = string.rep(c, scale)
    end
    for _ = 1, quiet * scale do out[#out + 1] = " " end
    lines[#lines + 1] = table.concat(out)
    y = y + 2
  end

  return table.concat(lines, "\n")
end

return M


