--[[

  SpeakerSplitter.lua - Split items into one new track per speaker

  Takes the speaker spans that `parakeet-transcribe --diarize-only --json`
  reports for a source file ({start, end, speaker}, in source seconds) and,
  for every item that plays that file, adds one track per speaker below the
  item's track, holding copies of the item trimmed to that speaker's regions.
  Copies keep the item's takes, take settings and FX, and land at the same
  timeline position as the audio they came from. The original item and track
  are not changed.

]]--

SpeakerSplitter = {
  -- Diarized spans shorter than this (source seconds) are treated as noise
  -- and dropped before turns are worked out, so a stray blip can't cut
  -- another speaker's turn short.
  MIN_SPAN_LENGTH = 0.25,
  -- Regions shorter than this (seconds) are dropped.
  MIN_REGION_LENGTH = 0.05,
  -- Fade applied where a copy is cut mid-item, to avoid clicks.
  CUT_FADE_LENGTH = 0.01,
}

-- Turn diarized spans into speaker turns: drop spans that are too short,
-- then let each span run on until a different speaker starts, so pauses
-- within and between turns stay with the speaker who was talking. The last
-- span runs on to the end (it is clipped to the item later). Spans that
-- already overlap the next speaker are left as they are.
function SpeakerSplitter.fill_gaps(spans)
  local kept = {}
  for _, span in ipairs(spans) do
    local speaker = tonumber(span.speaker)
    local start, stop = tonumber(span.start), tonumber(span['end'])
    if speaker and start and stop
        and stop - start >= SpeakerSplitter.MIN_SPAN_LENGTH then
      table.insert(kept, { start = start, ['end'] = stop, speaker = speaker })
    end
  end

  table.sort(kept, function(a, b)
    if a.start == b.start then return a.speaker < b.speaker end
    return a.start < b.start
  end)

  for i, span in ipairs(kept) do
    local next_start = math.huge
    for j = i + 1, #kept do
      if kept[j].speaker ~= span.speaker and kept[j].start >= span.start then
        next_start = kept[j].start
        break
      end
    end
    span['end'] = math.max(span['end'], next_start)
  end

  return kept
end

