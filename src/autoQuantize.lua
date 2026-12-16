-- @description autoQuantize: alinha guitarra ou baixo ao tempo da música original
-- @version 1.0
-- Janela do Reaper. A música original só marca o tempo; o instrumento é que se move.

local function script_dir()
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  return src:match("^(.*[\\/])") or ""
end

local function load_module(name)
  local ok, mod = pcall(dofile, script_dir() .. name)
  if not ok then
    reaper.MB("Não foi possível carregar " .. name .. "\n\n" .. tostring(mod), "autoQuantize", 0)
    return nil
  end
  return mod
end

if not reaper.ImGui_CreateContext then
  reaper.MB(
    "O autoQuantize precisa da extensão ReaImGui.\n\nInstale pelo ReaPack, no repositório ReaTeam Extensions, o pacote ReaImGui.\nDepois rode este script de novo.",
    "autoQuantize",
    0
  )
  return
end

local analyze = load_module("analyze.lua")
local quantize = load_module("quantize.lua")
local apply = load_module("apply.lua")
if not analyze or not quantize or not apply then
  return
end

local SR = analyze.SAMPLE_RATE
local BLOCK_SEC = 2

local DIVS = {
  { id = "1/4", label = "1/4 (semínima)" },
  { id = "1/8", label = "1/8 (colcheia)" },
  { id = "1/16", label = "1/16 (semicolcheia)" },
  { id = "1/8T", label = "1/8T (tercina)" },
}

local state = {
  ref_guid = nil,
  ref_label = "Nenhuma",
  tgt_guid = nil,
  tgt_label = "Nenhum",
  all_items = false,
  mode = "stretch",
  profile = "guitar",
  division = "1/8",
  strength = 100,
  window = 25,
  manual_bpm = 0,
  analysis = nil,
  results = nil,
  beats = nil,
  stats = nil,
  heard_bpm = nil,
  message = "Escolha a música original e o instrumento.",
  block_apply = true,
  dirty = false,
  progress = 0,
  progress_label = "",
  job = nil,
}

local ctx
local alive = true

local function const(name)
  local v = reaper[name]
  if type(v) == "function" then
    local ok, res = pcall(v)
    if ok and type(res) == "number" then
      return res
    end
  elseif type(v) == "number" then
    return v
  end
  return nil
end

local function set_button(on)
  if not reaper.get_action_context or not reaper.SetToggleCommandState then
    return
  end
  local ok, _, _, sec, cmd = pcall(reaper.get_action_context)
  if ok and sec and cmd then
    reaper.SetToggleCommandState(sec, cmd, on and 1 or 0)
    reaper.RefreshToolbar2(sec, cmd)
  end
end

local function close_reader(reader)
  if reader and reader.accessor then
    reaper.DestroyAudioAccessor(reader.accessor)
    reader.accessor = nil
  end
end

local function cancel_job()
  if state.job then
    close_reader(state.job.reader)
    state.job = nil
  end
  state.progress = 0
  state.progress_label = ""
end

local function clear_analysis()
  cancel_job()
  state.analysis = nil
  state.results = nil
  state.beats = nil
  state.stats = nil
  state.heard_bpm = nil
  state.block_apply = true
  state.dirty = false
end

local function shutdown()
  if not alive then
    return
  end
  alive = false
  cancel_job()
  set_button(false)
  if ctx then
    reaper.ImGui_DestroyContext(ctx)
    ctx = nil
  end
end

local function source_type(src)
  local a, b = reaper.GetMediaSourceType(src, "")
  if type(b) == "string" and b ~= "" then
    return b
  end
  if type(a) == "string" then
    return a
  end
  return ""
end

local function source_length(src)
  local a = reaper.GetMediaSourceLength(src, false)
  if type(a) == "number" then
    return a
  end
  return nil
end

local function guid_of(item)
  local a, b = reaper.GetSetMediaItemInfo_String(item, "GUID", "", false)
  if type(b) == "string" and b ~= "" then
    return b
  end
  if type(a) == "string" and a ~= "" then
    return a
  end
  return nil
