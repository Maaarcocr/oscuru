-- Works through queue/jobs.json. For each job: a fresh copy of its photo with the base settings,
-- the job's settings over them, a preset or a profile look if the job names one, and one export
-- to out/renders/<id>.tif. A job whose file exists is skipped, so a run can be restarted.
local LrApplication = import "LrApplication"
local LrDate = import "LrDate"
local LrExportSession = import "LrExportSession"
local LrFileUtils = import "LrFileUtils"
local LrPathUtils = import "LrPathUtils"
local LrTasks = import "LrTasks"

local JSON = require "JSON"
local State = require "State"

local Runner = {}

local root = LrPathUtils.child(LrPathUtils.getStandardFilePath("home"), "oscuru-calibration")
local function path(...)
    local p = root
    for _, part in ipairs({ ... }) do p = LrPathUtils.child(p, part) end
    return p
end

local function writeFile(file, text)
    LrFileUtils.createAllDirectories(LrPathUtils.parent(file))
    local f = assert(io.open(file, "wb"))
    f:write(text)
    f:close()
end

local function appendLine(file, text)
    LrFileUtils.createAllDirectories(LrPathUtils.parent(file))
    local f = assert(io.open(file, "ab"))
    f:write(text, "\n")
    f:close()
end

local function copyTable(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do c[k] = copyTable(v) end
    return c
end

local function merge(into, from)
    for k, v in pairs(from or {}) do into[k] = copyTable(v) end
    return into
end

local function withWrite(name, fn)
    local catalog = LrApplication.activeCatalog()
    local result
    catalog:withWriteAccessDo(name, function() result = fn(catalog) end, { timeout = 300 })
    return result
end

-- Every develop preset Lightroom has, with its settings: what we validate imports against.
local function presetList()
    local list = {}
    for _, folder in ipairs(LrApplication.developPresetFolders()) do
        for _, preset in ipairs(folder:getDevelopPresets()) do
            local ok, settings = LrTasks.pcall(function() return preset:getSetting() end)
            list[#list + 1] = {
                folder = folder:getName(),
                name = preset:getName(),
                uuid = preset:getUuid(),
                settings = ok and settings or nil,
            }
        end
    end
    return list
end

local function findPreset(wanted)
    for _, folder in ipairs(LrApplication.developPresetFolders()) do
        for _, preset in ipairs(folder:getDevelopPresets()) do
            if preset:getUuid() == wanted or (folder:getName() .. "/" .. preset:getName()) == wanted then return preset end
        end
    end
    return nil
end

function Runner.announce()
    local ok, err = LrTasks.pcall(function()
        writeFile(path("out", "alive.json"), JSON.encode({
            plugin = "Oscuru renders 1.0",
            lightroom = LrApplication.versionString(),
            time = LrDate.timeToW3CDate(LrDate.currentTime()),
        }))
        writeFile(path("out", "presets.json"), JSON.encode(presetList()))
    end)
    if not ok then writeFile(path("out", "alive-error.txt"), tostring(err)) end
end

-- Every job gets its own copy of its photo, imported fresh, with the base settings applied:
-- putting a shared photo back to its baseline missed settings Lightroom leaves out when they are
-- at their default (a smoke run's second baseline came out different from the first).
local function importPhoto(file, base)
    local photo = withWrite("Oscuru: import", function(catalog)
        if catalog:findPhotoByPath(file) then error("already in the catalog: " .. file) end
        return catalog:addPhoto(file)
    end)
    if not photo then error("could not import " .. file) end
    withWrite("Oscuru: base", function() photo:applyDevelopSettings(copyTable(base or {}), "Oscuru base") end)
    return photo
end

-- Copies live in a folder of their own for each run: a path Lightroom has seen before brings
-- back that photo's old catalog entry, and looks applied to those did not take.
local runFolder = "run"

local function photoFor(job, bases)
    local base = (bases or {})[job.base or "raw"] or {}
    local source = path(job.source)
    if not LrFileUtils.exists(source) then error("missing source " .. job.source) end
    local copy = path("work", runFolder, job.id .. "." .. LrPathUtils.extension(source))
    LrFileUtils.createAllDirectories(path("work", runFolder))
    if LrFileUtils.exists(copy) then LrFileUtils.delete(copy) end
    assert(LrFileUtils.copy(source, copy), "could not copy " .. source)
    return importPhoto(copy, base), copy
end

local function exportSettings(job, defaults, photo, folder)
    local settings = {
        LR_format = "TIFF",
        LR_export_bitDepth = 16,
        LR_export_colorSpace = job.colorSpace or defaults.colorSpace or "ProPhotoRGB",
        LR_tiff_compressionMethod = defaults.compression or "compressionMethod_ZIP",
        LR_tiff_preserveTransparency = false,
        LR_outputSharpeningOn = false,
        LR_export_destinationType = "specificFolder",
        LR_export_destinationPathPrefix = folder,
        LR_export_useSubfolder = false,
        LR_collisionHandling = "overwrite",
        LR_reimportExportedPhoto = false,
        LR_renamingTokensOn = false,
        LR_minimizeEmbeddedMetadata = true,
        LR_removeLocationMetadata = true,
        LR_includeVideoFiles = false,
        LR_useWatermark = false,
        LR_size_doConstrain = false,
    }
    local size = job.size or defaults.size or { longEdge = 1024 }
    if size.longEdge then
        settings.LR_size_doConstrain = true
        settings.LR_size_doNotEnlarge = true
        settings.LR_size_resizeType = "longEdge"
        settings.LR_size_units = "pixels"
        settings.LR_size_maxWidth = size.longEdge
        settings.LR_size_maxHeight = size.longEdge
    end
    return merge(settings, defaults.lightroom)
end

-- A crop of `px` pixels a side around (cx, cy), at full size: for grain, sharpening and noise,
-- which a smaller export would hide.
local function cropSettings(photo, crop)
    local dims = photo:getRawMetadata("dimensions") or {}
    local width, height = dims.width or 4032, dims.height or 3024
    local fw, fh = math.min(1, crop.px / width), math.min(1, crop.px / height)
    local cx, cy = crop.cx or 0.5, crop.cy or 0.5
    local left = math.max(0, math.min(1 - fw, cx - fw / 2))
    local top = math.max(0, math.min(1 - fh, cy - fh / 2))
    return { HasCrop = true, CropLeft = left, CropTop = top, CropRight = left + fw, CropBottom = top + fh, CropAngle = 0 }
end

-- The whole look Lightroom gives back after applying one by name and UUID, by UUID: a rendered
-- file (the HALD) takes a look only in that full shape, so its jobs come after a photo's.
local fullLooks = {}

local function render(job, file, defaults)
    local photo, copy = photoFor(job, defaults.bases)
    local settings = copyTable(job.settings or {})
    if job.size and job.size.crop100 then merge(settings, cropSettings(photo, job.size.crop100)) end
    if job.look then
        local full = job.look.UUID and fullLooks[job.look.UUID]
        settings.Look = copyTable(full or job.look)
        if full and job.look.Amount then settings.Look.Amount = job.look.Amount end
    end
    if job.clearLook then settings.Look = {} end
    -- White balance: on a newly imported photo, temperature and tint sent with (or right after)
    -- WhiteBalance = "Custom" came back as Lightroom's own Custom values. So WhiteBalance is not
    -- sent; temperature and tint go in on their own, after the rest has settled (Lightroom turns
    -- the white balance to Custom itself), and are checked and sent again until they hold.
    local balance = nil
    if settings.Temperature ~= nil or settings.Tint ~= nil then
        balance = { Temperature = settings.Temperature, Tint = settings.Tint }
        settings.Temperature, settings.Tint = nil, nil
        if settings.WhiteBalance == "Custom" then settings.WhiteBalance = nil end
    end
    withWrite("Oscuru: settings", function()
        photo:applyDevelopSettings(settings, "Oscuru " .. job.id)
        if job.preset then
            local preset = findPreset(job.preset)
            if not preset then error("no preset " .. job.preset) end
            photo:applyDevelopPreset(preset)
        end
    end)
    if balance then
        for attempt = 1, 5 do
            LrTasks.sleep(0.3 * attempt)
            withWrite("Oscuru: white balance", function() photo:applyDevelopSettings(copyTable(balance), "Oscuru white balance") end)
            LrTasks.sleep(0.3)
            local now = photo:getDevelopSettings()
            local held = true
            for name, value in pairs(balance) do
                if now[name] ~= value then held = false end
            end
            if held then break end
            if attempt == 5 then error("white balance did not hold: asked " .. JSON.encode(balance) .. ", got " .. JSON.encode({ Temperature = now.Temperature, Tint = now.Tint, WhiteBalance = now.WhiteBalance })) end
        end
    end
    local folder = path("work", "export-" .. job.id)
    if LrFileUtils.exists(folder) then LrFileUtils.delete(folder) end
    LrFileUtils.createAllDirectories(folder)
    local exportJob = copyTable(job)
    if exportJob.size and exportJob.size.crop100 then exportJob.size = { full = true } end
    local session = LrExportSession({ photosToExport = { photo }, exportSettings = exportSettings(exportJob, defaults, photo, folder) })
    session:doExportOnCurrentTask()
    local rendered
    for _, rendition in session:renditions() do
        local ok, result = rendition:waitForRender()
        if not ok then error("render failed: " .. tostring(result)) end
        rendered = result
    end
    if not rendered then error("nothing rendered") end
    LrFileUtils.createAllDirectories(LrPathUtils.parent(file))
    if LrFileUtils.exists(file) then LrFileUtils.delete(file) end
    assert(LrFileUtils.move(rendered, file), "could not move " .. rendered)
    LrFileUtils.delete(folder)
    local final = photo:getDevelopSettings()
    if job.look and job.look.UUID and type(final.Look) == "table" and final.Look.UUID == job.look.UUID and final.Look.Parameters then
        fullLooks[job.look.UUID] = final.Look
    end
    LrFileUtils.delete(copy)
    return final
end

local function writeStatus(status)
    writeFile(path("out", "status.json"), JSON.encode(status))
end

function Runner.runIfAsked(force)
    if State.running then return end
    local go = path("queue", "go")
    if not force and not LrFileUtils.exists(go) then return end
    State.running = true
    runFolder = "run-" .. string.format("%d", LrDate.currentTime())
    local ok, err = LrTasks.pcall(function()
        local text = LrFileUtils.readFile(path("queue", "jobs.json"))
        if not text then error("no queue/jobs.json") end
        local queue = JSON.decode(text)
        local defaults = { bases = queue.bases, colorSpace = queue.colorSpace, size = queue.size, compression = queue.compression, lightroom = queue.lightroom }
        local jobs = queue.jobs or {}
        local status = { total = #jobs, done = 0, skipped = 0, failed = 0, started = LrDate.timeToW3CDate(LrDate.currentTime()) }
        for index, job in ipairs(jobs) do
            if State.stopping then break end
            local file = path("out", "renders", job.id .. ".tif")
            if LrFileUtils.exists(file) then
                status.skipped = status.skipped + 1
            else
                status.current = job.id
                writeStatus(status)
                local started = LrDate.currentTime()
                local jobOk, result = LrTasks.pcall(render, job, file, defaults)
                local line = { id = job.id, ok = jobOk, seconds = LrDate.currentTime() - started }
                if jobOk then
                    status.done = status.done + 1
                    line.settings = result
                else
                    status.failed = status.failed + 1
                    line.error = tostring(result)
                end
                appendLine(path("out", "manifest.jsonl"), JSON.encode(line))
            end
            if index % 10 == 0 then writeStatus(status) end
        end
        status.current = nil
        status.finished = LrDate.timeToW3CDate(LrDate.currentTime())
        writeStatus(status)
    end)
    if not ok then writeFile(path("out", "run-error.txt"), tostring(err)) end
    if LrFileUtils.exists(go) then LrFileUtils.delete(go) end
    writeFile(path("out", "finished"), LrDate.timeToW3CDate(LrDate.currentTime()))
    State.running = false
end

return Runner
