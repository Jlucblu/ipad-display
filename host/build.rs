fn main() {
    // Monocypher: the same crypto code the iPad app uses (X25519, XChaCha20-Poly1305, BLAKE2b)
    println!("cargo:rerun-if-changed=../third_party/monocypher/monocypher.c");
    cc::Build::new()
        .file("../third_party/monocypher/monocypher.c")
        .include("../third_party/monocypher")
        .opt_level(3)
        .compile("monocypher");

    // libopus (system audio), vendored: the same code on every host and on the iPad
    println!("cargo:rerun-if-changed=../third_party/opus");
    let mut opus = cc::Build::new();
    for dir in ["src", "celt", "silk", "silk/float"] {
        for e in std::fs::read_dir(format!("../third_party/opus/{dir}")).expect("third_party/opus") {
            let p = e.unwrap().path();
            if p.extension().is_some_and(|x| x == "c") {
                opus.file(p);
            }
        }
    }
    for inc in ["include", "celt", "silk", "silk/float", "src"] {
        opus.include(format!("../third_party/opus/{inc}"));
    }
    opus.define("OPUS_BUILD", None)
        .define("USE_ALLOCA", None)
        .define("HAVE_LRINTF", None)
        .define("HAVE_LRINT", None)
        .opt_level(2)
        .warnings(false)
        .compile("opus");

    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if os == "macos" {
        println!("cargo:rerun-if-changed=src/platform/macos_shim.m");
        println!("cargo:rerun-if-changed=macos/ipd_encoder.h"); // included by the shim
        println!("cargo:rerun-if-changed=src/platform/macos_app.m");
        cc::Build::new()
            .file("src/platform/macos_shim.m")
            .file("src/platform/macos_app.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wall")
            .flag("-Wno-unused-parameter")
            .compile("ipd_mac_shim");
        for fw in ["Foundation", "AppKit", "ApplicationServices", "ServiceManagement", "IOKit", "CoreGraphics", "ScreenCaptureKit", "CoreAudio", "VideoToolbox", "CoreMedia", "CoreVideo"] {
            println!("cargo:rustc-link-lib=framework={fw}");
        }
    }
    if os == "linux" {
        // GStreamer runtime libraries, linked by their versioned names (no -dev packages needed)
        // direct PipeWire capture (frames + cursor metadata): needs libpipewire-0.3-dev
        println!("cargo:rerun-if-changed=src/platform/linux_pw.c");
        let pc = std::process::Command::new("pkg-config").args(["--cflags", "libpipewire-0.3"]).output().expect("pkg-config");
        let mut b = cc::Build::new();
        b.file("src/platform/linux_pw.c").opt_level(3).flag("-Wall").flag("-Wno-unused-parameter");
        for f in String::from_utf8_lossy(&pc.stdout).split_whitespace() {
            if let Some(i) = f.strip_prefix("-I") {
                b.include(i);
            } else {
                b.flag(f);
            }
        }
        b.compile("ipd_pw");
        println!("cargo:rustc-link-lib=pipewire-0.3");
        for lib in ["gstreamer-1.0", "gstapp-1.0", "gstvideo-1.0", "gobject-2.0", "glib-2.0"] {
            println!("cargo:rustc-link-lib=dylib:+verbatim=lib{lib}.so.0");
        }
    }
}
