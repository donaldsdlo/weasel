-- Unit tests for the pure/stubbed logic of lua/nim_ai.lua
-- Run from the repo root:  lua tests/nim_ai_test.lua
-- Targets Lua 5.5 (scoop lua); the runtime under Weasel is Lua 5.4, so
-- only syntax shared by both is used.

package.path = "lua/?.lua;" .. package.path

local json = require("json")

-- minimal stand-ins for the librime-lua runtime globals
local YIELDED = {}
local LAST_OPTS = nil

local function reset_yielded()
  YIELDED = {}
end

function Candidate(ctype, start, stop, text, comment)
  return {
    type = ctype,
    get_genuine = function(self) return self end,
    start = start,
    stop = stop,
    text = text,
    comment = comment,
    quality = nil,
  }
end

function yield(cand)
  table.insert(YIELDED, cand)
end

local M = require("nim_ai")

local failures = 0
local function check(cond, msg)
  if not cond then
    failures = failures + 1
    print("FAIL: " .. msg)
  end
end

local function eq(got, want, msg)
  if got ~= want then
    failures = failures + 1
    print(string.format("FAIL: %s (got %q, want %q)", msg, tostring(got), tostring(want)))
  end
end

--------------------------------------------------------------------------------
-- letter_count
--------------------------------------------------------------------------------
eq(M.letter_count("nihcuhgue"), 9, "letter_count plain")
eq(M.letter_count("nih c uhg"), 7, "letter_count skips delimiters")
eq(M.letter_count(""), 0, "letter_count empty")