end

local function find_item(guid)
  if not guid or guid == "" then
    return nil
  end
  local count = reaper.CountMediaItems(0)
  for i = 0, count - 1 do
    local item = reaper.GetMediaItem(0, i)
    if guid_of(item) == guid then
      return item
    end
  end
  return nil
end

local function item_label(item)
  local take_name = ""
  local take = reaper.GetActiveTake(item)
  if take then
    local _, name = reaper.GetSetMediaItemTakeInfo_String(take, "P_NAME", "", false)
    take_name = name or ""
  end
  local track_name = ""
  local track = reaper.GetMediaItem_Track(item)
  if track then
    local _, name = reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "", false)
    track_name = name or ""
  end
  if take_name == "" then
    take_name = "item"
  end
  if track_name == "" then
    track_name = "faixa"
  end
  local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  return string.format("%s — %s (%.2f s)", track_name, take_name, pos)
end

local function snapshot(item)
  if not item then
    return nil, "Selecione um item de áudio na timeline."
  end
  local take = reaper.GetActiveTake(item)
  if not take then
    return nil, "O item não tem take de áudio."
  end
  if reaper.TakeIsMIDI and reaper.TakeIsMIDI(take) then
    return nil, "Item MIDI é ignorado. Escolha um item de áudio."
  end
  local src = reaper.GetMediaItemTake_Source(take)
  if not src then
    return nil, "O item não tem áudio."
  end
  local kind = source_type(src)
  if kind == "MIDI" or kind == "MIDIPOOL" then
    return nil, "Item MIDI é ignorado. Escolha um item de áudio."
  end
  local playrate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
  if not playrate or playrate <= 0 then
    return nil, "Item invertido não é suportado."
  end
  local guid = guid_of(item)
  if not guid then
    return nil, "Não foi possível identificar o item."
  end
  local channels = reaper.GetMediaSourceNumChannels(src) or 1
  if channels < 1 then
    channels = 1
  elseif channels > 2 then
    channels = 2
  end
  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
  local startoffs = reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS")
  return {
    item = item,
    guid = guid,
    label = item_label(item),
    playrate = playrate,
    channels = channels,
    item_pos = item_pos,
    item_len = item_len,
    startoffs = startoffs,
    src_span = item_len * playrate,
  }
end

local function capture_selected()
  return snapshot(reaper.GetSelectedMediaItem(0, 0))
end

local function near_len(a, b)
  if not a or not b or b <= 0 then
    return false
  end
  return math.abs(a - b) / b < 0.08
end

local function mapping_for(info, accessor, source_len)
  local acc_start = reaper.GetAudioAccessorStartTime(accessor)
  local acc_end = reaper.GetAudioAccessorEndTime(accessor)
  local acc_len = acc_end - acc_start
  local looks_like_source = source_len and source_len > 0
    and (near_len(acc_len, source_len) or near_len(acc_end, source_len))
  local use_item = (not looks_like_source) and near_len(acc_len, info.item_len) and not near_len(acc_len, info.src_span)

  if use_item then
    local read_start = math.max(acc_start, 0)
    local read_end = math.min(acc_end, info.item_len)
    if read_end <= read_start then
      read_start, read_end = acc_start, acc_end
    end
    return {
      read_start = read_start,
      read_end = read_end,
      project_origin = info.item_pos + (read_start - acc_start),
      project_per_read = 1,
      src_origin = info.startoffs + (read_start - acc_start) * info.playrate,
      src_per_read = info.playrate,
    }
  end

  local read_start = math.max(info.startoffs, acc_start)
  local read_end = math.min(info.startoffs + info.src_span, acc_end)
  if read_end <= read_start then
    read_start = acc_start
    read_end = acc_end
  end
  return {
    read_start = read_start,
    read_end = read_end,
    project_origin = info.item_pos + (read_start - info.startoffs) / info.playrate,
    project_per_read = 1 / info.playrate,
    src_origin = read_start,
    src_per_read = 1,
  }
end

