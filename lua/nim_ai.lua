-- NIM AI sentence completion for the zrm2000 schema.
--
-- How it works (agreed design):
--   * processor intercepts the trigger key (default Control+y) and sets a
--     flag; the optional "idle follow" gesture sets the same flag on the
--     first selection key after a configurable pause.
--   * filter fires only while the flag is set: it asks the NVIDIA NIM
--     chat-completions endpoint for 1-3 full-sentence completions and
--     yields them ahead of the local candidates (quality 99, on top).
--   * Only full pinyin is sent, never local candidates.
--   * HTTP is synchronous: Weasel's simplehttp exposes no async API, so a
--     trigger freezes input for up to `timeout` seconds. The manual
--     trigger is the primary mode precisely for this reason.
--
-- Failure policy: on any error (missing key, http error, timeout, empty
-- parse) the module records a
-- cooldown and logs a line to %TEMP%\nim_ai.log. Local candidates are
-- never dropped and never reordered.

local ok_json, json = pcall(require, "json")
local ok_http, http = pcall(require, "simplehttp")

local KEY_ACCEPTED = 1
local KEY_NOOP = 2

local TEMPERATURE = 0.6
local MAX_TOKENS = 96

local SYSTEM_PROMPT =
  "你是中文输入法的整句补全引擎。根据给定的全拼拼音推断用户想输入的" ..
  "中文句子，严格按音节顺序逐字转换，不增删、不续写。" ..
  "输出 1-3 个最自然的中文候选，每行一个；" ..
  "只输出句子本身，不要编号、不要解释、不要任何额外文字。"

