-- Curva de ataques, andamento e grade. Não usa a API do Reaper.
-- As amostras entram já em mono; o tempo do envelope é o tempo da leitura.

local M = {}

M.SAMPLE_RATE = 11025

local MIN_INTERVAL = {
  guitar = 0.045,
  bass = 0.080,
}

local function smooth(values)
  local n = #values
  if n < 3 then
    return values
  end
  local out = {}
  out[1] = values[1]
  for i = 2, n - 1 do
    out[i] = (values[i - 1] + values[i] + values[i + 1]) / 3
  end
  out[n] = values[n]
  return out
end

local function compact(proc)
  if proc.start_i < 8192 then
    return
  end
  local newbuf = {}
  local n = 1
  for i = proc.start_i, proc.write_i - 1 do
    newbuf[n] = proc.buf[i]
    n = n + 1
  end
  proc.buf = newbuf
  proc.write_i = n
  proc.start_i = 1
end

function M.new_processor(sr, profile)
  local hop = math.max(1, math.floor(sr * 0.010 + 0.5))
  local win = math.max(hop + 1, math.floor(sr * 0.020 + 0.5))
  local alpha = nil
  if profile == "bass" then
    local cutoff = 250
    local dt = 1 / sr
    local rc = 1 / (2 * math.pi * cutoff)
    alpha = dt / (rc + dt)
  end
  return {
    sr = sr,
    profile = profile or "guitar",
    hop = hop,
    win = win,
    alpha = alpha,
    prev_x = 0,
    lp = 0,
    buf = {},
    start_i = 1,
    write_i = 1,
    prev_energy = 0,
    frames = {},
    primed = false,
  }
end