local function begin_read(info, profile)
  local item = find_item(info.guid)
  if not item then
    return nil, "O item não está mais no projeto."
  end
  info.item = item
  local take = reaper.GetActiveTake(item)
  if not take then
    return nil, "O item não tem take de áudio."
  end
  local src = reaper.GetMediaItemTake_Source(take)
  local accessor = reaper.CreateTakeAudioAccessor(take)
  if not accessor then
    return nil, "Não foi possível ler o áudio do item."
  end
  local map = mapping_for(info, accessor, src and source_length(src) or nil)
  if map.read_end - map.read_start < 0.05 then
    reaper.DestroyAudioAccessor(accessor)
    return nil, "O item não tem áudio suficiente para analisar."
  end
  map.accessor = accessor
  map.channels = info.channels
  map.cursor = map.read_start
  map.buf = nil
  map.buf_n = 0
  return map
end

local function pull_block(reader)
  local remain = reader.read_end - reader.cursor
  if remain <= 0.0005 then
    return nil, 0
  end
  local n = math.floor(math.min(BLOCK_SEC, remain) * SR + 0.5)
  local max_n = math.floor(remain * SR + 0.5)
  if n > max_n then
    n = max_n
  end
  if n < 1 then
    return nil, 0
  end
  local ch = reader.channels
  local need = n * ch
  if not reader.buf or reader.buf_n < need then
    reader.buf = reaper.new_array(need)
    reader.buf_n = need
  end
  local ret = reaper.GetAudioAccessorSamples(reader.accessor, SR, ch, reader.cursor, n, reader.buf)
  if ret < 0 then
    return nil, -1
  end
  local mono = {}
  if ch == 1 then
    for i = 1, n do
      mono[i] = reader.buf[i] or 0
    end
  else
    for i = 1, n do
      local base = (i - 1) * ch
      mono[i] = 0.5 * ((reader.buf[base + 1] or 0) + (reader.buf[base + 2] or 0))
    end
  end
  reader.cursor = reader.cursor + (n / SR)
  return mono, n / SR
end

local function project_bpm()
  if reaper.GetProjectTimeSignature2 then
    local bpm = reaper.GetProjectTimeSignature2(0)
    if type(bpm) == "number" and bpm > 0 then
      return bpm
    end
  end
  if reaper.Master_GetTempo then
    local bpm = reaper.Master_GetTempo()
    if type(bpm) == "number" and bpm > 0 then
      return bpm
    end
  end
  return nil
end

local function aggregate(results)
  local total = {
    detected = 0,
    overlap = 0,
    moved = 0,
    limited = 0,
    mean_ms = 0,
    max_ms = 0,
  }
  local sum = 0
  for _, entry in ipairs(results or {}) do
    local s = entry.plan.stats
    total.detected = total.detected + s.detected
    total.overlap = total.overlap + s.overlap
    total.moved = total.moved + s.moved
    total.limited = total.limited + s.limited
    sum = sum + s.mean_ms * s.moved
    if s.max_ms > total.max_ms then
      total.max_ms = s.max_ms
    end
  end
  if total.moved > 0 then
    total.mean_ms = sum / total.moved
  end
  return total
end

