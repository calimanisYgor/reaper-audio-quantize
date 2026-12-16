-- Escreve a correção no item do instrumento. A referência não entra aqui.
-- O undo fica com quem chama, para vários itens caberem num passo só.

local M = {}

local CROSSFADE_SEC = 0.008
local PREROLL_SEC = 0.015

local function take_of(item)
  if not item or not reaper.GetActiveTake then
    return nil
  end
  return reaper.GetActiveTake(item)
end

local function fade_len(item, fade)
  local len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
  local f = fade
  if len < f * 4 then
    f = math.max(0, len / 4)
  end
  return f
end

local function set_fade(item, which, fade)
  local f = fade_len(item, fade)
  if which ~= "out" then
    reaper.SetMediaItemInfo_Value(item, "D_FADEINLEN", f)
  end
  if which ~= "in" then
    reaper.SetMediaItemInfo_Value(item, "D_FADEOUTLEN", f)
  end
end

local function write_marker(take, pos, srcpos)
  local idx = reaper.SetTakeStretchMarker(take, -1, pos, srcpos)
  if idx and idx >= 0 then
    reaper.SetTakeStretchMarkerSlope(take, idx, 0)
    return
  end
  local count = reaper.GetTakeNumStretchMarkers(take)
  for i = 0, count - 1 do
    local rv, p = reaper.GetTakeStretchMarker(take, i)
    if rv >= 0 and math.abs(p - pos) < 0.002 then
      reaper.SetTakeStretchMarker(take, i, pos, srcpos)
      reaper.SetTakeStretchMarkerSlope(take, i, 0)
      return
    end
  end
end

function M.stretch(item, plan)
  local take = take_of(item)
  if not take then
    return false, "O item do instrumento não tem take de áudio."
  end
  if reaper.TakeIsMIDI and reaper.TakeIsMIDI(take) then
    return false, "Item MIDI é ignorado."
  end

  reaper.SetMediaItemTakeInfo_Value(take, "B_PPITCH", 1)

  local existing = reaper.GetTakeNumStretchMarkers(take)
  if existing > 0 then
    reaper.DeleteTakeStretchMarkers(take, 0, existing)
  end

  for _, marker in ipairs(plan.markers or {}) do
    write_marker(take, marker.pos, marker.srcpos)
  end

  local count = reaper.GetTakeNumStretchMarkers(take)
  for i = 0, count - 1 do
    reaper.SetTakeStretchMarkerSlope(take, i, 0)
  end

  reaper.UpdateItemInProject(item)
  return true
end

function M.slice(item, plan)
  local take = take_of(item)
  if not take then
    return false, "O item do instrumento não tem take de áudio."
  end
  if reaper.TakeIsMIDI and reaper.TakeIsMIDI(take) then
    return false, "Item MIDI é ignorado."
  end

  local moves = {}
  for _, onset in ipairs(plan.onsets or {}) do
    if onset.moved and math.abs(onset.new_time - onset.time) >= 0.0005 then
      moves[#moves + 1] = onset
    end
  end
  table.sort(moves, function(a, b)
    return a.time > b.time
  end)
  if #moves == 0 then
    return false, "Nenhum ataque dentro da janela."
  end

  local left = item
  for _, onset in ipairs(moves) do
    local delta = onset.new_time - onset.time
    local pos_now = reaper.GetMediaItemInfo_Value(left, "D_POSITION")
    local len_now = reaper.GetMediaItemInfo_Value(left, "D_LENGTH")
    local end_now = pos_now + len_now
    local split_at = onset.time - PREROLL_SEC

    if split_at <= pos_now + 0.001 then
      reaper.SetMediaItemPosition(left, pos_now + delta, false)
      set_fade(left, "both", CROSSFADE_SEC)
    elseif split_at < end_now - 0.005 then
      local right = reaper.SplitMediaItem(left, split_at)
      if not right then
        return false, "Não foi possível cortar o item no ataque."
      end
      local right_pos = reaper.GetMediaItemInfo_Value(right, "D_POSITION")
      reaper.SetMediaItemPosition(right, right_pos + delta, false)
      set_fade(right, "both", CROSSFADE_SEC)
      set_fade(left, "out", CROSSFADE_SEC)
    end
  end

  reaper.UpdateItemInProject(item)
  return true
end

return M
