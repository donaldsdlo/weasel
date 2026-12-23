-- Unit tests for lua/next_code_hint.lua
-- Run from the repo root:  lua tests/next_code_hint_test.lua
-- Targets Lua 5.5 (scoop lua); the runtime under Weasel is Lua 5.4, so
-- only syntax shared by both is used.
--
-- Mock data below is copied verbatim from the real dictionary files
-- (zrm2000.dict.yaml single-char codes, zrm2000.dicts/zrm2000.base.dict.yaml
-- phrase codes) so the assertions test the real encoding shapes.

package.path = "lua/?.lua;" .. package.path

local M = require( "next_code_hint" )

-- ---------------------------------------------------------------------------
-- minimal stand-ins for the librime-lua runtime globals
-- ---------------------------------------------------------------------------
local YIELDED = {}
local LOOKUP_CALLS = 0

function yield( cand ) table.insert( YIELDED, cand ) end

function Candidate( ctype, start, stop, text, comment )
    return {
        type = ctype,
        start = start,
        _end = stop,
        stop = stop,
        text = text,
        comment = comment,
        get_genuine = function( self ) return self end,
    }
end

-- 真实词典抽样：啊 4 码全码在前（权重最高的读音）
local DICT = {
    ["啊"] = "a aa aak aaka",
    ["胡"] = "h hu huo huog huy huyg",
    ["文档编辑"] = "wfdhbmji",
    ["文档处理"] = "wfdhiuli",
    ["贼子"] = "zzziv",
    ["hello"] = nil,
}

function ReverseLookup( dict_name )
    assert( dict_name == "zrm2000.all", "unexpected dict_name: " .. tostring( dict_name ) )
    return {
        lookup = function( _, text )
            LOOKUP_CALLS = LOOKUP_CALLS + 1
            return DICT[text]
        end,
    }
end

log = { error = function() end, info = function() end }

local failures = 0
local function eq( got, want, msg )
    if got ~= want then
        failures = failures + 1
        print( string.format( "FAIL: %s (got %q, want %q)", msg, tostring( got ), tostring( want ) ) )
    end
end

local function check( cond, msg )
    if not cond then
        failures = failures + 1
        print( "FAIL: " .. msg )
    end
end

-- ---------------------------------------------------------------------------
-- pick_remaining
-- ---------------------------------------------------------------------------
do
    eq( M.pick_remaining( { "a", "aa", "aak", "aaka" }, "aa" ), "ka", "single char: after yin comes xing" )
    eq( M.pick_remaining( { "h", "hu", "huo", "huog", "huy", "huyg" }, "hu" ), "og", "hu -> og, not yg (dict order)" )
    eq( M.pick_remaining( { "h", "hu", "huo", "huog", "huy", "huyg" }, "huo" ), "g", "partial match takes longest" )
    eq( M.pick_remaining( { "h", "hu", "huo", "huog", "huy", "huyg" }, "huog" ), nil, "full code typed: no remainder" )
    eq( M.pick_remaining( { "h", "hu", "huo", "huog" }, "hux" ), nil, "non-prefix rejected" )
    eq( M.pick_remaining( { "wfdhbmji" }, "wfdh" ), "bmji", "phrase partial code" )
    eq( M.pick_remaining( { "wfdhbmji" }, "wf" ), "dhbmji", "phrase from short code" )
    eq( M.pick_remaining( { "wfdhbmji" }, "wfdhbmji" ), nil, "phrase complete: nothing left" )
    eq( M.pick_remaining( { "zzziv" }, "zz" ), "ziv", "2-char word code (5-code form)" )
    eq( M.pick_remaining( {}, "aa" ), nil, "no codes at all" )
    eq( M.pick_remaining( { "aaka" }, "" ), "aaka", "empty segment returns whole code" )
end

-- ---------------------------------------------------------------------------
-- build_comment
-- ---------------------------------------------------------------------------
do
    eq( M.build_comment( "", "ka", "~" ), "~ka", "empty old comment" )
    eq( M.build_comment( "huo ge", "ka", "~" ), "huo ge ~ka", "existing comment kept" )
    eq( M.build_comment( nil, "ka", "~" ), "~ka", "nil old comment" )
    eq( M.build_comment( "huo ge", nil, "~" ), "huo ge", "no rest keeps old" )
    eq( M.build_comment( "huo ge", "ka", "|" ), "huo ge |ka", "custom prefix" )
end