-- Ziranma double-pinyin -> full pinyin table (413 entries).
-- Inverted from zrm2000.dicts/ziranma_mapping.json (full pinyin ->
-- double code). The source has 5 double codes carrying two spellings
-- (v = u-umlaut variants plus two redundant entries); resolved
-- deterministically to:
--   lo -> luo, lr -> luan, lt -> lue, nt -> nue, ve -> zhe
-- To regenerate: invert the json, apply those five overrides.
local DP_TO_FULL = {
  ["aa"] = "a",
  ["ah"] = "ang",
  ["ai"] = "ai",
  ["an"] = "an",
  ["ao"] = "ao",
  ["ba"] = "ba",
  ["bc"] = "biao",
  ["bf"] = "ben",
  ["bg"] = "beng",
  ["bh"] = "bang",
  ["bi"] = "bi",
  ["bj"] = "ban",
  ["bk"] = "bao",
  ["bl"] = "bai",
  ["bm"] = "bian",
  ["bn"] = "bin",
  ["bo"] = "bo",
  ["bu"] = "bu",
  ["bx"] = "bie",
  ["by"] = "bing",
  ["bz"] = "bei",
  ["ca"] = "ca",
  ["cb"] = "cou",
  ["ce"] = "ce",
  ["cf"] = "cen",
  ["cg"] = "ceng",
  ["ch"] = "cang",
  ["ci"] = "ci",
  ["cj"] = "can",
  ["ck"] = "cao",
  ["cl"] = "cai",
  ["co"] = "cuo",
  ["cp"] = "cun",
  ["cr"] = "cuan",
  ["cs"] = "cong",
  ["cu"] = "cu",
  ["cv"] = "cui",
  ["da"] = "da",
  ["db"] = "dou",
  ["dc"] = "diao",
  ["de"] = "de",
  ["df"] = "den",
  ["dg"] = "deng",
  ["dh"] = "dang",
  ["di"] = "di",
  ["dj"] = "dan",
  ["dk"] = "dao",
  ["dl"] = "dai",
  ["dm"] = "dian",
  ["do"] = "duo",
  ["dp"] = "dun",
  ["dq"] = "diu",
  ["dr"] = "duan",
  ["ds"] = "dong",
  ["du"] = "du",
  ["dv"] = "dui",
  ["dw"] = "dia",
  ["dx"] = "die",
  ["dy"] = "ding",
  ["dz"] = "dei",
  ["ee"] = "e",
  ["eg"] = "eng",
  ["ei"] = "ei",
  ["en"] = "en",
  ["er"] = "er",
  ["fa"] = "fa",
  ["fb"] = "fou",
  ["fc"] = "fiao",
  ["ff"] = "fen",
  ["fg"] = "feng",
  ["fh"] = "fang",
  ["fj"] = "fan",
  ["fo"] = "fo",
  ["fu"] = "fu",
  ["fz"] = "fei",
  ["ga"] = "ga",
  ["gb"] = "gou",
  ["gd"] = "guang",
  ["ge"] = "ge",
  ["gf"] = "gen",
  ["gg"] = "geng",
  ["gh"] = "gang",
  ["gj"] = "gan",
  ["gk"] = "gao",
  ["gl"] = "gai",
  ["go"] = "guo",
  ["gp"] = "gun",
  ["gr"] = "guan",
  ["gs"] = "gong",
  ["gu"] = "gu",
  ["gv"] = "gui",
  ["gw"] = "gua",
  ["gy"] = "guai",
  ["gz"] = "gei",
  ["ha"] = "ha",
  ["hb"] = "hou",
  ["hd"] = "huang",
  ["he"] = "he",
  ["hf"] = "hen",
  ["hg"] = "heng",
  ["hh"] = "hang",
  ["hj"] = "han",
  ["hk"] = "hao",
  ["hl"] = "hai",
  ["ho"] = "huo",
  ["hp"] = "hun",
  ["hr"] = "huan",
  ["hs"] = "hong",
  ["hu"] = "hu",
  ["hv"] = "hui",
  ["hw"] = "hua",
  ["hy"] = "huai",
  ["hz"] = "hei",
  ["ia"] = "cha",
  ["ib"] = "chou",
  ["id"] = "chuang",
  ["ie"] = "che",
  ["if"] = "chen",
  ["ig"] = "cheng",
  ["ih"] = "chang",
  ["ii"] = "chi",
  ["ij"] = "chan",
  ["ik"] = "chao",
  ["il"] = "chai",
  ["io"] = "chuo",
  ["ip"] = "chun",
  ["ir"] = "chuan",
  ["is"] = "chong",
  ["iu"] = "chu",
  ["iv"] = "chui",
  ["iw"] = "chua",
  ["iy"] = "chuai",
  ["jc"] = "jiao",
  ["jd"] = "jiang",
  ["ji"] = "ji",
  ["jm"] = "jian",
  ["jn"] = "jin",
  ["jp"] = "jun",
  ["jq"] = "jiu",
  ["jr"] = "juan",
  ["js"] = "jiong",
  ["jt"] = "jue",
  ["ju"] = "ju",
  ["jw"] = "jia",
  ["jx"] = "jie",
  ["jy"] = "jing",
  ["ka"] = "ka",
  ["kb"] = "kou",
  ["kd"] = "kuang",
  ["ke"] = "ke",
  ["kf"] = "ken",
  ["kg"] = "keng",
  ["kh"] = "kang",
  ["kj"] = "kan",
  ["kk"] = "kao",
  ["kl"] = "kai",
  ["ko"] = "kuo",
  ["kp"] = "kun",
  ["kr"] = "kuan",
  ["ks"] = "kong",
  ["ku"] = "ku",
  ["kv"] = "kui",
  ["kw"] = "kua",
  ["ky"] = "kuai",
  ["kz"] = "kei",
  ["la"] = "la",
  ["lb"] = "lou",
  ["lc"] = "liao",
  ["ld"] = "liang",
  ["le"] = "le",
  ["lg"] = "leng",
  ["lh"] = "lang",
  ["li"] = "li",
  ["lj"] = "lan",
  ["lk"] = "lao",
  ["ll"] = "lai",
  ["lm"] = "lian",
  ["ln"] = "lin",
  ["lo"] = "luo",
  ["lp"] = "lun",
  ["lq"] = "liu",
  ["lr"] = "luan",
  ["ls"] = "long",
  ["lt"] = "lue",
  ["lu"] = "lu",
  ["lv"] = "lv",
  ["lw"] = "lia",
  ["lx"] = "lie",
  ["ly"] = "ling",
  ["lz"] = "lei",
  ["ma"] = "ma",
  ["mb"] = "mou",
  ["mc"] = "miao",
  ["me"] = "me",
  ["mf"] = "men",
  ["mg"] = "meng",
  ["mh"] = "mang",
  ["mi"] = "mi",
  ["mj"] = "man",
  ["mk"] = "mao",
  ["ml"] = "mai",
  ["mm"] = "mian",
  ["mn"] = "min",
  ["mo"] = "mo",
  ["mq"] = "miu",
  ["mu"] = "mu",
  ["mx"] = "mie",
  ["my"] = "ming",
  ["mz"] = "mei",
  ["na"] = "na",
  ["nb"] = "nou",
  ["nc"] = "niao",
  ["nd"] = "niang",
  ["ne"] = "ne",
  ["nf"] = "nen",
  ["ng"] = "neng",
  ["nh"] = "nang",
  ["ni"] = "ni",
  ["nj"] = "nan",
  ["nk"] = "nao",
  ["nl"] = "nai",
  ["nm"] = "nian",
  ["nn"] = "nin",
  ["no"] = "nuo",
  ["np"] = "nun",
  ["nq"] = "niu",
  ["nr"] = "nuan",
  ["ns"] = "nong",
  ["nt"] = "nue",
  ["nu"] = "nu",
  ["nv"] = "nv",
  ["nw"] = "nia",
  ["nx"] = "nie",
  ["ny"] = "ning",
  ["nz"] = "nei",
  ["o"] = "o",
  ["ou"] = "ou",
  ["pa"] = "pa",
  ["pb"] = "pou",
  ["pc"] = "piao",
  ["pf"] = "pen",
  ["pg"] = "peng",
  ["ph"] = "pang",
  ["pi"] = "pi",
  ["pj"] = "pan",
  ["pk"] = "pao",
  ["pl"] = "pai",
  ["pm"] = "pian",
  ["pn"] = "pin",
  ["po"] = "po",
  ["pu"] = "pu",
  ["pw"] = "pia",
  ["px"] = "pie",
  ["py"] = "ping",
  ["pz"] = "pei",
  ["qc"] = "qiao",
  ["qd"] = "qiang",
  ["qi"] = "qi",
  ["qm"] = "qian",
  ["qn"] = "qin",
  ["qp"] = "qun",
  ["qq"] = "qiu",
  ["qr"] = "quan",
  ["qs"] = "qiong",
  ["qt"] = "que",
  ["qu"] = "qu",
  ["qw"] = "qia",
  ["qx"] = "qie",
  ["qy"] = "qing",
  ["rb"] = "rou",
  ["re"] = "re",
  ["rf"] = "ren",
  ["rg"] = "reng",
  ["rh"] = "rang",
  ["ri"] = "ri",
  ["rj"] = "ran",
  ["rk"] = "rao",
  ["ro"] = "ruo",
  ["rp"] = "run",
  ["rr"] = "ruan",
  ["rs"] = "rong",
  ["ru"] = "ru",
  ["rv"] = "rui",
  ["sa"] = "sa",
  ["sb"] = "sou",
  ["se"] = "se",
  ["sf"] = "sen",
  ["sg"] = "seng",
  ["sh"] = "sang",
  ["si"] = "si",
  ["sj"] = "san",
  ["sk"] = "sao",
  ["sl"] = "sai",
  ["so"] = "suo",
  ["sp"] = "sun",
  ["sr"] = "suan",
  ["ss"] = "song",
  ["su"] = "su",
  ["sv"] = "sui",
  ["ta"] = "ta",
  ["tb"] = "tou",
  ["tc"] = "tiao",
  ["te"] = "te",
  ["tg"] = "teng",
  ["th"] = "tang",
  ["ti"] = "ti",
  ["tj"] = "tan",
  ["tk"] = "tao",
  ["tl"] = "tai",
  ["tm"] = "tian",
  ["to"] = "tuo",
  ["tp"] = "tun",
  ["tr"] = "tuan",
  ["ts"] = "tong",
  ["tu"] = "tu",
  ["tv"] = "tui",
  ["tx"] = "tie",
  ["ty"] = "ting",
  ["tz"] = "tei",
  ["ua"] = "sha",
  ["ub"] = "shou",
  ["ud"] = "shuang",
  ["ue"] = "she",
  ["uf"] = "shen",
  ["ug"] = "sheng",
  ["uh"] = "shang",
  ["ui"] = "shi",
  ["uj"] = "shan",
  ["uk"] = "shao",
  ["ul"] = "shai",
  ["uo"] = "shuo",
  ["up"] = "shun",
  ["ur"] = "shuan",
  ["uu"] = "shu",
  ["uv"] = "shui",
  ["uw"] = "shua",
  ["uy"] = "shuai",
  ["uz"] = "shei",
  ["va"] = "zha",
  ["vb"] = "zhou",
  ["vd"] = "zhuang",
  ["ve"] = "zhe",
  ["vf"] = "zhen",
  ["vg"] = "zheng",
  ["vh"] = "zhang",
  ["vi"] = "zhi",
  ["vj"] = "zhan",
  ["vk"] = "zhao",
  ["vl"] = "zhai",
  ["vo"] = "zhuo",
  ["vp"] = "zhun",
  ["vr"] = "zhuan",
  ["vs"] = "zhong",
  ["vu"] = "zhu",
  ["vv"] = "zhui",
  ["vw"] = "zhua",
  ["vy"] = "zhuai",
  ["wa"] = "wa",
  ["wf"] = "wen",
  ["wg"] = "weng",
  ["wh"] = "wang",
  ["wj"] = "wan",
  ["wl"] = "wai",
  ["wo"] = "wo",
  ["wu"] = "wu",
  ["wz"] = "wei",
  ["xc"] = "xiao",
  ["xd"] = "xiang",
  ["xi"] = "xi",
  ["xm"] = "xian",
  ["xn"] = "xin",
  ["xp"] = "xun",
  ["xq"] = "xiu",
  ["xr"] = "xuan",
  ["xs"] = "xiong",
  ["xt"] = "xue",
  ["xu"] = "xu",
  ["xw"] = "xia",
  ["xx"] = "xie",
  ["xy"] = "xing",
  ["ya"] = "ya",
  ["yb"] = "you",
  ["ye"] = "ye",
  ["yh"] = "yang",
  ["yi"] = "yi",
  ["yj"] = "yan",
  ["yk"] = "yao",
  ["yl"] = "yai",
  ["yn"] = "yin",
  ["yo"] = "yo",
  ["yp"] = "yun",
  ["yr"] = "yuan",
  ["ys"] = "yong",
  ["yt"] = "yue",
  ["yu"] = "yu",
  ["yy"] = "ying",
  ["za"] = "za",
  ["zb"] = "zou",
  ["ze"] = "ze",
  ["zf"] = "zen",
  ["zg"] = "zeng",
  ["zh"] = "zang",
  ["zi"] = "zi",
  ["zj"] = "zan",
  ["zk"] = "zao",
  ["zl"] = "zai",
  ["zo"] = "zuo",
  ["zp"] = "zun",
  ["zr"] = "zuan",
  ["zs"] = "zong",
  ["zu"] = "zu",
  ["zv"] = "zui",
  ["zz"] = "zei",
}