-- Map speaker spans, in source time, onto an item's timeline.
--
-- info: { position, length, startoffs, playrate } of the item and its take
-- Returns a table of speaker id -> sorted list of { start, stop } timeline
-- regions, clipped to the item, with overlapping or touching regions of the
-- same speaker merged, plus a sorted list of the speaker ids found.
function SpeakerSplitter.timeline_regions(spans, info)
  local playrate = info.playrate
  if not playrate or playrate <= 0 then
    playrate = 1
  end
  local item_start = info.position
  local item_end = info.position + info.length

  local by_speaker = {}
  for _, span in ipairs(SpeakerSplitter.fill_gaps(spans)) do
    local speaker = tonumber(span.speaker)
    local span_start, span_end = tonumber(span.start), tonumber(span['end'])
    if speaker and span_start and span_end then
      local start = info.position + (span_start - info.startoffs) / playrate
      local stop = info.position + (span_end - info.startoffs) / playrate
      start = math.max(start, item_start)
      stop = math.min(stop, item_end)
      if stop > start then
        by_speaker[speaker] = by_speaker[speaker] or {}
        table.insert(by_speaker[speaker], { start = start, stop = stop })
      end
    end
  end

  local regions = {}
  local speakers = {}
  for speaker, list in pairs(by_speaker) do
    table.sort(list, function(a, b) return a.start < b.start end)
    local merged = {}
    for _, region in ipairs(list) do
      local last = merged[#merged]
      if last and region.start <= last.stop + 1e-6 then
        last.stop = math.max(last.stop, region.stop)
      else
        table.insert(merged, { start = region.start, stop = region.stop })
      end
    end

    local kept = {}
    for _, region in ipairs(merged) do
      if region.stop - region.start >= SpeakerSplitter.MIN_REGION_LENGTH then
        table.insert(kept, region)
      end
    end

    if #kept > 0 then
      regions[speaker] = kept
      table.insert(speakers, speaker)
    end
  end
  table.sort(speakers)

  return regions, speakers
end

-- Speaker ids from the diarizer start at 0; people count from 1.
function SpeakerSplitter.speaker_label(speaker)
  return 'Speaker ' .. (speaker + 1)
end

function SpeakerSplitter.track_name(track, speaker)
  local _, name = reaper.GetTrackName(track)
  if not name or name == '' then
    name = 'Track ' .. math.floor(reaper.GetMediaTrackInfo_Value(track, 'IP_TRACKNUMBER'))
  end
  return name .. ' - ' .. SpeakerSplitter.speaker_label(speaker)
end

function SpeakerSplitter.item_info(item, take)
  return {
    position = reaper.GetMediaItemInfo_Value(item, 'D_POSITION'),
    length = reaper.GetMediaItemInfo_Value(item, 'D_LENGTH'),
    startoffs = reaper.GetMediaItemTakeInfo_Value(take, 'D_STARTOFFS'),
    playrate = reaper.GetMediaItemTakeInfo_Value(take, 'D_PLAYRATE'),
  }
end

-- Split every project entry ({ item, take }) that plays the diarized file.
-- Entries on the same track share one set of speaker tracks.
-- Returns the number of tracks created.
function SpeakerSplitter.split(project_entries, spans)
  local groups = {}
  local group_order = {}
  for _, entry in ipairs(project_entries) do
    if reaper.ValidatePtr2(0, entry.item, 'MediaItem*')
        and reaper.ValidatePtr2(0, entry.take, 'MediaItem_Take*') then
      local track = reaper.GetMediaItem_Track(entry.item)
      if not groups[track] then
        groups[track] = {}
        table.insert(group_order, track)
      end
      table.insert(groups[track], entry)
    end
  end

  local track_count = 0

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local ok, err = pcall(function()
    for _, track in ipairs(group_order) do
      track_count = track_count
        + SpeakerSplitter._split_track_group(track, groups[track], spans)
    end
  end)

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.TrackList_AdjustWindows(false)
  reaper.Undo_EndBlock('ReaSpeech: Split items by speaker', -1)

  if not ok then
    error(err)
  end

  return track_count
end

function SpeakerSplitter._split_track_group(track, entries, spans)
  -- Work out every entry's regions first, so we know which speakers need
  -- a track before adding any.
  local entry_regions = {}
  local speaker_set = {}
  local speakers = {}
  for i, entry in ipairs(entries) do
    local regions, entry_speakers = SpeakerSplitter.timeline_regions(
      spans, SpeakerSplitter.item_info(entry.item, entry.take))
    entry_regions[i] = regions
    for _, speaker in ipairs(entry_speakers) do
      if not speaker_set[speaker] then
        speaker_set[speaker] = true
        table.insert(speakers, speaker)
      end
    end
  end
  table.sort(speakers)

  if #speakers == 0 then
    return 0
  end

  local speaker_tracks = SpeakerSplitter._insert_tracks_after(track, speakers)

  for i, entry in ipairs(entries) do
    for speaker, regions in pairs(entry_regions[i]) do
      for _, region in ipairs(regions) do
        SpeakerSplitter._copy_region(entry.item, speaker_tracks[speaker], region)
      end
    end
  end

  return #speakers
end

-- Insert one track per speaker directly below `track`, keeping it in the
-- same folder. Returns a table of speaker id -> new track.
function SpeakerSplitter._insert_tracks_after(track, speakers)
  local index = math.floor(reaper.GetMediaTrackInfo_Value(track, 'IP_TRACKNUMBER'))
  local folder_depth = reaper.GetMediaTrackInfo_Value(track, 'I_FOLDERDEPTH')
  local channels = reaper.GetMediaTrackInfo_Value(track, 'I_NCHAN')

  local tracks = {}
  local last_track = nil
  for i, speaker in ipairs(speakers) do
    -- IP_TRACKNUMBER is 1-based, InsertTrackAtIndex is 0-based
    reaper.InsertTrackAtIndex(index + i - 1, true)
    local new_track = reaper.GetTrack(0, index + i - 1)
    reaper.GetSetMediaTrackInfo_String(new_track, 'P_NAME',
      SpeakerSplitter.track_name(track, speaker), true)
    reaper.SetMediaTrackInfo_Value(new_track, 'I_NCHAN', channels)
    reaper.SetMediaTrackInfo_Value(new_track, 'I_FOLDERDEPTH', 0)
    tracks[speaker] = new_track
    last_track = new_track
  end

  -- If the original track closed one or more folders, the last new track
  -- has to close them instead, or the new tracks would land outside.
  if folder_depth < 0 and last_track then
    reaper.SetMediaTrackInfo_Value(track, 'I_FOLDERDEPTH', 0)
    reaper.SetMediaTrackInfo_Value(last_track, 'I_FOLDERDEPTH', folder_depth)
  end

  return tracks
end

-- Give every {GUID} in an item chunk a fresh one, so the copy doesn't
-- share item, take or FX GUIDs with the original.
function SpeakerSplitter._fresh_guids(chunk)
  return (chunk:gsub('{%x%x%x%x%x%x%x%x%-[%x%-]+}', function()
    return reaper.genGuid('')
  end))
end

-- Copy `item` onto `track`, trimmed to the timeline region { start, stop }.
function SpeakerSplitter._copy_region(item, track, region)
  local _, chunk = reaper.GetItemStateChunk(item, '', false)

  local new_item = reaper.AddMediaItemToTrack(track)
  reaper.SetItemStateChunk(new_item, SpeakerSplitter._fresh_guids(chunk), false)

  local position = reaper.GetMediaItemInfo_Value(item, 'D_POSITION')
  local length = reaper.GetMediaItemInfo_Value(item, 'D_LENGTH')
  local trim_start = region.start - position

  -- Move every take's start offset by the same amount of timeline time,
  -- as REAPER does when it trims an item, so all takes stay aligned.
  for t = 0, reaper.CountTakes(new_item) - 1 do
    local take = reaper.GetTake(new_item, t)
    if take then
      local startoffs = reaper.GetMediaItemTakeInfo_Value(take, 'D_STARTOFFS')
      local playrate = reaper.GetMediaItemTakeInfo_Value(take, 'D_PLAYRATE')
      reaper.SetMediaItemTakeInfo_Value(take, 'D_STARTOFFS',
        startoffs + trim_start * playrate)
    end
  end

  reaper.SetMediaItemInfo_Value(new_item, 'D_POSITION', region.start)
  reaper.SetMediaItemInfo_Value(new_item, 'D_LENGTH', region.stop - region.start)
  reaper.SetMediaItemInfo_Value(new_item, 'D_SNAPOFFSET', 0)
  reaper.SetMediaItemInfo_Value(new_item, 'B_UISEL', 0)

  -- Keep the original's fades at its own edges; use a short fade at cuts.
  local eps = 1e-6
  if region.start > position + eps then
    reaper.SetMediaItemInfo_Value(new_item, 'D_FADEINLEN', SpeakerSplitter.CUT_FADE_LENGTH)
    reaper.SetMediaItemInfo_Value(new_item, 'D_FADEINLEN_AUTO', 0)
  end
  if region.stop < position + length - eps then
    reaper.SetMediaItemInfo_Value(new_item, 'D_FADEOUTLEN', SpeakerSplitter.CUT_FADE_LENGTH)
    reaper.SetMediaItemInfo_Value(new_item, 'D_FADEOUTLEN_AUTO', 0)
  end

  return new_item
end