-- ---------------------------------------------------------------------------
-- split_lookup
-- ---------------------------------------------------------------------------
do
    local c = M.split_lookup( "a aa aak aaka" )
    eq( #c, 4, "four codes" )
    eq( c[4], "aaka", "last code kept" )
    eq( #M.split_lookup( nil ), 0, "nil safe" )
    eq( #M.split_lookup( "" ), 0, "empty safe" )
end

-- ---------------------------------------------------------------------------
-- filter integration with mocked runtime
-- ---------------------------------------------------------------------------
local function make_config( overrides )
    local cfg = { ["translator/dictionary"] = "zrm2000.all" }
    for k, v in pairs( overrides or {} ) do cfg[k] = v end
    return {
        get_bool = function( _, k ) return cfg[k] end,
        get_string = function( _, k ) return cfg[k] end,
    }
end

local function make_env( input, overrides )
    return {
        engine = {
            schema = { config = make_config( overrides ), schema_id = "zrm2000" },
            context = { input = input },
        },
    }
end

local function make_translation( cands )
    return {
        iter = function()
            local i = 0
            return function()
                i = i + 1
                local c = cands[i]
                if not c then return nil end
                return Candidate( c.type or "phrase", c.start or 0, c._end or 0, c.text, c.comment )
            end
        end,
    }
end

local function run( input, cands, overrides )
    local env = make_env( input, overrides )
    M.init( env )
    YIELDED = {}
    M.func( make_translation( cands ), env )
    return env, YIELDED
end

-- 1) single char after two yin codes: comment is the shape codes (xing)
do
    local _, out = run( "aa", { { text = "啊", _end = 2 } } )
    eq( #out, 1, "one candidate" )
    eq( out[1].text, "啊", "text untouched" )
    eq( out[1].comment, "~ka", "aa -> ~ka (xing)" )
end

-- 2) homophone picks the longest prefixed code, dict order for ties
do
    local _, out = run( "hu", { { text = "胡", _end = 2 } } )
    eq( out[1].comment, "~og", "hu -> ~og" )
    local _, out2 = run( "huo", { { text = "胡", _end = 3 } } )
    eq( out2[1].comment, "~g", "huo -> ~g" )
end

-- 3) full code typed: no hint, original comment preserved
do
    local _, out = run( "huog", { { text = "胡", _end = 4, comment = "huo gu" } } )
    eq( out[1].comment, "huo gu", "complete code keeps old comment" )
end

-- 4) phrase candidate: remaining code after whatever prefix was typed
do
    local _, out = run( "wfdh", { { text = "文档编辑", _end = 4 } } )
    eq( out[1].comment, "~bmji", "wfdh -> ~bmji" )
    local _, out2 = run( "wf", { { text = "文档编辑", _end = 2 } } )
    eq( out2[1].comment, "~dhbmji", "wf -> ~dhbmji" )
end

-- 5) existing comment: hint appended, not replaced
do
    local _, out = run( "aa", { { text = "啊", _end = 2, comment = "a a" } } )
    eq( out[1].comment, "a a ~ka", "old comment kept with separator" )
end

-- 6) text with no dictionary entry (sentence / symbol / english): untouched
do
    local _, out = run( "nihk", {
        { text = "你好世界真美好", type = "sentence" },
        { text = "hello" },
        { text = "$1" },
    } )
    eq( #out, 3, "all pass through" )
    eq( out[1].comment, nil, "sentence untouched" )
    eq( out[2].comment, nil, "english untouched" )
    eq( out[3].comment, nil, "symbol untouched" )
end

-- 7) ShadowCandidate-style genuine: hint written to the dict original
--    (e.g. simplified/traditional candidates keep the dictionary text as the
--    lookup key, so the later filter's text still resolves)
do
    local SHADOW_GENUINE = { text = "啊", comment = nil }
    local cand = Candidate( "simplified", 0, 2, "啊", nil )
    cand.get_genuine = function() return SHADOW_GENUINE end
    YIELDED = {}
    local env = make_env( "aa" )
    M.init( env )
    M.func( { iter = function()
        local sent = false
        return function()
            if sent then return nil end
            sent = true
            return cand
        end
    end }, env )
    eq( #YIELDED, 1, "shadow candidate yielded" )
    eq( YIELDED[1].text, "啊", "shadow candidate unchanged text" )
    eq( SHADOW_GENUINE.comment, "~ka", "genuine original receives the hint" )
end

-- 8) segment input slices mid-composition input (delimiter aware)
do
    local _, out = run( "hu;aa", { { text = "啊", start = 3, _end = 5 } } )
    eq( out[1].comment, "~ka", "uses this candidate's segment, not whole input" )
end

-- 9) enable = false: pure pass-through
do
    local _, out = run( "aa", { { text = "啊", _end = 2 } }, { ["next_code_hint/enable"] = false } )
    eq( out[1].comment, nil, "disabled keeps candidates untouched" )
end

-- 10) custom prefix
do
    local _, out = run( "aa", { { text = "啊", _end = 2 } }, { ["next_code_hint/prefix"] = "→" } )
    eq( out[1].comment, "→ka", "custom prefix honored" )
end

-- 11) ReverseLookup built from the schema's translator dictionary
do
    local env = make_env( "aa" )
    M.init( env )
    check( env.revdb ~= nil, "revdb created" )
    local calls_before = LOOKUP_CALLS
    M.func( make_translation( { { text = "啊", _end = 2 } } ), env )
    check( LOOKUP_CALLS > calls_before, "lookup actually called" )
end

-- 12) 组件契约：librime-lua 以 lua_filter@*next_code_hint*filter 挂载时
--    require 本文件后取 table 的 [filter] 字段（src/lua_gears.cc raw_init），
--    init/func 必须为函数，否则运行时 "func type error expect function" 挂掉整条过滤链
do
    check( type( M.filter ) == "table", "filter sub-table exists" )
    check( type( M.filter.init ) == "function", "filter.init is function" )
    check( type( M.filter.func ) == "function", "filter.func is function" )
end

if failures == 0 then
    print( "all tests passed" )
else
    print( failures .. " test(s) failed" )
    os.exit( 1 )
end