local DEFAULTS = {
  enable = true,
  model = "qwen/qwen4-35b-a3b",
  -- Qwen-family thinking switch; without it reasoning models stay empty.
  no_think = true,
  api_base = "https://integrate.api.nvidia.com/v1/chat/completions",
  timeout = 4.0,
  max_candidates = 3,
  trigger_key = "Control+y",
  idle_follow = true,
  idle_ms = 3000,
  min_code_length = 8,
  cooldown_seconds = 10,
  cache_ttl_seconds = 30,
}

local state = {
  cfg = nil,          -- resolved config table
  enabled = false,    -- config enable + key present + simplehttp loadable
  flag = nil,         -- "manual" | "follow" | nil
  cooldown_until = 0, -- os.time() until which requests are suppressed
  cache = nil,        -- { code = string, lines = table, expires_at = int }
  inited = false,
}

local request_fn = nil -- test hook: overrides the http call

--------------------------------------------------------------------------------
-- pure helpers (unit-tested without the Rime runtime)
--------------------------------------------------------------------------------

local function letter_count(s)
  local n = 0
  for _ in tostring(s):gmatch("%a") do
    n = n + 1
  end
  return n
end

-- Convert a ziranma double-pinyin code to space-separated full pinyin.
-- Never submit a partial conversion for a candidate covering the whole input.
local function dp_to_full(code)
  if code:find("[^a-z ;']") then return "" end
  local out = {}
  for part in code:gmatch("[a-z]+") do
    if #part % 2 ~= 0 then return "" end
    for pair in part:gmatch("..") do
      local full = DP_TO_FULL[pair]
      if not full then return "" end
      table.insert(out, full)
    end
  end
  return table.concat(out, " ")