local function refresh_plan()
  state.dirty = false
  local analysis = state.analysis
  if not analysis then
    return
  end

  local heard = analyze.resolve_bpm(analysis.detected_bpm, analysis.project_bpm, state.manual_bpm)
  state.heard_bpm = heard
  if not heard then
    state.beats = {}
    state.results = {}
    state.stats = nil
    state.block_apply = true
    state.message = "Não deu para achar o tempo da música original. Informe o BPM manual."
    return
  end

  local ref = analysis.ref
  local bpm_read = heard * ref.project_per_read
  local read_beats = analyze.track_beats(ref.env.values, ref.env.hop_sec, bpm_read)
  local beats = {}
  for i, rt in ipairs(read_beats) do
    beats[i] = ref.project_origin + rt * ref.project_per_read
  end
  state.beats = beats

  local results = {}
  for _, tgt in ipairs(analysis.targets) do
    results[#results + 1] = {
      guid = tgt.guid,
      label = tgt.label,
      plan = quantize.plan({
        onsets = tgt.onsets,
        beats = beats,
        division = state.division,
        strength = state.strength / 100,
        window = state.window / 100,
        overlap_start = tgt.overlap_start,
        overlap_end = tgt.overlap_end,
        item_pos = tgt.item_pos,
        item_len = tgt.item_len,
        startoffs = tgt.startoffs,
        playrate = tgt.playrate,
      }),
    }
  end
  state.results = results
  local stats = aggregate(results)
  state.stats = stats

  if #beats < 2 then
    state.block_apply = true
    state.message = "Não deu para montar a grade. Ajuste o BPM manual."
  elseif stats.overlap < 2 then
    state.block_apply = true
    state.message = "Quase não há ataques do instrumento na região em comum com a música original."
  elseif stats.moved < 1 then
    state.block_apply = true
    if stats.limited > 0 then
      state.message = "O limite de 1,5× impediu mover os ataques. Eles estão longe demais da grade."
    else
      state.message = "Nenhum ataque dentro da janela. Aumente a janela ou a força."
    end
  else
    state.block_apply = false
    if stats.limited > 0 then
      state.message = string.format(
        "%d ataques foram limitados para não passar de 1,5× de esticamento.",
        stats.limited
      )
    else
      state.message = "Análise pronta."
    end
  end
end

local function finish_reference(job)
  local reader = job.reader
  job.ref_record = {
    env = analyze.finish_envelope(job.processor),
    project_origin = reader.project_origin,
    project_per_read = reader.project_per_read,
    src_origin = reader.src_origin,
    src_per_read = reader.src_per_read,
  }
  close_reader(reader)
  job.reader = nil
  job.processor = nil
  job.phase = "tgt"
  job.tgt_index = 1
end

local function finish_target(job)
  local reader = job.reader
  local env = analyze.finish_envelope(job.processor)
  local read_times = analyze.detect_onsets(env.values, env.hop_sec, state.profile)
  local info = job.targets[job.tgt_index]
  local onsets = {}
  for _, rt in ipairs(read_times) do
    onsets[#onsets + 1] = {
      time = reader.project_origin + rt * reader.project_per_read,
      srcpos = reader.src_origin + rt * reader.src_per_read,
    }
  end
  job.finished[#job.finished + 1] = {
    guid = info.guid,
    label = info.label,
    onsets = onsets,
    overlap_start = info.overlap_start,
    overlap_end = info.overlap_end,
    item_pos = info.item_pos,
    item_len = info.item_len,
    startoffs = info.startoffs,
    playrate = info.playrate,
  }
  close_reader(reader)
  job.reader = nil
  job.processor = nil
  job.tgt_index = job.tgt_index + 1
end

