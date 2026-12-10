-- Runs the plugin's Runner against a pretend Lightroom, to catch mistakes before the trial.
--   HOME=<tmp> lua5.1 tools/lightroom/test/mock_run.lua <plugin dir> <root>
-- <root> must be $HOME/oscuru-calibration, holding queue/jobs.json and the sources it names.
-- The pretend export writes the settings a photo had as the "TIFF", so the test can read them.
local pluginDir, root = arg[1], arg[2]
package.path = pluginDir .. "/?.lua;" .. package.path

local function shell(cmd) assert(os.execute(cmd) == 0, cmd) end
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function exists(p)
    local f = io.open(p, "rb")
    if f then f:close(); return "file" end
    if os.execute("test -d " .. q(p)) == 0 then return "directory" end
    return false
end

local JSON = require "JSON"
local presetSettings = { Exposure2012 = 0.7 }
local preset = { getName = function() return "Warm" end, getUuid = function() return "P1" end, getSetting = function() return presetSettings end }
local folder = { getName = function() return "Color" end, getDevelopPresets = function() return { preset } end }

local imports, photosByPath = 0, {}
local function newPhoto(path)
    local settings = { Exposure2012 = 0, CameraProfile = "Adobe Color", WhiteBalance = "As Shot", Sharpness = 40 }
    local photo = { path = path }
    function photo:applyDevelopSettings(s)
        for k, v in pairs(s) do settings[k] = v end
        -- As Lightroom does: a temperature or tint of its own makes the white balance Custom.
        if s.Temperature ~= nil or s.Tint ~= nil then settings.WhiteBalance = "Custom" end
    end
    function photo:applyDevelopPreset(p)
        for k, v in pairs(p:getSetting()) do settings[k] = v end
        settings.Mask = "from preset"
    end
    function photo:getDevelopSettings()
        local c = {}
        for k, v in pairs(settings) do c[k] = v end
        return c
    end
    function photo:getRawMetadata(what) if what == "dimensions" then return { width = 4032, height = 3024 } end end
    return photo
end

local catalog = {}
local writing = false
function catalog:withWriteAccessDo(_, fn)
    assert(not writing, "nested write access")
    writing = true
    fn(self)
    writing = false
end
function catalog:findPhotoByPath(p) return photosByPath[p] end
function catalog:addPhoto(p)
    assert(writing, "addPhoto outside write access")
    assert(not photosByPath[p], "imported twice: " .. p)
    imports = imports + 1
    photosByPath[p] = newPhoto(p)
    return photosByPath[p]
end

