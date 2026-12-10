-- Menu item: the same as creating queue/go, for when watching does not start.
local LrTasks = import "LrTasks"
local Runner = require "Runner"

LrTasks.startAsyncTask(function()
    Runner.runIfAsked(true)
end, "Oscuru renders")
