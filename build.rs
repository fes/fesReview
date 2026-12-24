fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=native/Documents.m");
        cc::Build::new()
            .file("native/Documents.m")
            .flag("-fobjc-arc")
            .compile("fes_documents");
        println!("cargo:rustc-link-lib=framework=AppKit");
    }
}
