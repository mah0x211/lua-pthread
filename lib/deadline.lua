--
-- Copyright (C) 2026 Masatoshi Fukunaga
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
--- Pool of time.clock.deadline objects shared by channels and threads, so a
--- call that has to wait reuses a released deadline instead of allocating one.
--- Each Lua state, and therefore each thread, has its own pool.
local next = next
local setmetatable = setmetatable
local new_deadline = require('time.clock.deadline').new

--- @class time.clock.deadline
--- @field time fun(time.clock.deadline):number
--- @field remain fun(time.clock.deadline):number
--- @field is_done fun(time.clock.deadline):(boolean, number)
--- @field restart fun(time.clock.deadline, sec: number):number

--- Number of functions that take a deadline from this pool, each holding at
--- most one per call; this many deadlines are kept for reuse.
--- Update it when such a function is added or removed.
local POOL_SIZE = 3

--- deadlines kept for reuse
--- @type table<time.clock.deadline, true>
local Pool = {}
local NPool = 0

--- deadlines released while the pool is full; the garbage collector reclaims
--- them unless they are taken again first
--- @type table<time.clock.deadline, true>
local Weak = setmetatable({}, {
    __mode = 'k',
})

--- acquire returns a deadline that expires after sec seconds, reusing a
--- released one when available.
--- @param sec number
--- @return time.clock.deadline deadline
local function acquire(sec)
    local deadline = next(Pool)
    if deadline then
        Pool[deadline] = nil
        NPool = NPool - 1
    else
        deadline = next(Weak)
        if not deadline then
            return (new_deadline(sec))
        end
        Weak[deadline] = nil
    end
    deadline:restart(sec)
    return deadline
end

--- release returns a deadline for reuse. nil is ignored, and so is a deadline
--- that has already been released, so it cannot be handed out twice.
--- @param deadline time.clock.deadline?
local function release(deadline)
    if deadline == nil or Pool[deadline] or Weak[deadline] then
        return
    elseif NPool < POOL_SIZE then
        Pool[deadline] = true
        NPool = NPool + 1
    else
        Weak[deadline] = true
    end
end

return {
    POOL_SIZE = POOL_SIZE,
    acquire = acquire,
    release = release,
}