local fakes = {
    LrApplication = {
        activeCatalog = function() return catalog end,
        developPresetFolders = function() return { folder } end,
        versionString = function() return "pretend 14" end,
    },
    LrDate = { currentTime = (function() local t = os.time(); return function() t = t + 1; return t end end)(), timeToW3CDate = function(t) return tostring(t) end },
    LrTasks = { pcall = pcall, sleep = function() end, startAsyncTask = function(fn) fn() end },
    LrPathUtils = {
        child = function(a, b) return a .. "/" .. b end,
        parent = function(p) return (p:gsub("/[^/]*$", "")) end,
        extension = function(p) return p:match("%.([^./]+)$") or "" end,
        getStandardFilePath = function(what) assert(what == "home"); return os.getenv("HOME") end,
    },
    LrFileUtils = {
        exists = exists,
        createAllDirectories = function(p) shell("mkdir -p " .. q(p)) end,
        delete = function(p) shell("rm -rf " .. q(p)); return true end,
        move = function(a, b) return os.rename(a, b) end,
        copy = function(a, b) return os.execute("cp " .. q(a) .. " " .. q(b)) == 0 end,
        readFile = function(p)
            local f = io.open(p, "rb")
            if not f then return nil end
            local s = f:read("*a"); f:close(); return s
        end,
    },
    LrExportSession = function(args)
        local session = {}
        local out = {}
        function session:doExportOnCurrentTask()
            for _, photo in ipairs(args.photosToExport) do
                local s = args.exportSettings
                assert(s.LR_format == "TIFF" and s.LR_export_bitDepth == 16)
                local file = s.LR_export_destinationPathPrefix .. "/render.tif"
                local f = assert(io.open(file, "wb"))
                f:write(JSON.encode({ settings = photo:getDevelopSettings(), export = s, source = photo.path }))
                f:close()
                out[#out + 1] = file
            end
        end
        function session:renditions()
            local i = 0
            return function()
                i = i + 1
                if out[i] then return i, { waitForRender = function() return true, out[i] end } end
            end
        end
        return session
    end,
}
function import(name) return assert(fakes[name], "no fake for " .. name) end

local Runner = require "Runner"
Runner.announce()
assert(exists(root .. "/out/alive.json"), "no alive.json")
local presets = JSON.decode(fakes.LrFileUtils.readFile(root .. "/out/presets.json"))
assert(presets[1].uuid == "P1" and presets[1].settings.Exposure2012 == 0.7, "presets.json")

-- Nothing happens without queue/go.
Runner.runIfAsked(false)
assert(not exists(root .. "/out/manifest.jsonl"), "ran without go")

local function run()
    local f = io.open(root .. "/queue/go", "w"); f:write("go"); f:close()
    Runner.runIfAsked(false)
    assert(not exists(root .. "/queue/go"), "go left behind")
    assert(exists(root .. "/out/finished"), "no finished marker")
    local err = fakes.LrFileUtils.readFile(root .. "/out/run-error.txt")
    assert(not err, "run error: " .. tostring(err))
end
run()

local queue = JSON.decode(fakes.LrFileUtils.readFile(root .. "/queue/jobs.json"))
local function render(id) return JSON.decode(assert(fakes.LrFileUtils.readFile(root .. "/out/renders/" .. id .. ".tif"), "no render for " .. id)) end
for _, job in ipairs(queue.jobs) do
    local r = render(job.id)
    for k, v in pairs(job.settings) do
        if type(v) ~= "table" then assert(r.settings[k] == v, job.id .. ": " .. k) end
    end
    local base = queue.bases[job.base or "raw"]
    for k, v in pairs(base) do
        if job.settings[k] == nil and not job.preset then assert(r.settings[k] == v, job.id .. ": base " .. k .. " is " .. tostring(r.settings[k])) end
    end
    if job.preset then assert(r.settings.Mask == "from preset" and r.settings.Exposure2012 == 0.7, job.id .. ": preset not applied") end
    if job.look then assert(r.settings.Look and r.settings.Look.UUID == job.look.UUID, job.id .. ": look not applied") end
    if job.clearLook then assert(type(r.settings.Look) == "table" and next(r.settings.Look) == nil, job.id .. ": look not cleared") end
    if not job.preset and not job.look and not job.clearLook then assert(r.settings.Mask == nil and r.settings.Look == nil, job.id .. ": leftovers from a preset or look") end
    if job.size and job.size.crop100 then
        assert(r.settings.HasCrop == true and math.abs((r.settings.CropRight - r.settings.CropLeft) - 1024 / 4032) < 1e-9, job.id .. ": crop")
        assert(r.export.LR_size_doConstrain == false, job.id .. ": crop must export at full size")
    elseif job.size and job.size.full then
        assert(r.export.LR_size_doConstrain == false, job.id .. ": full size")
    else
        assert(r.export.LR_size_maxWidth == 1024, job.id .. ": size")
    end
    assert(r.export.LR_export_colorSpace == (job.colorSpace or "ProPhotoRGB"), job.id .. ": colour space")
end
local lines = 0
for line in io.lines(root .. "/out/manifest.jsonl") do
    local entry = JSON.decode(line)
    assert(entry.ok, entry.id .. ": " .. tostring(entry.error))
    lines = lines + 1
end
assert(lines == #queue.jobs, "manifest has " .. lines .. " lines for " .. #queue.jobs .. " jobs")

-- A second run skips what is there and renders only what was deleted.
os.remove(root .. "/out/renders/" .. queue.jobs[1].id .. ".tif")
run()
local status = JSON.decode(fakes.LrFileUtils.readFile(root .. "/out/status.json"))
assert(status.done == 1 and status.skipped == #queue.jobs - 1 and status.failed == 0, "restart: " .. JSON.encode(status))
print(string.format("ok: %d jobs, %d imports", #queue.jobs, imports))
