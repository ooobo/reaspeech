package.path = 'source/?.lua;' .. package.path

app = {}

local lu = require('vendor/luaunit')

require('tests/mock_reaper')

require('main/SpeakerSplitter')

--

TestSpeakerSplitter = {}

function TestSpeakerSplitter:setUp()
  reaper.__test_setUp()
end

local function info(position, length, startoffs, playrate)
  return {
    position = position,
    length = length,
    startoffs = startoffs or 0,
    playrate = playrate or 1,
  }
end

local function span(start, stop, speaker)
  return { start = start, ['end'] = stop, speaker = speaker }
end

local function assert_regions(actual, expected)
  lu.assertEquals(#actual, #expected)
  for i, region in ipairs(expected) do
    lu.assertAlmostEquals(actual[i].start, region[1], 1e-9)
    lu.assertAlmostEquals(actual[i].stop, region[2], 1e-9)
  end
end

function TestSpeakerSplitter:testUntrimmedItem()
  local regions, speakers = SpeakerSplitter.timeline_regions({
    span(0, 2, 0),
    span(2, 5, 1),
    span(5, 8, 0),
  }, info(10, 8))

  lu.assertEquals(speakers, { 0, 1 })
  assert_regions(regions[0], { { 10, 12 }, { 15, 18 } })
  assert_regions(regions[1], { { 12, 15 } })
end

function TestSpeakerSplitter:testTrimmedItemClipsAndShifts()
  -- Item plays source 3s..7s, placed at 20s on the timeline
  local regions, speakers = SpeakerSplitter.timeline_regions({
    span(0, 2, 0),   -- before the item: dropped
    span(2, 4, 1),   -- straddles the start: clipped
    span(4, 6, 0),
    span(6, 9, 2),   -- straddles the end: clipped
    span(9, 12, 3),  -- after the item: dropped
  }, info(20, 4, 3))

  lu.assertEquals(speakers, { 0, 1, 2 })
  assert_regions(regions[1], { { 20, 21 } })
  assert_regions(regions[0], { { 21, 23 } })
  assert_regions(regions[2], { { 23, 24 } })
  lu.assertNil(regions[3])
end

function TestSpeakerSplitter:testPlayrate()
  -- At 2x, 4s of source plays in 2s of timeline
  local regions = SpeakerSplitter.timeline_regions({
    span(1, 3, 0),
    span(3, 5, 1),
  }, info(0, 2, 1, 2))

  assert_regions(regions[0], { { 0, 1 } })
  assert_regions(regions[1], { { 1, 2 } })
end

function TestSpeakerSplitter:testSingleSpeakerRunsToItemEnd()
  local regions = SpeakerSplitter.timeline_regions({
    span(0, 2, 0),
    span(1, 3, 0),
    span(3, 4, 0),
    span(6, 7, 0),
  }, info(0, 10))

  assert_regions(regions[0], { { 0, 10 } })
end

function TestSpeakerSplitter:testRunsOnUntilNextSpeaker()
  local regions = SpeakerSplitter.timeline_regions({
    span(0, 1, 0),
    span(2, 3, 0),   -- pause from 1 to 2 stays with speaker 1
    span(4, 5, 1),   -- gap from 3 to 4 goes to speaker 1 too
    span(6, 7, 0),
  }, info(0, 10))

  assert_regions(regions[0], { { 0, 4 }, { 6, 10 } })
  assert_regions(regions[1], { { 4, 6 } })
end

function TestSpeakerSplitter:testShortSpansKeepTheirOwnClip()
  local regions, speakers = SpeakerSplitter.timeline_regions({
    span(0, 3, 0),
    span(3, 3.1, 1),
    span(3.1, 6, 0),
    span(6, 8, 1),
  }, info(0, 10))

  lu.assertEquals(speakers, { 0, 1 })
  assert_regions(regions[0], { { 0, 3 }, { 3.1, 6 } })
  assert_regions(regions[1], { { 3, 3.1 }, { 6, 10 } })
end

function TestSpeakerSplitter:testOverlappingSpeakersKeepBoth()
  local regions = SpeakerSplitter.timeline_regions({
    span(0, 3, 0),
    span(2, 4, 1),
  }, info(0, 10))

  assert_regions(regions[0], { { 0, 3 } })
  assert_regions(regions[1], { { 2, 10 } })
end

function TestSpeakerSplitter:testDropsEmptyAndMalformedSpans()
  local regions, speakers = SpeakerSplitter.timeline_regions({
    span(1, 1, 0),
    { start = 2, speaker = 1 },
    { start = 2, ['end'] = 3 },
    span(4, 5, 2),
  }, info(0, 10))

  lu.assertEquals(speakers, { 2 })
  lu.assertNil(regions[0])
  assert_regions(regions[2], { { 4, 10 } })
end

function TestSpeakerSplitter:testSpeakerLabelCountsFromOne()
  lu.assertEquals(SpeakerSplitter.speaker_label(0), 'Speaker 1')
  lu.assertEquals(SpeakerSplitter.speaker_label(3), 'Speaker 4')
end

function TestSpeakerSplitter:testFreshGuids()
  local n = 0
  reaper.genGuid = function()
    n = n + 1
    return ('{NEW-%d}'):format(n)
  end

  local chunk = table.concat({
    '<ITEM',
    'POSITION 1',
    'IGUID {01234567-89AB-CDEF-0123-456789ABCDEF}',
    'NAME "a {not a guid}"',
    'GUID {FEDCBA98-7654-3210-FEDC-BA9876543210}',
    '>',
  }, '\n')

  local result = SpeakerSplitter._fresh_guids(chunk)
  lu.assertStrContains(result, 'IGUID {NEW-1}')
  lu.assertStrContains(result, 'GUID {NEW-2}')
  lu.assertStrContains(result, 'NAME "a {not a guid}"')
  lu.assertEquals(n, 2)
end

--

os.exit(lu.LuaUnit.run())
