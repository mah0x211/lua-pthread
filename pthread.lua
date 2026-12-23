--
-- Copyright (C) 2023 Masatoshi Fukunaga
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in
-- all copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
-- THE SOFTWARE.
--
--- assign to local
local select = select
local tostring = tostring
local tonumber = tonumber
local load = load
local loadstring = loadstring
local open = io.open
local getinfo = debug.getinfo
local sub = string.sub
local format = string.format
local dump = string.dump
local match = string.match
local concat = table.concat
local unpack = unpack or table.unpack
local poll_wait_readable = require('gpoll').wait_readable
local new_thread = require('pthread.thread').new
local instanceof = require('metamodule').instanceof
local EINVAL = require('errno').EINVAL
local deadline_pool = require('pthread.deadline')
local acquire_deadline = deadline_pool.acquire
local release_deadline = deadline_pool.release

--- constants
local INF_POS = math.huge
local INF_NEG = -math.huge

--- is_finite returns true if x is finite number
--- @param x any
--- @return boolean
local function is_finite(x)
    return type(x) == 'number' and (x < INF_POS and x >= INF_NEG)
end

--- define pthread.thread metatable
--- @class pthread.thread
--- @field join fun(self: pthread.thread):(ok:boolean, err:any, again:boolean)
--- @field cancel fun(self: pthread.thread, notify: boolean?):(ok:boolean, err:any)
--- @field status fun(self: pthread.thread):(status:string, errmsg:string)
--- @field fd fun(self: pthread.thread):integer

--- @class pthread
--- @field private thread pthread.thread
local Pthread = {}

--- init
--- @param newfn fun(src:string, ...:pthread.thread.queue):(pthread.thread?, any, boolean?)
--- @param src string
--- @param ... pthread.channel
--- @return pthread? self
--- @return any err
--- @return boolean? again
function Pthread:init(newfn, src, ...)
    --- @type pthread.channel[]|pthread.thread.queue[]
    local qs = {
        ...,
    }
    for i = 1, select('#', ...) do
        local ch = qs[i]
        if not instanceof(ch, 'pthread.channel') then
            error('invalid argument #' .. i + 1 ..
                      ': expected pthread.channel, got ' .. tostring(ch))
        end
        qs[i] = ch.queue
    end

    local thread, err, again = newfn(src, unpack(qs))
    if not thread then
        return nil, err, again
    end
    self.thread = thread
    return self
end

--- join
--- @param sec number?
--- @return boolean ok
--- @return any err
--- @return boolean? timeout
function Pthread:join(sec)
    assert(sec == nil or is_finite(sec), 'sec must be finite number or nil')

    local thread = self.thread
    local deadline
    local ok, err, again = thread:join()
    while again do
        if sec then
            deadline = deadline or acquire_deadline(sec)
            local done, remain = deadline:is_done()
            if done then
                release_deadline(deadline)
                return false, nil, true
            end
            sec = remain
        end

        -- wait until the thread terminates
        local fd, perr, timeout = poll_wait_readable(thread:fd(), sec)
        if not fd then
            release_deadline(deadline)
            return false, perr, timeout
        end
        ok, err, again = thread:join()
    end

    release_deadline(deadline)
    return ok, err
end

--- cancel
--- @param notify boolean?
--- @return boolean ok
--- @return any err
function Pthread:cancel(notify)
    return self.thread:cancel(notify)
end

--- status
--- @return string status
--- @return string errmsg
function Pthread:status()
    return self.thread:status()
end

Pthread = require('metamodule').new(Pthread)

local LUA_VERSION = tonumber(match(_VERSION, 'Lua (.+)$'))
local LOADFN = LUA_VERSION <= 5.1 and loadstring or load
local STARTFN = {
    [[
-- wrap pthread.queue arguments in pthread.channel
local unpack = unpack or table.unpack
_G.PTHREAD_ARG = {
    self = ...,
    channel = {}
}
do
    local wrap_channel = require('pthread.channel').wrap
    local channel = _G.PTHREAD_ARG.channel
    local queues = {select(2, ...)}
    for i = 1, #queues do
        channel[i] = wrap_channel(queues[i])
    end
end
]],
    '-- load and run user defined function',
    'fn = assert(' .. (LUA_VERSION <= 5.1 and 'loadstring' or 'load') .. '(',
    '',
    '))',
    'fn(_G.PTHREAD_ARG.self, unpack(_G.PTHREAD_ARG.channel))',
}

--- new
--- @param str string
--- @param ... pthread.channel
--- @return pthread? self
--- @return any err
--- @return boolean? again
local function new(str, ...)
    -- evaluate the given string as a lua script
    local fn, err = LOADFN(str)
    if not fn then
        return nil, EINVAL:new(err)
    end
    -- insert the given string into STARTFN
    STARTFN[4] = format('%q', str)
    local src = concat(STARTFN, '\n')
    return Pthread(new_thread, src, ...)
end

--- new_with_func
--- @param fn fun(pthread.self, ...:pthread.channel)
--- @param ... pthread.channel
local function new_with_func(fn, ...)
    local str = dump(fn)
    return new(str, ...)
end

--- new_with_file
--- @param filename string
--- @param ... pthread.channel
--- @return pthread? self
--- @return any err
--- @return boolean? again
local function new_with_file(filename, ...)
    local file, err = open(filename, 'r')
    if not file then
        return nil, EINVAL:new(err)
    end
    local str
    str, err = file:read('*a')
    file:close()
    if not str then
        return nil, err
    end

    return new(str, ...)
end

--- clone
--- @param basedir string?
--- @param ... pthread.channel
--- @return pthread? self
--- @return any err
--- @return boolean? again
local function clone(basedir, ...)
    assert(basedir == nil or type(basedir) == 'string',
           'basedir must be string or nil')

    local filename = sub(getinfo(2, 'S').source, 2)
    if basedir and sub(filename, 1, 1) ~= '/' then
        -- prepend basedir to relative path
        filename = basedir .. '/' .. filename
    end

    return new_with_file(filename, ...)
end

return {
    new = new,
    new_with_func = new_with_func,
    new_with_file = new_with_file,
    clone = clone,
}