end

local function build_request_body(cfg, pinyin)
  if not ok_json then
    return nil, "json module unavailable"
  end
  local user_content = "全拼：" .. pinyin
  local body = {
    model = cfg.model,
    messages = {
      { role = "system", content = SYSTEM_PROMPT },
      { role = "user", content = user_content },
    },
    temperature = TEMPERATURE,
    max_tokens = MAX_TOKENS,
    stream = false,
  }
  -- without this, reasoning models return content=null (verified live)
  if cfg.no_think then
    body.chat_template_kwargs = { enable_thinking = false }
  end
  local ok, encoded = pcall(json.encode, body)
  if not ok then
    return nil, "json encode failed"
  end
  return encoded
end

local function clean_line(s)
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  -- strip wrapping quotes/backticks models sometimes add
  s = s:gsub('^[`\'"]+', ""):gsub('[`\'"]+$', ""):gsub("^“(.*)”$", "%1")
  -- strip list markers: "1." "1、" "-" "*" bullet
  s = s:gsub("^[%-%*]%s*", ""):gsub("^•%s*", ""):gsub("^—%s*", ""):gsub("^–%s*", "")
  s = s:gsub("^%d+%.%s*", ""):gsub("^%d+、%s*", ""):gsub("^%d+．%s*", "")
  s = s:gsub("^（%d+）%s*", "")
  return s
