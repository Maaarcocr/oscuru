-- Starts with Lightroom: says it is alive, then checks the queue every two seconds.
local LrTasks = import "LrTasks"
local State = require "State"
local Runner = require "Runner"

LrTasks.startAsyncTask(function()
    Runner.announce()
    while not State.stopping do
        Runner.runIfAsked(false)
        LrTasks.sleep(2)
    end
end, "Oscuru renders: watching the queue")
