-- 候选后续编码提示（next_code_hint）
--
-- 对每个候选，反查它在词典中的完整编码，扣除该候选已经对应的输入段，
-- 把剩余部分作为注释追加到候选上：
--   单字  打音码（2 码）时，剩余恰好是 主形码+次形码，即「后续形码」；
--   词组  打简码时，剩余是继续补全该词还要按的键。
-- 已输入完整编码的候选（没有剩余）保持原样显示。
--
-- 数据来自编译期生成的 reverse db（build/<dict>.reverse.bin，含全部词条），
-- 通过 ReverseLookup(dict) 查询「文本 -> 多个完整编码（空格分隔）」。
-- 例如 "啊" -> "a aa aak aaka"，输入 aa 时选中 aaka，剩余 "ka"。
--
-- 配置（本 schema 的 custom.yaml）：
--   next_code_hint/dictionary: 反查用的字典名，默认取 translator/dictionary
--   next_code_hint/prefix:     提示前缀，默认 "~"
--   next_code_hint/enable:     false 时整体关闭，默认开

local M = {}

-- 把 lookup 返回的 "code1 code2 ..." 拆成表；空/nil 安全
function M.split_lookup(s)
    local codes = {}
    if s then
        for code in s:gmatch( '%S+' ) do codes[#codes + 1] = code end
    end
    return codes
end

-- 在候选的多个完整编码中，挑出「以 seg_input 为前缀且最长」的那条，
-- 返回其剩余部分（后续编码）；没有以 seg_input 为前缀的更长编码时返回 nil。
-- 码长并列时取先出现的一条（词典权重靠前优先，如 huog 先于 huyg）。
function M.pick_remaining( codes, seg_input )
    local best
    for _, code in ipairs( codes ) do
        if #code > #seg_input and seg_input == code:sub( 1, #seg_input ) and
            ( not best or #code > #best ) then
            best = code
        end
    end
    return best and best:sub( #seg_input + 1 ) or nil
end

-- 拼接注释：原有注释非空时空一格续接，否则直接以 prefix 开头
function M.build_comment( old, rest, prefix )
    if rest == nil or rest == "" then return old end
    if old == nil or old == "" then return prefix .. rest end
    return old .. " " .. prefix .. rest
end

function M.init( env )
    local config = env.engine.schema.config
    env.enabled = config:get_bool( 'next_code_hint/enable' ) ~= false
    if not env.enabled then return end

    local dict = config:get_string( 'next_code_hint/dictionary' )
    if not dict or dict == "" then
        dict = config:get_string( 'translator/dictionary' )
    end
    if not dict or dict == "" then dict = env.engine.schema.schema_id end

    env.prefix = config:get_string( 'next_code_hint/prefix' )
    if env.prefix == nil then env.prefix = "~" end

    env.revdb = ReverseLookup( dict )
    if not env.revdb then
        env.enabled = false
        log.error( string.format( '[next_code_hint]: reverse lookup %q unavailable, hint disabled', dict ) )
    end
end

function M.func( input, env )
    if not env.enabled then
        for cand in input:iter() do yield( cand ) end
        return
    end

    local whole_input = env.engine.context.input or ""
    for cand in input:iter() do
        -- 该候选吃掉的输入段（区分多 segment / 分音符等场景）
        local seg_input = whole_input:sub( cand.start + 1, cand._end )

        -- ShadowCandidate（如繁简转换）底层才是词典原文，先查底层再回退
        local genuine
        if cand.get_genuine then
            local ok, g = pcall( cand.get_genuine, cand )
            if ok then genuine = g end
        end

        local rest = M.pick_remaining( M.split_lookup( env.revdb:lookup( cand.text ) ), seg_input )
        if not rest and genuine and genuine ~= cand then
            rest = M.pick_remaining( M.split_lookup( env.revdb:lookup( genuine.text ) ), seg_input )
        end

        if rest then
            local target = genuine or cand
            local ok = pcall( function()
                target.comment = M.build_comment( target.comment, rest, env.prefix )
            end )
            if not ok then
                -- 不可写的候选（如 SimpleCandidate）退化为重建
                yield( Candidate( cand.type, cand.start, cand._end, cand.text,
                    M.build_comment( cand.comment, rest, env.prefix ) ) )
            else
                yield( cand )
            end
        else
            yield( cand )
        end
    end
end

-- librime-lua 组件查找：`lua_filter@*next_code_hint*filter` 会 require 本文件，
-- 再取返回表的 [filter] 字段（见 librime-lua src/lua_gears.cc raw_init）。
-- 让 filter 字段指向自身，使 init/func 同时满足 require 与组件契约
-- （与 lua/nim_ai.lua 的挂载结构一致）。
M.filter = M

return M