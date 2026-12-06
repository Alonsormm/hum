type Callback = extern "C" fn(i32) -> i32;

#[unsafe(no_mangle)]
pub extern "C" fn call_on_current_thread(callback: Callback) -> i32 {
    callback(21)
}

#[unsafe(no_mangle)]
pub extern "C" fn call_on_rust_thread(callback: Callback) -> i32 {
    std::thread::spawn(move || callback(21)).join().unwrap()
}
