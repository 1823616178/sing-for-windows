use std::path::PathBuf;

pub fn helper_binary_path() -> PathBuf {
    let test = std::env::current_exe().unwrap();
    // Cargo places tests in deps/ or build/<crate>/<hash>/out/.
    // The isolated Windows VM export uses deps/ alongside the helper.
    let dir = test.parent().unwrap();
    let profile = if dir.ends_with("out") {
        let build = dir.ancestors().nth(3).unwrap();
        assert!(build.ends_with("build"), "Unexpected test path: {test:?}");
        build.parent().unwrap()
    } else {
        assert!(dir.ends_with("deps"), "Unexpected test path: {test:?}");
        dir.parent().unwrap()
    };
    let exe = profile.join("chengliu-helper.exe");
    assert!(
        exe.is_file(),
        "Build the helper first (cargo build -p chengliu-windows-helper): {}",
        exe.display()
    );
    exe
}
