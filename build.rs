// The icon resource is a Win32 PE thing; every other target (Android, Linux, wasm)
// must skip it. `cfg!(target_os)` in a build script reports the *host*, so the answer
// comes from cargo's own target env instead.
fn main() {
    println!("cargo:rerun-if-changed=app.ico");

    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }

    #[cfg(windows)]
    {
        let mut res = winresource::WindowsResource::new();
        res.set_icon("app.ico");
        res.compile().expect("compile Windows resources");
    }
}
