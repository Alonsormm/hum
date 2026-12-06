use std::{
    cell::UnsafeCell,
    ffi::c_int,
    sync::atomic::{AtomicI32, Ordering},
};

const FRAMES: usize = 64;

struct PlanarBlock(UnsafeCell<[f32; 2 * FRAMES]>);

// A single native producer writes before releasing READY. Only Dart accesses
// the block afterward. The host reads only the returned status.
unsafe impl Sync for PlanarBlock {}

static BLOCK: PlanarBlock = PlanarBlock(UnsafeCell::new([0.0; 2 * FRAMES]));
static READY: AtomicI32 = AtomicI32::new(0);
static STATUS: AtomicI32 = AtomicI32::new(0);

unsafe extern "C" {
    fn pthread_main_np() -> c_int;
}

fn input_sample(channel: usize, frame: usize) -> f32 {
    if channel == 0 {
        frame as f32 / 64.0
    } else {
        -(frame as f32 + 1.0) / 128.0
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn probe_publish_input() {
    // This probe calls publish once on the host's producer thread.
    let block = unsafe { &mut *BLOCK.0.get() };
    for channel in 0..2 {
        for frame in 0..FRAMES {
            block[channel * FRAMES + frame] = input_sample(channel, frame);
        }
    }
    READY.store(1, Ordering::Release);
}

#[unsafe(no_mangle)]
pub extern "C" fn probe_take_block() -> *mut f32 {
    if READY.swap(0, Ordering::Acquire) == 1 {
        BLOCK.0.get().cast()
    } else {
        std::ptr::null_mut()
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn probe_submit_output() {
    // Dart has finished writing the block and does not access it again.
    let block = unsafe { &*BLOCK.0.get() };
    let matches = (0..2).all(|channel| {
        (0..FRAMES)
            .all(|frame| block[channel * FRAMES + frame] == 0.5 * input_sample(channel, frame))
    });
    let on_main_thread = unsafe { pthread_main_np() } != 0;
    let status = if on_main_thread {
        -2
    } else if matches {
        1
    } else {
        -1
    };
    STATUS.store(status, Ordering::Release);
}

#[unsafe(no_mangle)]
pub extern "C" fn probe_status() -> c_int {
    STATUS.load(Ordering::Acquire)
}