--------------------------------------------------------------------------------
-- build_request_body
--------------------------------------------------------------------------------
do
  local body, err = M.build_request_body(M.DEFAULTS, "nihc", "你好")
  check(body and not err, "body built")
  local decoded = json.decode(body)
  eq(decoded.model, "qwen/qwen4-35b-a3b", "body model matches verified default")
  eq(decoded.temperature, 0.6, "body temperature")
  eq(decoded.max_tokens, 96, "body max_tokens")
  eq(decoded.stream, false, "body stream off")
  eq(#decoded.messages, 2, "body message count")
  eq(decoded.messages[1].role, "system", "body first message role")
  check(decoded.messages[1].content:find("整句补全", 1, true) ~= nil, "system prompt content")
  eq(decoded.messages[2].role, "user", "body second message role")
  check(decoded.messages[2].content:find("全拼：nihc", 1, true) ~= nil, "user has full pinyin")
  check(decoded.messages[2].content:find("双拼码", 1, true) == nil, "raw double-pinyin label gone")
  eq(decoded.messages[2].content, "全拼：nihc", "local candidate stays private")
  check(M.SYSTEM_PROMPT:find("全拼拼音", 1, true) ~= nil, "system prompt now speaks full pinyin")

--------------------------------------------------------------------------------
-- dp_to_full: ziranma double-pinyin -> full pinyin
--------------------------------------------------------------------------------
do
  eq(M.dp_to_full("nihk"), "ni hao", "nihk -> ni hao")
  -- the user's real chat message "以前都没这么高的成功率"
  eq(M.dp_to_full("yiqmdbmzvemegkdeiggslv"),
    "yi qian dou mei zhe me gao de cheng gong lv", "real sentence conversion")
  eq(M.dp_to_full("nihkog"), "", "unknown suffix rejected")
  eq(M.dp_to_full("nihk'uijx"), "ni hao shi jie", "delimiter separates pairs")
  eq(M.dp_to_full("nih"), "", "odd tail letter rejected")
  eq(M.dp_to_full("aa"), "a", "zero-initial vowel")
  eq(M.dp_to_full("ww"), "", "unknown pair yields empty")
  eq(M.dp_to_full(""), "", "empty code yields empty")
  eq(M.dp_to_full("nihcuhgue"), "", "invalid tail rejects whole input")
  eq(M.dp_to_full("nihkuijx"), "ni hao shi jie", "nihao shijie round trip")
  local n = 0
  for _ in pairs(M.DP_TO_FULL) do n = n + 1 end
  eq(n, 413, "mapping table size")
end
  -- default must be the verified non-reasoning model with thinking disabled
  eq(decoded.model, "qwen/qwen4-35b-a3b", "default model is the verified qwen4")
  check(decoded.chat_template_kwargs ~= nil, "chat_template_kwargs present by default")
  check(decoded.chat_template_kwargs.enable_thinking == false, "enable_thinking=false")
end

-- no_think=false must omit the switch entirely
do
  local cfg = {}
  for k, v in pairs(M.DEFAULTS) do cfg[k] = v end
  cfg.no_think = false
  local body = M.build_request_body(cfg, "nihc", "你好")
  local decoded = json.decode(body)
  eq(decoded.chat_template_kwargs, nil, "no chat_template_kwargs when no_think=false")
end

-- real live output from the endpoint (qwen4 + no_think) has numbered lines
do
  local lines = M.parse_candidates(
    "1. 你好，这个世界真美好。\n2. 你好，世界在等着我们去探索。\n3. 你好，世界！我来了！", 3)
  eq(#lines, 3, "numbered live output parsed")
  eq(lines[1], "你好，这个世界真美好。", "numbering stripped line 1")
  eq(lines[3], "你好，世界！我来了！", "numbering stripped line 3")
end

--------------------------------------------------------------------------------
-- parse_candidates
--------------------------------------------------------------------------------
do
  eq(#M.parse_candidates("你好，世界！\n今天天气不错。", 3), 2, "two lines")
  local cleaned = M.parse_candidates('1. 甲\n2. 乙\n- 丙\n• 丁', 4)
  eq(#cleaned, 4, "four numbered lines")
  eq(cleaned[1], "甲", "marker stripped 1.")
  eq(cleaned[2], "乙", "marker stripped 2.")
  eq(cleaned[3], "丙", "marker stripped dash")
  eq(cleaned[4], "丁", "marker stripped bullet")
  eq(#M.parse_candidates("   \n\n  ", 3), 0, "empty content yields nothing")
  eq(#M.parse_candidates("", 3), 0, "empty string yields nothing")
  eq(M.parse_candidates('"你好"', 1)[1], "你好", "quotes stripped")
  eq(M.parse_candidates("我来", 1)[1], "我来", "preserve UTF-8 final byte")
  eq(#M.parse_candidates("一\n二\n三\n四\n五", 3), 3, "capped at max")
  eq(#M.parse_candidates(nil, 3), 0, "nil safe")
  -- real live output contained an English preamble line (with a
  -- Chinese fragment inside quotes); drop it, keep the real candidates
  local with_preamble = M.parse_candidates(
    "Based on the Shuangpin input \"yiqmdbmzvemegkdeiggslv\" with the first translation \"一起吗\", here are the most natural complete Chinese sentences:\n" ..
    "明天我们早点出发，一起去爬华山怎么样？\n" ..
    "你周末有空吗，要不要一起去看电影？", 3)
  eq(#with_preamble, 2, "english preamble dropped")
  eq(with_preamble[1], "明天我们早点出发，一起去爬华山怎么样？", "first real candidate kept")
  check(M.mostly_cjk("你好") == true, "mostly_cjk keeps chinese")
  check(M.mostly_cjk("hello world") == false, "mostly_cjk rejects pure ascii")
  check(M.mostly_cjk("用 API 调用这个接口") == true, "mostly_cjk keeps mixed cn/en")
end

--------------------------------------------------------------------------------
-- blocked_reason
--------------------------------------------------------------------------------
do
  local cfg = M.DEFAULTS
  local st_on = { enabled = true, cooldown_until = 0 }
  eq(M.blocked_reason("manual", 7, 100, st_on, cfg), "short code", "manual gated by length")
  eq(M.blocked_reason("follow", 3, 100, st_on, cfg), "short code", "follow gated by length")
  eq(M.blocked_reason("follow", 9, 100, st_on, cfg), nil, "follow passes length")
  eq(M.blocked_reason("manual", 9, 100, { enabled = false }, cfg), "disabled", "disabled")
  eq(M.blocked_reason("manual", 9, 100, { enabled = true, cooldown_until = 200 }, cfg), "cooldown", "cooldown")
end

--------------------------------------------------------------------------------
-- filter.func with mocked runtime
--------------------------------------------------------------------------------
local CODE = "nihkuijx" -- valid ziranma for 你好世界
local SEG = {
  start = 0, _end = #CODE,
  has_tag = function(_, tag) return tag == "abc" end,
  get_candidate_at = function(_, index) return YIELDED[index + 1] end,
}
local ENV = {
  name_space = "*nim_ai*filter",
  engine = {
    schema = {
      config = {
        get_bool = function(_, k)
          if k == "nim_ai/enable" then return true end
          if k == "nim_ai/idle_follow" then return false end
          return nil
        end,
        get_string = function() return nil end,
        get_double = function() return nil end,
        get_int = function() return nil end,
      },
    },
    context = {
      is_composing = function() return true end,
      input = CODE,
      caret_pos = #CODE,
      get_option = function() return false end,
      composition = { empty = function() return false end, back = function() return SEG end },
      refresh_non_confirmed_composition = function() end,
    },
  },
}

local function make_translation(texts)
  return {
    iter = function()
      local i = 0
      return function()
        i = i + 1
        local t = texts[i]
        if not t then return nil end
        local cand = Candidate("phrase", 0, #CODE, t, "")
        cand.preedit, cand.quality = CODE, 10
        return cand
      end
    end,
  }
end

local REQUEST_COUNT = 0

local function arm_response(content, http_code)
  M._set_request_fn(function(opts)
    REQUEST_COUNT = REQUEST_COUNT + 1
    LAST_OPTS = opts
    return json.encode({
      choices = { { message = { content = content or "你好，世界！\n今天天气不错。" } } },
    }), http_code or 200
  end)
end

-- 1) flag set + http 200: AI candidates first, then locals; flag consumed
do
  M._test_setup({})
  arm_response()
  reset_yielded()
  M._state.flag = "manual"
  REQUEST_COUNT = 0
  M.filter.func(make_translation({ "你", "好好" }), ENV)
  eq(REQUEST_COUNT, 1, "one request on manual trigger")
  eq(#YIELDED, 4, "yielded 2 AI + 2 local")
  eq(YIELDED[1].text, "你好，世界！", "first yielded is AI")
  eq(YIELDED[1].quality, 99, "AI candidate on top")
  eq(YIELDED[1].comment, "(AI补全)", "AI comment")
  eq(YIELDED[2].text, "今天天气不错。", "second AI candidate")
  eq(YIELDED[3].text, "你", "local candidate follows")
  eq(YIELDED[4].text, "好好", "local candidate last")
  eq(M._state.flag, nil, "flag consumed")
  check(LAST_OPTS.method == "POST", "request method POST")
  check(LAST_OPTS.headers.Authorization == "Bearer nvapi-test", "auth header")
  check(LAST_OPTS.headers["Content-Type"] == "application/json", "content-type header")
  check(LAST_OPTS.url == M.DEFAULTS.api_base, "request url")
  local sent = json.decode(LAST_OPTS.data)
  check(sent.messages[2].content:find("全拼：ni hao shi jie", 1, true) ~= nil,
    "request carries converted full pinyin, not raw double-pinyin")
  check(sent.messages[2].content:find("nihcuhgue", 1, true) == nil,
    "raw double-pinyin never uploaded")
  eq(sent.messages[2].content, "全拼：ni hao shi jie", "only full pinyin sent")
end

-- 2) cache: same code within TTL makes no second request
do
  M._state.flag = "manual"
  REQUEST_COUNT = 0
  reset_yielded()
  M.filter.func(make_translation({ "你" }), ENV)
  eq(REQUEST_COUNT, 0, "cache hit, no second request")
  eq(YIELDED[1].text, "你好，世界！", "cached candidate served")
  eq(#YIELDED, 3, "cached (2 AI) + local")
end

-- 3) http error: only locals, no selectable error message
do
  M._test_setup({})
  M._set_request_fn(function() return nil, 500 end)
  reset_yielded()
  M._state.flag = "manual"
  M.filter.func(make_translation({ "你" }), ENV)
  eq(YIELDED[1].text, "你", "locals unaffected after failure")
  eq(#YIELDED, 1, "only locals after failure")
  check(M._state.cooldown_until > os.time(), "cooldown recorded")

  M._state.flag = "manual"
  REQUEST_COUNT = 0
  reset_yielded()
  M.filter.func(make_translation({ "你" }), ENV)
  eq(REQUEST_COUNT, 0, "cooldown suppresses request")
  eq(#YIELDED, 1, "cooldown pass-through only")
  eq(YIELDED[1].text, "你", "cooldown yields locals untouched")
end

-- 4) disabled: pure pass-through
do
  M._test_setup({ cfg = { enable = false } })
  reset_yielded()
  M._state.flag = "manual"
  REQUEST_COUNT = 0
  M.filter.func(make_translation({ "你", "好" }), ENV)
  eq(REQUEST_COUNT, 0, "disabled makes no request")
  eq(#YIELDED, 2, "disabled pass-through")
  eq(YIELDED[1].text, "你", "disabled keeps order")
end

-- 5) no flag: pure pass-through
do
  M._test_setup({})
  reset_yielded()
  REQUEST_COUNT = 0
  M.filter.func(make_translation({ "你" }), ENV)
  eq(REQUEST_COUNT, 0, "no flag no request")
  eq(#YIELDED, 1, "no flag pass-through")
end

-- 6) multi-segment boundary: seg.start ~= 0 -> no request
do
  M._test_setup({})
  arm_response()
  reset_yielded()
  M._state.flag = "manual"
  REQUEST_COUNT = 0
  local seg = { start = 5, _end = #CODE }
  local env2 = setmetatable({}, { __index = ENV })
  env2.engine = setmetatable({
    schema = ENV.engine.schema,
    context = {
      is_composing = function() return true end,
      input = CODE,
      composition = { empty = function() return false end, back = function() return seg end },
      refresh_non_confirmed_composition = function() end,
    },
  }, nil)
  M.filter.func(make_translation({ "你" }), env2)
  eq(REQUEST_COUNT, 0, "multi-segment skipped")
  eq(#YIELDED, 1, "multi-segment pass-through")
end

--------------------------------------------------------------------------------
-- processor.func with mocked runtime
--------------------------------------------------------------------------------
local function make_key(repr, release)
  return { repr = function() return repr end, release = function() return release end }
end

ENV.engine.context.refresh_non_confirmed_composition = function()
  reset_yielded()
  M.filter.func(make_translation({ "本地" }), ENV)
end

do
  M._test_setup({})
  arm_response()
  REQUEST_COUNT = 0
  local ctx = ENV.engine.context
  ctx.input, ctx.caret_pos, SEG._end = "nihk'ui", 7, 7
  eq(M.processor.func(make_key("Control+y"), ENV), 2, "short shortcut passes through")
  eq(REQUEST_COUNT, 0, "no short request")
  ctx.input, ctx.caret_pos, SEG._end = CODE, #CODE, #CODE
  eq(M.processor.func(make_key("Control+y"), ENV), 1, "manual accepted at eight")
  eq(REQUEST_COUNT, 1, "manual immediate")
  eq(M.processor.func(make_key("space"), ENV), 2, "manual result selectable")
end

for _, selection in ipairs({"space", "2"}) do
  M._test_setup({})
  arm_response()
  REQUEST_COUNT = 0
  local clock = os.clock
  os.clock = function() return 10 end
  eq(M.processor.func(make_key("x"), ENV), 2, "typing passes through")
  os.clock = function() return 12.999 end
  eq(M.processor.func(make_key(selection), ENV), 2, "under three seconds")
  os.clock = function() return 13 end
  eq(M.processor.func(make_key(selection, true), ENV), 2, "release ignored")
  eq(REQUEST_COUNT, 0, "no early request")
  eq(M.processor.func(make_key(selection), ENV), 1, "first selection shows AI")
  eq(M.processor.func(make_key(selection), ENV), 2, "second selection commits")
  eq(REQUEST_COUNT, 1, "single idle request at eight letters")
  os.clock = clock
end

do
  M._test_setup({ cfg = { idle_ms = 1500 } })
  REQUEST_COUNT = 0
  M._set_request_fn(function()
    REQUEST_COUNT = REQUEST_COUNT + 1
    return nil, 503
  end)
  local clock = os.clock
  os.clock = function() return 10 end
  M.processor.func(make_key("x"), ENV)
  os.clock = function() return 11.5 end
  eq(M.processor.func(make_key("n"), ENV), 2, "typing after pause starts a new interval")
  eq(REQUEST_COUNT, 0, "no stale request")
  os.clock = function() return 13 end
  eq(M.processor.func(make_key("space"), ENV), 2, "failed request keeps selection")
  eq(REQUEST_COUNT, 1, "configured 1500 ms threshold")
  eq(YIELDED[1].text, "本地", "local candidate retained")
  os.clock = clock
end

if failures == 0 then
  print("all tests passed")
else
  print(failures .. " test(s) failed")
  os.exit(1)
end