function M.push_samples(proc, samples)
  local n = #samples
  if n == 0 then
    return
  end

  local prev_x = proc.prev_x
  local lp = proc.lp
  local alpha = proc.alpha
  local bass = proc.profile == "bass"
  local buf = proc.buf
  local w = proc.write_i

  for i = 1, n do
    local x = samples[i]
    local y
    if bass then
      lp = lp + alpha * (x - lp)
      y = lp
    else
      y = x - 0.97 * prev_x
      prev_x = x
    end
    buf[w] = y
    w = w + 1
  end

  proc.prev_x = prev_x
  proc.lp = lp
  proc.write_i = w

  local win = proc.win
  local hop = proc.hop
  local start_i = proc.start_i
  local frames = proc.frames
  local prev_e = proc.prev_energy
  local primed = proc.primed

  while (w - start_i) >= win do
    local energy = 0
    local last = start_i + win - 1
    for i = start_i, last do
      local s = buf[i]
      energy = energy + s * s
    end
    energy = energy / win
    local flux = 0
    if primed then
      local d = energy - prev_e
      if d > 0 then
        flux = d
      end
    end
    frames[#frames + 1] = flux
    primed = true
    prev_e = energy
    local drop_until = start_i + hop
    for i = start_i, drop_until - 1 do
      buf[i] = nil
    end
    start_i = drop_until
  end

  proc.start_i = start_i
  proc.prev_energy = prev_e
  proc.primed = primed
  compact(proc)
end

function M.finish_envelope(proc)
  return {
    values = smooth(proc.frames),
    hop_sec = proc.hop / proc.sr,
  }
end

local function acf_at(values, mean, lag)
  local n = #values
  if lag < 1 or lag >= n then
    return 0
  end
  local sum = 0
  local count = n - lag
  for i = 1, count do
    sum = sum + (values[i] - mean) * (values[i + lag] - mean)
  end
  return sum / count
end

-- BPM no mesmo eixo de tempo do hop (segundos da leitura).
function M.estimate_tempo(values, hop_sec)
  local n = #values
  if n < 8 or not hop_sec or hop_sec <= 0 then
    return nil
  end

  local mean = 0
  for i = 1, n do
    mean = mean + values[i]
  end
  mean = mean / n

  local min_lag = math.max(1, math.floor((60 / 180) / hop_sec + 0.5))
  local max_lag = math.min(math.floor(n / 2) - 1, math.floor((60 / 60) / hop_sec + 0.5))
  if max_lag <= min_lag then
    return nil
  end

  local best_lag = min_lag
  local best = -math.huge
  for lag = min_lag, max_lag do
    local score = acf_at(values, mean, lag) + 0.5 * acf_at(values, mean, lag * 2)
    if score > best then
      best = score
      best_lag = lag
    end
  end

  if best <= 0 then
    return nil
  end
  return 60 / (best_lag * hop_sec)
end

-- Só troca o BPM quando o projeto está perto do dobro ou da metade.
function M.correct_octave(bpm, project_bpm)
  if not bpm then
    return nil
  end
  if not project_bpm or project_bpm <= 0 then
    return bpm
  end
  local ratio = bpm / project_bpm
  if math.abs(ratio - 2) <= 0.08 or math.abs(ratio - 0.5) <= 0.08 then
    return project_bpm
  end
  return bpm
end

function M.resolve_bpm(detected, project_bpm, manual_bpm)
  if type(manual_bpm) == "number" and manual_bpm >= 40 then
    return manual_bpm
  end
  return M.correct_octave(detected, project_bpm)
end

local function median_sorted(values)
  local n = #values
  if n == 0 then
    return 0
  end
  local tmp = {}
  for i = 1, n do
    tmp[i] = values[i]
  end
  table.sort(tmp)
  return tmp[math.floor((n + 1) / 2)]
end

local function median_around(values, index, radius)
  local tmp = {}
  local lo = math.max(1, index - radius)
  local hi = math.min(#values, index + radius)
  for i = lo, hi do
    tmp[#tmp + 1] = values[i]
  end
  table.sort(tmp)
  return tmp[math.floor((#tmp + 1) / 2)] or 0
end

-- Tempos do pulso, no mesmo eixo do hop. O período pode andar ±10%.
function M.track_beats(values, hop_sec, bpm)
  local n = #values
  if n < 4 or not hop_sec or hop_sec <= 0 or not bpm or bpm < 40 or bpm > 280 then
    return {}
  end

  local period = 60 / bpm
  local period_frames = period / hop_sec
  if period_frames < 2 then
    return {}
  end

  local p = math.max(2, math.floor(period_frames + 0.5))
  local best_off = 0
  local best_score = -math.huge
  for offset = 0, p - 1 do
    local score = 0
    local i = offset + 1
    while i <= n do
      score = score + values[i]
      i = i + p
    end
    if score > best_score then
      best_score = score
      best_off = offset
    end
  end

  local med = median_sorted(values)
  local peak = 0
  for i = 1, n do
    if values[i] > peak then
      peak = values[i]
    end
  end
  local thresh = math.max(med * 1.2, peak * 0.05)

  local beats = {}
  local t = best_off * hop_sec
  local duration = (n - 1) * hop_sec
  local guard = 0
  while t <= duration + 1e-9 and guard < n + 2 do
    guard = guard + 1
    beats[#beats + 1] = t

    local expected = t + period
    local lo = math.max(1, math.floor((t + period * 0.90) / hop_sec) + 1)
    local hi = math.min(n, math.floor((t + period * 1.10) / hop_sec) + 1)
    local best_i = nil
    local best_dist = math.huge
    local best_v = -math.huge
    for i = lo, hi do
      if values[i] >= thresh then
        local time = (i - 1) * hop_sec
        local dist = math.abs(time - expected)
        local closer = dist < best_dist - hop_sec * 0.25
        local tie = math.abs(dist - best_dist) <= hop_sec * 0.25 and values[i] > best_v
        if closer or tie then
          best_i = i
          best_dist = dist
          best_v = values[i]
        end
      end
    end

    if best_i then
      t = (best_i - 1) * hop_sec
    else
      t = t + period
    end
    if t <= beats[#beats] + hop_sec then
      t = beats[#beats] + period
    end
  end

  return beats
end

-- O instante é a subida do pico (20% da altura), não o meio do transitório.
function M.detect_onsets(values, hop_sec, profile)
  local n = #values
  if n < 3 or not hop_sec or hop_sec <= 0 then
    return {}
  end

  local min_interval = MIN_INTERVAL[profile] or MIN_INTERVAL.guitar
  local min_dist = math.max(1, math.floor(min_interval / hop_sec + 0.5))

  local peak = 0
  for i = 1, n do
    if values[i] > peak then
      peak = values[i]
    end
  end
  if peak < 1e-8 then
    return {}
  end
  local floor_v = peak * 0.03

  local onsets = {}
  local last_peak = -100000
  for i = 2, n - 1 do
    local v = values[i]
    if v >= values[i - 1] and v > values[i + 1] and v >= floor_v and (i - last_peak) >= min_dist then
      local med = median_around(values, i, 8)
      if v > med * 1.5 then
        local level = v * 0.2
        local limit = math.max(1, i - min_dist)
        local j = i
        while j > limit and values[j] > level do
          j = j - 1
        end
        onsets[#onsets + 1] = (j - 1) * hop_sec
        last_peak = i
      end
    end
  end

  return onsets
end

return M