end

-- A usable candidate line must be predominantly CJK (ideographs are
-- UTF-8 lead bytes 0xE4-0xE9, 3 bytes each). This drops English preamble
-- and meta lines that models sometimes emit despite instructions, while
-- keeping mixed lines like "用 API 调用".
local function mostly_cjk(s)
  local cjk = 0
  for _ in s:gmatch("[\228-\233]") do
    cjk = cjk + 1
  end
  -- cjk bytes (3 * cjk) >= 50% of total bytes
  return cjk * 6 >= #s
end

local function parse_candidates(text, max_n)
  if type(text) ~= "string" then
    return {}
  end
  local out = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local c = clean_line(line)
    if c ~= "" and mostly_cjk(c) and #out < max_n then
      table.insert(out, c)
    end
  end
  return out
end

-- Returns nil when the request may proceed, otherwise a reason string.
local function blocked_reason(mode, code_len, now, st, cfg)
  if not st.enabled then
    return "disabled"
  end
  if code_len < cfg.min_code_length then
    return "short code"
  end
  if now < st.cooldown_until then
    return "cooldown"
  end
  return nil
end

--------------------------------------------------------------------------------
-- config / lifecycle
--------------------------------------------------------------------------------

local function resolve_config(env)
  local ns = "nim_ai"
  local config = env.engine.schema.config
  local cfg = {}
  cfg.enable = config:get_bool(ns .. "/enable")
  if cfg.enable == nil then
    cfg.enable = DEFAULTS.enable
  end
  cfg.model = config:get_string(ns .. "/model") or DEFAULTS.model
  cfg.no_think = config:get_bool(ns .. "/no_think")
  if cfg.no_think == nil then
    cfg.no_think = DEFAULTS.no_think
  end
  cfg.api_base = DEFAULTS.api_base
  cfg.timeout = config:get_double(ns .. "/timeout")
  if cfg.timeout == nil or cfg.timeout <= 0 then
    cfg.timeout = DEFAULTS.timeout
  end
  cfg.max_candidates = config:get_int(ns .. "/max_candidates")
  if not cfg.max_candidates or cfg.max_candidates <= 0 then
    cfg.max_candidates = DEFAULTS.max_candidates
  end
  cfg.trigger_key = config:get_string(ns .. "/trigger_key") or DEFAULTS.trigger_key
  cfg.idle_follow = config:get_bool(ns .. "/idle_follow")
  if cfg.idle_follow == nil then
    cfg.idle_follow = DEFAULTS.idle_follow
  end
  cfg.idle_ms = config:get_int(ns .. "/idle_ms")
  if not cfg.idle_ms or cfg.idle_ms <= 0 then
    cfg.idle_ms = DEFAULTS.idle_ms
  end
  cfg.min_code_length = config:get_int(ns .. "/min_code_length")
  if not cfg.min_code_length or cfg.min_code_length < 8 then
    cfg.min_code_length = DEFAULTS.min_code_length
  end
  cfg.cooldown_seconds = config:get_int(ns .. "/cooldown_seconds")
  if cfg.cooldown_seconds == nil then
    cfg.cooldown_seconds = DEFAULTS.cooldown_seconds
  end
  cfg.cache_ttl_seconds = config:get_int(ns .. "/cache_ttl_seconds")
  if cfg.cache_ttl_seconds == nil then
    cfg.cache_ttl_seconds = DEFAULTS.cache_ttl_seconds
  end
  return cfg
