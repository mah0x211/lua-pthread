require('luacov')
local testcase = require('testcase')
local assert = require('assert')
local sleep = require('testcase.timer').sleep
local gpoll = require('gpoll')
local pthread = require('pthread')
local new_channel = require('pthread.channel').new
local pool = require('pthread.deadline')

function testcase.before_each()
    gpoll.set_poller()
end

function testcase.after_each()
    gpoll.set_poller()
end

--- each pool test loads its own instance so that the pool starts empty
local function load_pool()
    local loaded = package.loaded['pthread.deadline']
    package.loaded['pthread.deadline'] = nil
    local newpool = require('pthread.deadline')
    package.loaded['pthread.deadline'] = loaded
    return newpool
end

--- leave only one deadline in the pool shared by channels and threads, so
--- that an operation that takes a deadline restarts it
local function pool_only_one()
    for _ = 1, pool.POOL_SIZE do
        pool.acquire(1000)
    end
    -- drop the deadlines released while the pool was full
    collectgarbage('collect')
    collectgarbage('collect')
    local deadline = pool.acquire(1000)
    pool.release(deadline)
    return deadline, deadline:time()
end

function testcase.acquire_returns_a_deadline_for_sec()
    local deadline = load_pool().acquire(10)
    local done, sec = deadline:is_done()
    assert.is_false(done)
    assert.greater(sec, 5)
    assert.less_or_equal(sec, 10)
end

function testcase.acquire_reuses_a_released_deadline()
    local p = load_pool()
    local deadline = p.acquire(0)
    assert.is_true(deadline:is_done())
    p.release(deadline)

    -- test that the released deadline is restarted with the new duration
    local reused = p.acquire(10)
    assert.equal(reused, deadline)
    assert.is_false(reused:is_done())

    -- test that the deadline in use is not handed out again
    assert.not_equal(p.acquire(10), deadline)
end

function testcase.release_ignores_nil_and_released_deadline()
    local p = load_pool()
    p.release(nil)
    local deadline = p.acquire(10)
    p.release(deadline)
    p.release(deadline)

    -- test that a deadline released twice is not handed out to two callers
    assert.equal(p.acquire(10), deadline)
    assert.not_equal(p.acquire(10), deadline)
end

function testcase.deadlines_past_the_pool_size_are_reused_until_collected()
    local p = load_pool()
    local deadlines = {}
    local released = {}
    for i = 1, p.POOL_SIZE + 1 do
        deadlines[i] = p.acquire(10)
        released[deadlines[i]] = true
    end
    for i = 1, p.POOL_SIZE + 1 do
        p.release(deadlines[i])
    end
    -- test that every released deadline is reused
    for _ = 1, p.POOL_SIZE + 1 do
        local deadline = p.acquire(10)
        assert.is_true(released[deadline])
        released[deadline] = nil
    end

    -- test that the deadline past the pool size is collectable
    local probe = setmetatable({
        deadlines[p.POOL_SIZE + 1],
    }, {
        __mode = 'v',
    })
    for i = 1, p.POOL_SIZE + 1 do
        p.release(deadlines[i])
        deadlines[i] = nil
    end
    collectgarbage('collect')
    collectgarbage('collect')
    assert.is_nil(probe[1])
end

function testcase.operations_without_waiting_take_no_deadline()
    local ch = assert(new_channel(2))
    local th = assert(pthread.new(''))
    -- wait for the thread to terminate without joining it
    assert(gpoll.wait_readable(th.thread:fd(), 5))
    local deadline, time = pool_only_one()

    assert(ch:push('hello', 1))
    assert.equal(ch:pop(1), 'hello')
    assert(th:join(1))
    assert.equal(deadline:time(), time)
end

function testcase.operations_with_waiting_return_the_deadline()
    local full = assert(new_channel(2))
    assert(full:push('a'))
    assert(full:push('b'))
    local ch = assert(new_channel())
    local th = assert(pthread.new([[
        require('testcase.timer').sleep(0.3)
    ]]))

    for name, fn in pairs({
        push = function()
            return full:push('c', 0.01)
        end,
        push_until_received = function()
            return ch:push('a', 0.01)
        end,
        pop = function()
            local v, err, timeout = ch:pop(0.01)
            return v ~= nil, err, timeout
        end,
        join = function()
            return th:join(0.01)
        end,
    }) do
        local deadline, time = pool_only_one()
        local ok, err, timeout = fn()
        assert(not ok and not err and timeout, name .. ' did not time out')
        -- test that the pooled deadline was taken and returned
        assert(deadline:time() < time, name .. ' did not reuse the deadline')
        assert(pool.acquire(1) == deadline,
               name .. ' did not return the deadline')
    end
    assert(th:join())
end

function testcase.operations_with_wait_error_return_the_deadline()
    local ch = assert(new_channel())
    local th = assert(pthread.new([[
        require('testcase.timer').sleep(0.1)
    ]]))
    gpoll.set_poller({
        wait_readable = function()
            return nil, 'wait error'
        end,
    })
    for name, fn in pairs({
        push = function()
            return ch:push('a', 1)
        end,
        pop = function()
            local empty = assert(new_channel())
            return empty:pop(1)
        end,
        join = function()
            return th:join(1)
        end,
    }) do
        local deadline = pool_only_one()
        local ok, err, timeout = fn()
        assert(not ok and not timeout, name .. ' did not fail')
        assert.match(err, 'wait error')
        assert(pool.acquire(1) == deadline,
               name .. ' did not return the deadline')
    end
    gpoll.set_poller()
    sleep(0.1)
    assert(th:join())
end
