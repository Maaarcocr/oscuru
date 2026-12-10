-- Oscuru renders: renders a list of jobs (a photo and Lightroom develop settings) to TIFF files,
-- with no clicking. It loads by itself from Lightroom Classic's Modules folder, watches
-- ~/oscuru-calibration/queue, and works through jobs.json when a file called `go` appears there.
-- See tools/lightroom/README.md.
return {
    LrSdkVersion = 13.0,
    LrSdkMinimumVersion = 10.0,
    LrToolkitIdentifier = "com.oscuru.renders",
    LrPluginName = "Oscuru renders",
    LrInitPlugin = "Init.lua",
    LrShutdownPlugin = "Shutdown.lua",
    LrForceInitPlugin = true,
    LrLibraryMenuItems = {
        { title = "Oscuru: render the queue now", file = "RunNow.lua" },
    },
    VERSION = { major = 1, minor = 0, revision = 0 },
}
