-- Just enough JSON for jobs.json and the manifest. Arrays are tables with `n` unset and keys 1..n;
-- an empty table encodes as {}. null decodes as nil.
local JSON = {}

local function skip(s, i)
    local _, e = s:find("^[ \n\r\t]*", i)
    return e + 1
end

local decodeValue

local function decodeString(s, i)
    -- s:sub(i, i) == '"'
    local out, j = {}, i + 1
    while true do
        local c = s:sub(j, j)
        if c == "" then error("unterminated string at " .. i) end
        if c == '"' then return table.concat(out), j + 1 end
        if c == "\\" then
            local n = s:sub(j + 1, j + 1)
            local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
            if map[n] then
                out[#out + 1] = map[n]
                j = j + 2
            elseif n == "u" then
                local code = tonumber(s:sub(j + 2, j + 5), 16)
                if code < 0x80 then
                    out[#out + 1] = string.char(code)
                elseif code < 0x800 then
                    out[#out + 1] = string.char(0xC0 + math.floor(code / 64), 0x80 + code % 64)
                else
                    out[#out + 1] = string.char(0xE0 + math.floor(code / 4096), 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
                end
                j = j + 6
            else
                error("bad escape at " .. j)
            end
        else
            out[#out + 1] = c
            j = j + 1
        end
    end
end

decodeValue = function(s, i)
    i = skip(s, i)
    local c = s:sub(i, i)
    if c == "{" then
        local result = {}
        i = skip(s, i + 1)
        if s:sub(i, i) == "}" then return result, i + 1 end
        while true do
            local key
            key, i = decodeString(s, skip(s, i))
            i = skip(s, i)
            if s:sub(i, i) ~= ":" then error("expected : at " .. i) end
            result[key], i = decodeValue(s, i + 1)
            i = skip(s, i)
            local d = s:sub(i, i)
            if d == "}" then return result, i + 1 end
            if d ~= "," then error("expected , or } at " .. i) end
            i = i + 1
        end
    elseif c == "[" then
        local result, n = {}, 0
        i = skip(s, i + 1)
        if s:sub(i, i) == "]" then return result, i + 1 end
        while true do
            n = n + 1
            result[n], i = decodeValue(s, i)
            i = skip(s, i)
            local d = s:sub(i, i)
            if d == "]" then return result, i + 1 end
            if d ~= "," then error("expected , or ] at " .. i) end
            i = i + 1
        end
    elseif c == '"' then
        return decodeString(s, i)
    elseif s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif s:sub(i, i + 3) == "null" then
        return nil, i + 4
    else
        local _, e = s:find("^-?[%d%.eE%+%-]+", i)
        if not e then error("unexpected character at " .. i) end
        return tonumber(s:sub(i, e)), e + 1
    end
end

function JSON.decode(s)
    local value = decodeValue(s, 1)
    return value
end

local function isArray(t)
    local count = 0
    for k in pairs(t) do
        if type(k) ~= "number" then return false end
        count = count + 1
    end
    return count > 0 and count == #t
end

local function encodeString(s)
    return '"' .. s:gsub('[%c"\\]', function(c)
        local map = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
        return map[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
end

function JSON.encode(v)
    local t = type(v)
    if t == "nil" then return "null" end
    if t == "boolean" then return v and "true" or "false" end
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
        return string.format("%.10g", v)
    end
    if t == "string" then return encodeString(v) end
    if t == "table" then
        local parts = {}
        if isArray(v) then
            for i = 1, #v do parts[i] = JSON.encode(v[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        for _, k in ipairs(keys) do
            local value = v[k]
            if value == nil then value = v[tonumber(k)] end
            local tv = type(value)
            if tv ~= "function" and tv ~= "userdata" and tv ~= "thread" then
                parts[#parts + 1] = encodeString(k) .. ":" .. JSON.encode(value)
            end
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return encodeString(tostring(v))
end

return JSON