local function open_phase(job)
  local info
  local profile
  if job.phase == "ref" then
    info = job.ref_info
    profile = "reference"
    state.progress_label = "Lendo a música original"
  else
    info = job.targets[job.tgt_index]
    if not info then
      job.phase = "calc"
      return true
    end
    profile = state.profile
    if #job.targets > 1 then
      state.progress_label = string.format("Lendo o instrumento (%d/%d)", job.tgt_index, #job.targets)
    else
      state.progress_label = "Lendo o instrumento"
    end
  end

  local reader, err = begin_read(info, profile)
  if not reader then
    return false, err
  end
  job.reader = reader
  job.processor = analyze.new_processor(SR, profile)
  return true
end

local function finish_job(job)
  local ref = job.ref_record
  local read_bpm = analyze.estimate_tempo(ref.env.values, ref.env.hop_sec)
  local heard = nil
  if read_bpm and ref.project_per_read > 0 then
    heard = read_bpm / ref.project_per_read
  end
  state.analysis = {
    detected_bpm = heard,
    project_bpm = project_bpm(),
    profile = state.profile,
    ref = ref,
    targets = job.finished,
  }
  state.job = nil
  state.progress = 1
  state.progress_label = ""
  state.dirty = true
end

local function poll_job()
  local job = state.job
  if not job then
    return
  end

  if job.phase == "calc" then
    state.progress_label = "Calculando o tempo"
    finish_job(job)
    return
  end

  if not job.reader then
    local ok, err = open_phase(job)
    if job.phase == "calc" then
      finish_job(job)
      return
    end
    if not ok then
      cancel_job()
      state.block_apply = true
      state.message = err or "Não foi possível ler o áudio."
      return
    end
  end

  local mono, seconds = pull_block(job.reader)
  if seconds < 0 then
    cancel_job()
    state.block_apply = true
    state.message = "Erro ao ler amostras do áudio."
    return
  end
  if not mono then
    if job.phase == "ref" then
      finish_reference(job)
    else
      finish_target(job)
      if job.tgt_index > #job.targets then
        job.phase = "calc"
      end
    end
    return
  end

  analyze.push_samples(job.processor, mono)
  job.done_sec = job.done_sec + seconds
  if job.total_sec > 0 then
    state.progress = math.min(1, job.done_sec / job.total_sec)
  end
end

local function collect_targets(ref_info, tgt_guid)
  local tgt_item = find_item(tgt_guid)
  if not tgt_item then
    return nil, "O instrumento não está mais no projeto."
  end
  local chosen, chosen_err = snapshot(tgt_item)
  if not chosen then
    return nil, chosen_err
  end

  local want = {}
  if state.all_items then
    local track = reaper.GetMediaItem_Track(tgt_item)
    local count = reaper.CountTrackMediaItems(track)
    for i = 0, count - 1 do
      want[#want + 1] = reaper.GetTrackMediaItem(track, i)
    end
  else
    want[1] = tgt_item
  end

  local ref_end = ref_info.item_pos + ref_info.item_len
  local list = {}
  for _, item in ipairs(want) do
    local info = snapshot(item)
    if info and info.guid ~= ref_info.guid then
      local tgt_end = info.item_pos + info.item_len
      if tgt_end > ref_info.item_pos and info.item_pos < ref_end then
        info.overlap_start = math.max(ref_info.item_pos, info.item_pos)
        info.overlap_end = math.min(ref_end, tgt_end)
        list[#list + 1] = info
      end
    end
  end

  if not state.all_items and #list == 0 then
    return nil, "A referência e o instrumento não se sobrepõem."
  end
  if #list == 0 then
    return nil, "Nenhum item de áudio dessa faixa cruza a música original."
  end
  return list
end

local function start_analysis()
  if state.job then
    return
  end
  if not state.ref_guid or not state.tgt_guid then
    state.message = "Defina a referência e o instrumento."
    return
  end
  if state.ref_guid == state.tgt_guid then
    state.message = "A referência e o instrumento precisam ser itens diferentes."
    return
  end

  local ref_item = find_item(state.ref_guid)
  if not ref_item then
    state.message = "A referência não está mais no projeto."
    return
  end
  local ref_info, ref_err = snapshot(ref_item)
  if not ref_info then
    state.message = ref_err
    return
  end
  local targets, tgt_err = collect_targets(ref_info, state.tgt_guid)
  if not targets then
    state.message = tgt_err
    return
  end

  local total = ref_info.src_span
  for _, info in ipairs(targets) do
    total = total + info.src_span
  end

  clear_analysis()
  state.job = {
    phase = "ref",
    ref_info = ref_info,
    targets = targets,
    tgt_index = 1,
    finished = {},
    reader = nil,
    processor = nil,
    ref_record = nil,
    done_sec = 0,
    total_sec = math.max(total, 0.001),
  }
  state.progress = 0
  state.progress_label = "Lendo a música original"
  state.message = "Analisando..."
  state.block_apply = true
end

local function do_apply()
  if state.block_apply or not state.results or state.job then
    return
  end
  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  local ok, err = true, nil
  for _, entry in ipairs(state.results) do
    local item = find_item(entry.guid)
    if not item then
      ok, err = false, "O item do instrumento não está mais no projeto."
      break
    end
    local success, msg
    if state.mode == "slice" then
      success, msg = apply.slice(item, entry.plan)
    else
      success, msg = apply.stretch(item, entry.plan)
    end
    if not success then
      ok, err = false, msg
      break
    end
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  local undo_name = state.mode == "slice" and "autoQuantize: cortar" or "autoQuantize: esticar"
  reaper.Undo_EndBlock(undo_name, -1)
  clear_analysis()
  if ok then
    state.message = "Pronto. O instrumento foi corrigido. Ctrl+Z desfaz."
  else
    state.message = (err or "Falha ao aplicar.") .. " Ctrl+Z desfaz o que foi feito."
  end
end

local function division_label()
  for _, div in ipairs(DIVS) do
    if div.id == state.division then
      return div.label
    end
  end
  return state.division
end

local function slider_int(label, value, lo, hi)
  local changed, new_value = reaper.ImGui_SliderInt(ctx, label, value, lo, hi)
  return changed, new_value
end

local function draw()
  reaper.ImGui_TextWrapped(ctx, "A música original marca o tempo. Só o instrumento é corrigido.")
  reaper.ImGui_Separator(ctx)

  reaper.ImGui_Text(ctx, "Referência")
  reaper.ImGui_TextWrapped(ctx, state.ref_label)
  if reaper.ImGui_Button(ctx, "Definir referência") then
    local info, err = capture_selected()
    if not info then
      state.message = err
    else
      state.ref_guid = info.guid
      state.ref_label = info.label
      clear_analysis()
      state.message = "Referência definida."
    end
  end

  reaper.ImGui_Text(ctx, "Instrumento")
  reaper.ImGui_TextWrapped(ctx, state.tgt_label)
  if reaper.ImGui_Button(ctx, "Definir instrumento") then
    local info, err = capture_selected()
    if not info then
      state.message = err
    else
      state.tgt_guid = info.guid
      state.tgt_label = info.label
      clear_analysis()
      state.message = "Instrumento definido."
    end
  end

  local toggled, all_items = reaper.ImGui_Checkbox(
    ctx,
    "Todos os itens da faixa do instrumento que cruzam a referência",
    state.all_items
  )
  if toggled and all_items ~= state.all_items then
    state.all_items = all_items
    clear_analysis()
    state.message = "A seleção de itens mudou. Analise de novo."
  end

  reaper.ImGui_Separator(ctx)
  reaper.ImGui_Text(ctx, "Modo")
  if reaper.ImGui_RadioButton(ctx, "Esticar", state.mode == "stretch") then
    state.mode = "stretch"
  end
  reaper.ImGui_SameLine(ctx)
  if reaper.ImGui_RadioButton(ctx, "Cortar", state.mode == "slice") then
    state.mode = "slice"
  end

  reaper.ImGui_Text(ctx, "Perfil")
  if reaper.ImGui_RadioButton(ctx, "Guitarra", state.profile == "guitar") then
    if state.profile ~= "guitar" then
      state.profile = "guitar"
      clear_analysis()
      state.message = "Perfil alterado. Analise de novo."
    end
  end
  reaper.ImGui_SameLine(ctx)
  if reaper.ImGui_RadioButton(ctx, "Baixo", state.profile == "bass") then
    if state.profile ~= "bass" then
      state.profile = "bass"
      clear_analysis()
      state.message = "Perfil alterado. Analise de novo."
    end
  end

  if reaper.ImGui_BeginCombo(ctx, "Grade", division_label()) then
    for _, div in ipairs(DIVS) do
      local clicked = reaper.ImGui_Selectable(ctx, div.label, state.division == div.id)
      if clicked then
        state.division = div.id
        state.dirty = true
      end
    end
    reaper.ImGui_EndCombo(ctx)
  end

  local strength_changed, strength = slider_int("Força (%)", state.strength, 0, 100)
  if strength_changed then
    state.strength = strength
    state.dirty = true
  end
  local window_changed, window = slider_int("Janela máxima (%)", state.window, 0, 100)
  if window_changed then
    state.window = window
    state.dirty = true
  end
  local bpm_changed, manual_bpm = slider_int("BPM manual (0 = automático)", state.manual_bpm, 0, 220)
  if bpm_changed then
    state.manual_bpm = manual_bpm
    state.dirty = true
  end

  reaper.ImGui_Separator(ctx)
  if reaper.ImGui_Button(ctx, state.job and "Analisando..." or "Analisar") and not state.job then
    start_analysis()
  end

  if state.job then
    reaper.ImGui_ProgressBar(ctx, state.progress, -1, 0, state.progress_label)
  end

  if state.heard_bpm then
    if state.analysis and state.analysis.detected_bpm then
      reaper.ImGui_Text(ctx, string.format("BPM detectado: %.1f", state.analysis.detected_bpm))
    end
    local suffix = (state.manual_bpm >= 40) and " (manual)" or ""
    reaper.ImGui_Text(ctx, string.format("BPM usado: %.1f%s", state.heard_bpm, suffix))
  end
  if state.beats then
    reaper.ImGui_Text(ctx, string.format("Tempos: %d", #state.beats))
  end
  if state.stats then
    local s = state.stats
    reaper.ImGui_Text(ctx, string.format("Ataques: %d", s.detected))
    reaper.ImGui_Text(ctx, string.format("Na região comum: %d", s.overlap))
    reaper.ImGui_Text(ctx, string.format("Serão movidos: %d", s.moved))
    reaper.ImGui_Text(ctx, string.format("Deslocamento médio: %d ms", math.floor(s.mean_ms + 0.5)))
    reaper.ImGui_Text(ctx, string.format("Deslocamento máximo: %d ms", math.floor(s.max_ms + 0.5)))
    if s.limited > 0 then
      reaper.ImGui_Text(ctx, string.format("Limitados pelo esticamento: %d", s.limited))
    end
  end

  reaper.ImGui_TextWrapped(ctx, state.message or "")

  local disable = state.block_apply or state.job ~= nil
  if reaper.ImGui_BeginDisabled then
    reaper.ImGui_BeginDisabled(ctx, disable)
  end
  if reaper.ImGui_Button(ctx, "Aplicar") and not disable then
    do_apply()
  end
  if reaper.ImGui_EndDisabled then
    reaper.ImGui_EndDisabled(ctx)
  end
end

local sized = false
local function loop()
  if not alive then
    return
  end
  if state.job then
    local ok_poll, err_poll = pcall(poll_job)
    if not ok_poll then
      cancel_job()
      state.block_apply = true
      state.message = "Erro na análise: " .. tostring(err_poll)
    end
  end
  if state.dirty and state.analysis and not state.job then
    local ok_plan, err_plan = pcall(refresh_plan)
    if not ok_plan then
      state.block_apply = true
      state.message = "Erro ao calcular a grade: " .. tostring(err_plan)
    end
  end

  if not sized then
    local cond = const("ImGui_Cond_FirstUseEver")
    if cond then
      reaper.ImGui_SetNextWindowSize(ctx, 480, 680, cond)
    else
      reaper.ImGui_SetNextWindowSize(ctx, 480, 680)
    end
    sized = true
  end

  local visible, open = reaper.ImGui_Begin(ctx, "autoQuantize", true)
  if visible then
    local ok_draw, err_draw = pcall(draw)
    reaper.ImGui_End(ctx)
    if not ok_draw then
      cancel_job()
      reaper.ShowConsoleMsg("autoQuantize: " .. tostring(err_draw) .. "\n")
      state.message = "Erro na janela. Veja o console do Reaper."
      open = false
    end
  end

  if open then
    reaper.defer(loop)
  else
    shutdown()
  end
end

local dock = const("ImGui_ConfigFlags_DockingEnable")
if dock then
  ctx = reaper.ImGui_CreateContext("autoQuantize", dock)
else
  ctx = reaper.ImGui_CreateContext("autoQuantize")
end

set_button(true)
reaper.atexit(shutdown)
reaper.defer(loop)
