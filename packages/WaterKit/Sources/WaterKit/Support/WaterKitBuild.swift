/// How this copy of WaterKit was compiled.
public enum WaterKitBuild {
    /// Whether WaterKit was compiled with optimization. The apps build it optimized in Debug
    /// too (apps/apple/Tuist/Package.swift): unoptimized, the stroke analysis behind History's
    /// paddling metrics runs about 40 times slower than in a Release build.
    public static var isOptimized: Bool { !_isDebugAssertConfiguration() }
}
