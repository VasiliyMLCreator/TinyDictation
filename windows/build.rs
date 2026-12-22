fn main() {
    #[cfg(windows)]
    {
        println!("cargo:rerun-if-changed=../assets/AppIcon.ico");
        let mut res = winresource::WindowsResource::new();
        res.set_icon("../assets/AppIcon.ico");
        res.set("ProductName", "TinyDictation");
        res.set("FileDescription", "TinyDictation — Local Liquid Glass Voice Dictation");
        res.set("OriginalFilename", "TinyDictation.exe");
        res.set("InternalName", "TinyDictation");
        if let Err(e) = res.compile() {
            println!("cargo:warning=Failed to embed Windows icon resource: {e}");
        }
    }
}
