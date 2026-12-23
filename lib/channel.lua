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
local find = string.find
local type = type
local tostring = tostring
local poll = require('gpoll')
local pollable = poll.pollable
local poll_wait_readable = poll.wait_readable
local poll_unwait_readable = poll.unwait_readable

--- @type fun(maxitem: integer?):(queue: pthread.thread.queue?, err: any)
local new_queue = require('pthread.thread').queue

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

--- define pthread.thread.queue metatable
--- @class pthread.thread.queue
--- @field close fun(self: pthread.thread.queue)
--- @field nref fun(self: pthread.thread.queue):integer
--- @field maxitem fun(self: pthread.thread.queue):integer
--- @field len fun(self: pthread.thread.queue):integer
--- @field fd_readable fun(self: pthread.thread.queue):integer
--- @field fd_writable fun(self: pthread.thread.queue):integer
--- @field push fun(self: pthread.thread.queue, value:boolean|number|string|lightuserdata):(id:integer, err:any, again:boolean)
--- @field pop fun(self: pthread.thread.queue):(value:any, err:any, again:boolean)
--- @field pop_match fun(self: pthread.thread.queue, id:integer):(value:any, err:any)

--- @class pthread.channel
--- @field private queue pthread.thread.queue
local Channel = {}

--- init
--- @param queue pthread.thread.queue
--- @return pthread.channel? self
--- @return any err
function Channel:init(queue)
    if type(queue) ~= 'userdata' or
        not find(tostring(queue), '^pthread%.thread%.queue: ') then
        error('queue must be pthread.thread.queue')
    end

    self.queue = queue --[[@as pthread.thread.queue]]
    return self
end

--- close
function Channel:close()
    if pollable() then
        poll_unwait_readable(self.queue:fd_writable())
    end
    self.queue:close()
end

--- wait_readable
--- @private
--- @param sec number?
--- @return boolean ok
--- @return any err
--- @return boolean? timeout
function Channel:wait_readable(sec)
    return poll_wait_readable(self.queue:fd_readable(), sec)
end

--- wait_writable
--- @private
--- @param sec number?
--- @return boolean ok
--- @return any err
--- @return boolean? timeout
function Channel:wait_writable(sec)
    return poll_wait_readable(self.queue:fd_writable(), sec)
end

--- nref
--- @return integer nref
function Channel:nref()
    return self.queue:nref()
end

--- len
--- @return integer len
function Channel:len()
    return self.queue:len()
end

--- push
--- @param value boolean|number|string|lightuserdata
--- @param sec number?
--- @return boolean ok
--- @return any err
--- @return boolean? again
function Channel:push(value, sec)
    assert(sec == nil or is_finite(sec), 'sec must be finite number or nil')

    local queue = self.queue
    local deadline
    local id, err, again = queue:push(value)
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

        -- wait for writable
        local ok, perr, timeout = self:wait_writable(sec)
        if not ok then
            release_deadline(deadline)
            return false, perr, timeout
        end
        id, err, again = queue:push(value)
    end

    if not id then
        release_deadline(deadline)
        return false, err
    elseif queue:maxitem() ~= 1 then
        release_deadline(deadline)
        return true
    end

    -- act like the channel of the Go language
    -- wait until the value is taken by other thread
    if sec then
        -- the time spent waiting for the channel to be writable is included
        deadline = deadline or acquire_deadline(sec)
        sec = deadline:remain()
        release_deadline(deadline)
    end
    local ok
    ok, err = self:wait_writable(sec)
    if ok then
        return true
    elseif err then
        return false, err
    elseif self:len() == 0 then
        -- timeout, but the value has already been taken by other thread
        return true
    end

    -- remove the pushed value
    value, err = queue:pop_match(id)
    if value ~= nil then
        -- timeout
        return false, nil, true
    elseif err then
        return false, err
    end
    -- the value has already been taken by other thread
    return true
end

--- pop
--- @param sec number?
--- @return any value
--- @return any err
--- @return boolean? timeout
function Channel:pop(sec)
    assert(sec == nil or is_finite(sec), 'sec must be finite number or nil')

    local queue = self.queue
    local deadline
    local val, err, again = queue:pop()
    while again do
        if sec then
            deadline = deadline or acquire_deadline(sec)
            local done, remain = deadline:is_done()
            if done then
                release_deadline(deadline)
                return nil, nil, true
            end
            sec = remain
        end

        -- wait for readable
        local ok, perr, timeout = self:wait_readable(sec)
        if not ok then
            release_deadline(deadline)
            return nil, perr, timeout
        end
        val, err, again = queue:pop()
    end

    release_deadline(deadline)
    return val, err
end

Channel = require('metamodule').new(Channel)

--- new
--- @param maxitem integer?
--- @return pthread.channel? self
--- @return any err
local function new(maxitem)
    local queue, err = new_queue(maxitem)
    if not queue then
        return nil, err
    end
    return Channel(queue)
end

return {
    new = new,
    wrap = Channel,
}

