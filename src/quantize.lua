-- Decide para onde cada ataque vai. Não usa a API do Reaper.
-- A grade vem dos tempos da música original. Força, janela e o
-- limite de 1,5× em relação ao playrate atual seguram o resultado.

local M = {}

local DIVISIONS = {
  ["1/4"] = 1,
  ["1/8"] = 2,
  ["1/16"] = 4,
  ["1/8T"] = 3,
}

local MIN_GAP = 0.001
local MAX_RATE = 1.5

local function clamp(x, lo, hi)
  if lo > hi then
    lo, hi = hi, lo
  end
  if x < lo then
    return lo
  end
  if x > hi then
    return hi
  end
  return x
end

function M.build_grid(beats, division)
  local subdiv = DIVISIONS[division] or 2
  local grid = {}
  local n = #beats
  if n == 0 then
    return grid
  end
  if n == 1 then
    grid[1] = beats[1]
    return grid
  end
  for i = 1, n - 1 do
    local a = beats[i]
    local step = (beats[i + 1] - a) / subdiv
    for k = 0, subdiv - 1 do
      grid[#grid + 1] = a + k * step
    end
  end
  grid[#grid + 1] = beats[n]
  return grid
end

local function nearest_grid(grid, time)
  local n = #grid
  if n == 0 then
    return nil, nil
  end
  if time <= grid[1] then
    return 1, grid[1]
  end
  if time >= grid[n] then
    return n, grid[n]
  end
  local lo, hi = 1, n
  while hi - lo > 1 do
    local mid = math.floor((lo + hi) / 2)
    if grid[mid] <= time then
      lo = mid
    else
      hi = mid
    end
  end
  if (time - grid[lo]) <= (grid[hi] - time) then
    return lo, grid[lo]
  end
  return hi, grid[hi]
end

local function spacing_at(grid, idx)
  local n = #grid
  if n < 2 or not idx then
    return nil
  end
  if idx <= 1 then
    return grid[2] - grid[1]
  end
  if idx >= n then
    return grid[n] - grid[n - 1]
  end
  return math.min(grid[idx] - grid[idx - 1], grid[idx + 1] - grid[idx])
end

-- play_delta em relação ao trecho anterior, já convertido pelo playrate.
local function bounds_after(prev_pos, prev_src, src, playrate, max_rate)
  local src_delta = src - prev_src
  if src_delta < 1e-6 then
    local p = prev_pos + MIN_GAP
    return p, p
  end
  local min_play = src_delta / (playrate * max_rate)
  local max_play = src_delta * max_rate / playrate
  if min_play < MIN_GAP then
    min_play = MIN_GAP
  end
  if max_play < min_play then
    max_play = min_play
  end
  return prev_pos + min_play, prev_pos + max_play
end

local function bounds_before(next_pos, next_src, src, playrate, max_rate)
  local src_delta = next_src - src
  if src_delta < 1e-6 then
    local p = next_pos - MIN_GAP
    return p, p
  end
  local min_play = src_delta / (playrate * max_rate)
  local max_play = src_delta * max_rate / playrate
  if min_play < MIN_GAP then
    min_play = MIN_GAP
  end
  if max_play < min_play then
    max_play = min_play
  end
  return next_pos - max_play, next_pos - min_play
end

local function separate(markers)
  local i = 2
  local n = #markers
  while i < n do
    if markers[i].fixed then
      i = i + 1
    else
      local j = i
      while j + 1 < n
        and not markers[j + 1].fixed
        and math.abs(markers[j + 1].desired - markers[i].desired) < 0.0005 do
        j = j + 1
      end
      if j > i then
        local count = j - i + 1
        local mid = markers[i].desired
        local span = (count - 1) * MIN_GAP
        local left = mid - span / 2
        for k = 0, count - 1 do
          local p = left + k * MIN_GAP
          markers[i + k].desired = p
          markers[i + k].pos = p
        end
      end
      i = j + 1
    end
  end
end

local function enforce(markers, playrate, max_rate)
  local n = #markers
  for _ = 1, 6 do
    for i = 1, n do
      if markers[i].fixed then
        markers[i].pos = markers[i].orig_pos
      end
    end
    for i = 2, n do
      if not markers[i].fixed then
        local lo, hi = bounds_after(markers[i - 1].pos, markers[i - 1].srcpos, markers[i].srcpos, playrate, max_rate)
        markers[i].pos = clamp(markers[i].pos, lo, hi)
      end
    end
    for i = n - 1, 1, -1 do
      if not markers[i].fixed then
        local lo, hi = bounds_before(markers[i + 1].pos, markers[i + 1].srcpos, markers[i].srcpos, playrate, max_rate)
        markers[i].pos = clamp(markers[i].pos, lo, hi)
      end
    end
  end
end

local function keep_order(markers)
  local n = #markers
  for _ = 1, n do
    local changed = false
    for i = 2, n do
      if markers[i].pos < markers[i - 1].pos + MIN_GAP then
        if not markers[i].fixed then
          markers[i].pos = markers[i - 1].pos + MIN_GAP
          changed = true
        elseif not markers[i - 1].fixed then
          markers[i - 1].pos = markers[i].pos - MIN_GAP
          changed = true
        end
      end
    end
    if not changed then
      break
    end
  end
end

local function empty_stats()
  return {
    detected = 0,
    overlap = 0,
    moved = 0,
    mean_ms = 0,
    max_ms = 0,
    limited = 0,
  }
end

function M.plan(opts)
  opts = opts or {}
  local playrate = opts.playrate
  if not playrate or playrate <= 0 then
    playrate = 1
  end
  local max_rate = opts.max_rate or MAX_RATE
  local strength = opts.strength or 1
  if strength < 0 then
    strength = 0
  elseif strength > 1 then
    strength = 1
  end
  local window = opts.window or 0.25
  local item_pos = opts.item_pos or 0
  local item_len = opts.item_len or 0
  local startoffs = opts.startoffs or 0
  local overlap_start = opts.overlap_start or -math.huge
  local overlap_end = opts.overlap_end or math.huge

  local stats = empty_stats()
  if item_len <= 0 then
    return { markers = {}, onsets = {}, stats = stats, grid = {} }
  end

  local grid = M.build_grid(opts.beats or {}, opts.division or "1/8")

  local src = {}
  for i, onset in ipairs(opts.onsets or {}) do
    src[i] = onset
  end
  table.sort(src, function(a, b)
    return a.time < b.time
  end)

  local markers = {
    {
      pos = 0,
      orig_pos = 0,
      desired = 0,
      pure_pos = 0,
      srcpos = startoffs,
      fixed = true,
      kind = "anchor",
    },
  }

  stats.detected = #src

  for _, onset in ipairs(src) do
    local time = onset.time
    local orig_pos = time - item_pos
    if orig_pos > 0 and orig_pos < item_len then
      local srcpos = onset.srcpos
      if not srcpos then
        srcpos = startoffs + orig_pos * playrate
      end
      local inside = time >= overlap_start and time <= overlap_end
      if inside then
        stats.overlap = stats.overlap + 1
      end

      local desired = orig_pos
      local eligible = false
      if inside and #grid > 0 then
        local idx, gtime = nearest_grid(grid, time)
        local step = spacing_at(grid, idx)
        local max_move = (step or 0) * window
        local dist = gtime - time
        if math.abs(dist) <= max_move + 1e-9 then
          desired = (time + dist * strength) - item_pos
          eligible = math.abs(desired - orig_pos) >= 0.0005
        end
      end

      markers[#markers + 1] = {
        pos = clamp(desired, MIN_GAP, item_len - MIN_GAP),
        orig_pos = orig_pos,
        desired = clamp(desired, MIN_GAP, item_len - MIN_GAP),
        pure_pos = desired,
        srcpos = srcpos,
        fixed = not eligible,
        kind = "onset",
        time = time,
        inside = inside,
      }
    end
  end

  markers[#markers + 1] = {
    pos = item_len,
    orig_pos = item_len,
    desired = item_len,
    pure_pos = item_len,
    srcpos = startoffs + item_len * playrate,
    fixed = true,
    kind = "anchor",
  }

  for i = 2, #markers do
    if markers[i].srcpos <= markers[i - 1].srcpos then
      markers[i].srcpos = markers[i - 1].srcpos + 0.0001
    end
  end

  separate(markers)
  for _ = 1, 4 do
    enforce(markers, playrate, max_rate)
    keep_order(markers)
  end
  enforce(markers, playrate, max_rate)

  local out_markers = {}
  local out_onsets = {}
  local sum_ms = 0

  for _, marker in ipairs(markers) do
    out_markers[#out_markers + 1] = {
      pos = marker.pos,
      srcpos = marker.srcpos,
      kind = marker.kind,
    }
    if marker.kind == "onset" then
      local new_time = item_pos + marker.pos
      local shift_ms = math.abs(marker.pos - marker.orig_pos) * 1000
      local moved = shift_ms >= 0.5
      local limited = (not marker.fixed) and math.abs(marker.pos - marker.pure_pos) > 0.0005
      if marker.inside then
        if moved then
          stats.moved = stats.moved + 1
          sum_ms = sum_ms + shift_ms
        end
        if shift_ms > stats.max_ms then
          stats.max_ms = shift_ms
        end
        if limited then
          stats.limited = stats.limited + 1
        end
      end
      out_onsets[#out_onsets + 1] = {
        time = marker.time,
        new_time = new_time,
        srcpos = marker.srcpos,
        pos = marker.pos,
        moved = moved and marker.inside or false,
        limited = limited and marker.inside or false,
        inside = marker.inside,
      }
    end
  end

  if stats.moved > 0 then
    stats.mean_ms = sum_ms / stats.moved
  end

  return {
    markers = out_markers,
    onsets = out_onsets,
    stats = stats,
    grid = grid,
  }
end

return M