end

local function ensure_state(env)
  if state.inited then
    return
  end
  state.inited = true
  state.cfg = resolve_config(env)
  state.key = os.getenv("NVIDIA_API_KEY")
  state.enabled = state.cfg.enable
    and ok_http == true
    and ok_json == true
    and type(state.key) == "string"
    and state.key ~= ""
  if state.cfg.enable and not state.enabled then
    log.error("nim_ai: check NVIDIA_API_KEY, simplehttp and json")
  end
end

local function log_line(msg)
  local path = (os.getenv("TEMP") or ".") .. "\\nim_ai.log"
  local f = io.open(path, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S") .. " " .. msg .. "\n")
    f:close()
  end
end

--------------------------------------------------------------------------------
-- request
--------------------------------------------------------------------------------

local function do_request(cfg, body)
  local fn = request_fn or http.request
  if ok_http then
    http.TIMEOUT = cfg.timeout
  end
  return fn({
    url = cfg.api_base,
    method = "POST",
    headers = {
      ["Authorization"] = "Bearer " .. tostring(state.key),
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json",
    },
    data = body,
  })
end

--------------------------------------------------------------------------------
-- processor (trigger capture)
--------------------------------------------------------------------------------

local processor = {}

function processor.init(env)
  state.inited = false
  ensure_state(env)
end

function processor.func(key, env)
  if not state.enabled or key:release() then
    return KEY_NOOP
  end
  local context = env.engine.context
  local cfg = state.cfg
  local repr = key:repr()
  local code = context.input
  if context:get_option("ascii_mode") then return KEY_NOOP end
  if repr:match("^[a-z]$") or repr == "BackSpace" or repr == "Delete"
      or repr == "apostrophe" or repr == "semicolon" then
    -- Windows CRT clock() measures elapsed wall time in milliseconds.
    env.last_edit = os.clock()
    env.shown = nil
    return KEY_NOOP
  end
  local manual = repr == cfg.trigger_key
  local select_key = repr == "space" or repr:match("^[1-9]$")
  if not manual and not (cfg.idle_follow and select_key and env.last_edit
      and (os.clock() - env.last_edit) * 1000 >= cfg.idle_ms) then
    return KEY_NOOP
  end
  if not context:is_composing() or letter_count(code) < cfg.min_code_length
      or context.caret_pos ~= #code then
    return KEY_NOOP
  end
  if env.shown == code then return manual and KEY_ACCEPTED or KEY_NOOP end
  local comp = context.composition
  local seg = not comp:empty() and comp:back()
  if not seg or seg.start ~= 0 or seg._end ~= #code or not seg:has_tag("abc")
      or dp_to_full(code) == "" then
    return KEY_NOOP
  end
  env.last_edit = nil
  state.flag = manual and "manual" or "follow"
  context:refresh_non_confirmed_composition()
  -- Force lazy menu evaluation before deciding whether to consume space.
  local refreshed = context.composition
  local first = not refreshed:empty() and refreshed:back():get_candidate_at(0)
  state.flag = nil
  if first and first:get_genuine().type == "nim_ai" then
    env.shown = code
    return KEY_ACCEPTED
  end
  return manual and KEY_ACCEPTED or KEY_NOOP
end

--------------------------------------------------------------------------------
-- filter (request + candidate injection)
--------------------------------------------------------------------------------

local filter = {}

function filter.init(env)
  ensure_state(env)
end

local function pass_through(translation)
  for cand in translation:iter() do
    ---@diagnostic disable-next-line: undefined-global
    yield(cand)
  end
end

local function yield_completions(lines, seg_end)
  for _, text in ipairs(lines) do
    ---@diagnostic disable-next-line: undefined-global
    local cand = Candidate("nim_ai", 0, seg_end, text, "(AI补全)")
    cand.quality = 99
    yield(cand)
  end
end

local function fail_and_pass_through(now, translation, seg_end, msg)
  state.cooldown_until = now + state.cfg.cooldown_seconds
  log_line("fail: " .. msg)
  pass_through(translation)
end

function filter.func(translation, env)
  if not state.enabled or state.flag == nil then
    pass_through(translation)
    return
  end
  local mode = state.flag
  state.flag = nil

  local context = env.engine.context
  local comp = context.composition
  if comp:empty() then
    pass_through(translation)
    return
  end
  local seg = comp:back()
  -- documented boundary: only fire when a single segment spans the whole
  -- composition (zrm2000 with enable_sentence normally produces one)
  if seg.start ~= 0 then
    pass_through(translation)
    return
  end
  local code = context.input
  local code_len = letter_count(code)
  local seg_end = seg._end or #code
  local now = os.time()

  if blocked_reason(mode, code_len, now, state, state.cfg) then
    pass_through(translation)
    return
  end

  -- single-slot cache: repeating the same code within the TTL is instant
  local cached = state.cache
  if cached and cached.code == code and cached.expires_at > now then
    yield_completions(cached.lines, seg_end)
    pass_through(translation)
    return
  end

  local full = dp_to_full(code)
  if full == "" or seg_end ~= #code then
    pass_through(translation)
    return
  end

  local body, build_err = build_request_body(state.cfg, full)
  if not body then
    fail_and_pass_through(now, translation, seg_end, build_err)
    return
  end

  local previous_timeout = ok_http and http.TIMEOUT
  local ok, res, http_code = pcall(do_request, state.cfg, body)
  if ok_http then http.TIMEOUT = previous_timeout end
  if not ok then
    fail_and_pass_through(now, translation, seg_end, "request failed")
    return
  end
  if type(res) ~= "string" or http_code ~= 200 then
    fail_and_pass_through(now, translation, seg_end,
      "http " .. (tonumber(http_code) or "transport error"))
    return
  end

  local ok2, parsed = pcall(json.decode, res)
  if not ok2 or type(parsed) ~= "table" then
    fail_and_pass_through(now, translation, seg_end, "json decode failed")
    return
  end
  local choice = type(parsed.choices) == "table" and parsed.choices[1]
  local message = type(choice) == "table" and choice.message
  local content = type(message) == "table" and message.content
  if type(content) ~= "string" then
    fail_and_pass_through(now, translation, seg_end, "no choices[1].message.content")
    return
  end

  local lines = parse_candidates(content, state.cfg.max_candidates)
  if #lines == 0 then
    fail_and_pass_through(now, translation, seg_end, "no candidate lines parsed")
    return
  end

  state.cache = {
    code = code,
    lines = lines,
    expires_at = now + state.cfg.cache_ttl_seconds,
  }
  yield_completions(lines, seg_end)
  pass_through(translation)
end

return {
  processor = processor,
  filter = filter,
  -- exposed for unit tests (tests/nim_ai_test.lua)
  letter_count = letter_count,
  build_request_body = build_request_body,
  parse_candidates = parse_candidates,
  mostly_cjk = mostly_cjk,
  DP_TO_FULL = DP_TO_FULL,
  dp_to_full = dp_to_full,
  blocked_reason = blocked_reason,
  SYSTEM_PROMPT = SYSTEM_PROMPT,
  DEFAULTS = DEFAULTS,
  _test_setup = function(opts)
    opts = opts or {}
    state.cfg = {}
    for k, v in pairs(DEFAULTS) do
      state.cfg[k] = v
    end
    for k, v in pairs(opts.cfg or {}) do
      state.cfg[k] = v
    end
    state.key = opts.key or "nvapi-test"
    state.enabled = opts.enabled ~= false and state.cfg.enable
    state.flag = nil
    state.cooldown_until = 0
    state.cache = nil
    state.inited = true
  end,
  _set_request_fn = function(fn)
    request_fn = fn
  end,
  _state = state,
}