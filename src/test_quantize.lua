-- @description autoQuantize: testes da matemática (não altera o projeto)
-- @version 1.0
-- Casos sem áudio de projeto. No Reaper: Actions > Load e escolha este arquivo.
-- Fora do Reaper, se houver um interpretador: lua src/test_quantize.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local dir = src:match("^@?(.*[\\/])")
  if dir and dir ~= "" then
    return dir
  end
  return ""
end

local dir = script_dir()
local analyze = dofile(dir .. "analyze.lua")
local quantize = dofile(dir .. "quantize.lua")
dofile(dir .. "apply.lua")

local fails = 0

local function check(name, cond, detail)
  if cond then
    print("ok  " .. name)
  else
    fails = fails + 1
    print("FAIL " .. name .. (detail and (" — " .. detail) or ""))
  end
end

local function near(a, b, tol)
  return math.abs(a - b) <= tol
end

local function base_item(extra)
  local opts = {
    division = "1/4",
    strength = 1,
    window = 0.25,
    overlap_start = 0,
    overlap_end = 2,
    item_pos = 0,
    item_len = 2,
    startoffs = 0,
    playrate = 1,
    beats = { 0, 0.5, 1.0, 1.5, 2.0 },
    onsets = {},
  }
  for k, v in pairs(extra or {}) do
    opts[k] = v
  end
  return opts
end

do
  local result = quantize.plan(base_item({
    onsets = { { time = 0.52, srcpos = 0.52 } },
    overlap_end = 2,
  }))
  local onset = result.onsets[1]
  check("nota atrasada cola no tempo", onset and near(onset.new_time, 0.5, 1e-4), onset and tostring(onset.new_time))
  check("nota atrasada marcada como movida", onset and onset.moved)
  check("nota atrasada sem limite de esticamento", onset and not onset.limited)
end

do
  local result = quantize.plan(base_item({
    onsets = { { time = 0.52, srcpos = 0.52 } },
    strength = 0.5,
  }))
  local onset = result.onsets[1]
  check("força 50% anda metade do caminho", onset and near(onset.new_time, 0.51, 1e-4), onset and tostring(onset.new_time))
end

do
  local result = quantize.plan(base_item({
    onsets = { { time = 0.70, srcpos = 0.70 } },
  }))
  local onset = result.onsets[1]
  check("nota fora da janela fica no lugar", onset and near(onset.new_time, 0.70, 1e-4) and not onset.moved, onset and tostring(onset.new_time))
end

do
  local result = quantize.plan(base_item({
    onsets = {
      { time = 0.49, srcpos = 0.49 },
      { time = 0.51, srcpos = 0.51 },
    },
  }))
  local a, b = result.onsets[1], result.onsets[2]
  local ordered = a and b and a.new_time < b.new_time
  local gap = a and b and (b.new_time - a.new_time) or 0
  check("dois ataques no mesmo ponto continuam em ordem", ordered and gap >= 0.001 - 1e-6, a and b and string.format("%.6f / %.6f", a.new_time, b.new_time))
  check("os dois ficam perto do tempo", a and b and near(a.new_time, 0.5, 0.02) and near(b.new_time, 0.5, 0.02))
end

do
  local result = quantize.plan(base_item({
    onsets = { { time = 1.0, srcpos = 1.0 } },
    beats = { 0.4, 2.0 },
    window = 0.5,
    overlap_end = 2,
    item_len = 2,
  }))
  local onset = result.onsets[1]
  local new_time = onset and onset.new_time or -1
  local rate = new_time > 0 and (1.0 / new_time) or 99
  check("esticamento acima de 1,5× é limitado", onset and onset.limited and new_time < 1.0 - 1e-3, onset and tostring(new_time))
  check("o trecho limitado não passa de 1,5×", rate <= 1.5 + 1e-4, string.format("rate %.4f pos %.4f", rate, new_time))
  check("o ataque ainda anda em direção à grade", new_time >= (1 / 1.5) - 1e-3 and new_time < 0.9)
end

do
  local result = quantize.plan(base_item({
    onsets = { { time = 1.6, srcpos = 1.6 } },
    overlap_start = 0,
    overlap_end = 1.0,
    item_len = 2,
  }))
  local onset = result.onsets[1]
  check("fora da região comum o áudio não se move", onset and near(onset.new_time, 1.6, 1e-4) and not onset.moved)
end

do
  local env = {}
  for i = 1, 400 do
    env[i] = 0
  end
  for i = 1, 400, 50 do
    env[i] = 1
  end
  local bpm = analyze.estimate_tempo(env, 0.01)
  check("pulso de 120 BPM é encontrado", bpm and near(bpm, 120, 3), bpm and tostring(bpm))
  check("oitava dobra volta para o BPM do projeto", near(analyze.correct_octave(60, 120), 120, 1e-6))
  check("oitava metade volta para o BPM do projeto", near(analyze.correct_octave(240, 120), 120, 1e-6) or near(analyze.correct_octave(120 * 2, 120), 120, 1e-6))
  check("BPM diferente do dobro não é trocado", near(analyze.correct_octave(100, 128), 100, 1e-6))
  check("BPM manual substitui o detectado", near(analyze.resolve_bpm(100, 128, 92), 92, 1e-6))
  check("BPM manual 0 usa o detectado", near(analyze.resolve_bpm(100, 90, 0), 100, 1e-6))

  local beats = analyze.track_beats(env, 0.01, 120)
  local function has_beat(t)
    for _, b in ipairs(beats) do
      if near(b, t, 0.02) then
        return true
      end
    end
    return false
  end
  check("a grade cai nos cliques", #beats >= 4 and has_beat(0) and has_beat(0.5) and has_beat(1.0) and has_beat(1.5), table.concat(beats, ", "))
end

do
  local env = {}
  for i = 1, 400 do
    env[i] = 0
  end
  for i = 10, 400, 5 do
    env[i] = 1
  end
  local guitar = analyze.detect_onsets(env, 0.01, "guitar")
  local bass = analyze.detect_onsets(env, 0.01, "bass")
  check("baixo ignora ataques mais juntos que a guitarra", #guitar > #bass and #bass > 0, string.format("guitarra %d baixo %d", #guitar, #bass))
end

do
  local proc = analyze.new_processor(analyze.SAMPLE_RATE, "guitar")
  local samples = {}
  for i = 1, analyze.SAMPLE_RATE do
    samples[i] = 0
  end
  for i = 5512, 5700 do
    samples[i] = 0.9
  end
  analyze.push_samples(proc, samples)
  local env = analyze.finish_envelope(proc)
  local onsets = analyze.detect_onsets(env.values, env.hop_sec, "guitar")
  local found = false
  for _, t in ipairs(onsets) do
    if near(t, 0.50, 0.04) then
      found = true
    end
  end
  check("um ataque de guitarra aparece na subida", found, table.concat(onsets, ", "))
end

local function report()
  local in_reaper = type(reaper) == "table" and type(reaper.MB) == "function"
  if fails > 0 then
    local msg = string.format("%d teste(s) falharam. Os detalhes estão no console do Reaper.", fails)
    print(msg)
    if in_reaper then
      reaper.MB(msg, "autoQuantize testes", 0)
    else
      os.exit(1)
    end
    return
  end
  print("todos os testes passaram")
  if in_reaper then
    reaper.MB("Todos os testes passaram. O projeto não foi alterado.", "autoQuantize testes", 0)
  end
end

report()
