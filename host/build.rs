fn main() {
    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if os == "macos" {
        println!("cargo:rerun-if-changed=src/platform/macos_shim.m");
        cc::Build::new()
            .file("src/platform/macos_shim.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wall")
            .flag("-Wno-unused-parameter")
            .compile("ipd_mac_shim");
        for fw in ["Foundation", "CoreGraphics", "ScreenCaptureKit", "CoreAudio", "VideoToolbox", "CoreMedia", "CoreVideo"] {
            println!("cargo:rustc-link-lib=framework={fw}");
        }
    }
}
