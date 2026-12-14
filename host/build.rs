fn main() {
    // Monocypher: the same crypto code the iPad app uses (X25519, XChaCha20-Poly1305, BLAKE2b)
    println!("cargo:rerun-if-changed=../third_party/monocypher/monocypher.c");
    cc::Build::new()
        .file("../third_party/monocypher/monocypher.c")
        .include("../third_party/monocypher")
        .opt_level(3)
        .compile("monocypher");

    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if os == "macos" {
        println!("cargo:rerun-if-changed=src/platform/macos_shim.m");
        println!("cargo:rerun-if-changed=src/platform/macos_app.m");
        cc::Build::new()
            .file("src/platform/macos_shim.m")
            .file("src/platform/macos_app.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wall")
            .flag("-Wno-unused-parameter")
            .compile("ipd_mac_shim");
        for fw in ["Foundation", "AppKit", "ApplicationServices", "ServiceManagement", "CoreGraphics", "ScreenCaptureKit", "CoreAudio", "VideoToolbox", "CoreMedia", "CoreVideo"] {
            println!("cargo:rustc-link-lib=framework={fw}");
        }
    }
}
