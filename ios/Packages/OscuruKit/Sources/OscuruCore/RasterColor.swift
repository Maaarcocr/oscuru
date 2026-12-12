extension RenderPlan.RawDevelopment {
    /// Linear Rec. 709 (D65) to the renderer's linear ProPhoto (D50). A processed file has
    /// already had its white set by the camera. Treat 6500 K, tint 0 as the neutral setting.
    /// The fallback RAW decoder sets white itself and only needs the calibration here.
    package func rasterMatrix(whiteBalanced: Bool = false) -> [Double] {
        var matrix = ProfileTables.toProPhoto(0)
        let values = [
            "RedHue": redHue, "RedSaturation": redSaturation, "GreenHue": greenHue, "GreenSaturation": greenSaturation,
            "BlueHue": blueHue, "BlueSaturation": blueSaturation,
        ]
        if values.values.contains(where: { $0 != 0 }) {
            var develop = Develop.photo
            if (try? develop.set(.object(values.mapValues { .number($0) }), path: "calibration")) != nil,
                let calibration = ColorPipeline.calibrationMatrix(develop)
            {
                matrix = ProfileTables.multiply(matrix, calibration)
            }
        }
        if !whiteBalanced, case .temperature(let kelvin, let tint) = whiteBalance,
            let adapt = CameraColorSpec.mapWhite(
                from: WhiteTemperature(kelvin: kelvin, tint: tint).chromaticity,
                to: WhiteTemperature(kelvin: 6500, tint: 0).chromaticity)
        {
            let xyz = ProfileTables.rgbToXYZ([[0.64, 0.33], [0.30, 0.60], [0.15, 0.06]], white: [0.3127, 0.3290])
            let balance = ProfileTables.multiply(ProfileTables.invert(xyz), ProfileTables.multiply(adapt.values, xyz))
            matrix = ProfileTables.multiply(matrix, balance)
        }
        return matrix
    }
}
