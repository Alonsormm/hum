use std::ffi::{CStr, CString, OsStr};
use std::io::{self, ErrorKind, Read, Write};
use std::mem::{MaybeUninit, size_of_val};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::{ffi::OsStrExt, net::UnixStream};
use std::path::Path;
use std::ptr;
use std::slice;
use std::thread;
use std::time::{Duration, Instant};

const IPC_FD: RawFd = 3;
const STARTUP_TIMEOUT: Duration = Duration::from_secs(5);
const AUDIO_TIMEOUT: Duration = Duration::from_millis(100);
const EXIT_GRACE: Duration = Duration::from_millis(100);

unsafe extern "C" {
    fn _NSGetEnviron() -> *mut *mut *mut libc::c_char;
    fn posix_spawn_file_actions_addinherit_np(
        actions: *mut libc::posix_spawn_file_actions_t,
        fd: RawFd,
    ) -> libc::c_int;
}

pub struct Worker {
    stream: Option<UnixStream>,
    pid: libc::pid_t,
    state: StreamState,
}

enum StreamState {
    Ready,
    Processed,
    ResetPending,
}

impl Worker {
    pub fn start(sample_rate: u32, max_frames: u32) -> io::Result<Self> {
        let (host, child) = UnixStream::pair()?;
        let host = prepare_socket(host)?;
        let child = prepare_socket(child)?;
        host.set_nonblocking(true)?;

        let args = [
            worker_path()?,
            CString::new(sample_rate.to_string())?,
            CString::new(max_frames.to_string())?,
            CString::new(IPC_FD.to_string())?,
            c"--streaming".to_owned(),
        ];
        let pid = spawn_worker(&args, child.as_raw_fd())?;
        drop(child);

        let worker = Self {
            stream: Some(host),
            pid,
            state: StreamState::Ready,
        };
        let stream = worker.stream.as_ref().expect("worker was just created");
        let mut ready = [0; 4];
        read_all(stream, &mut ready, Instant::now() + STARTUP_TIMEOUT)?;
        if i32::from_ne_bytes(ready) != 1 {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "Invalid Hum worker handshake",
            ));
        }
        Ok(worker)
    }

    pub fn defer_reset(&mut self) {
        if matches!(self.state, StreamState::Processed) {
            self.state = StreamState::ResetPending;
        }
    }

    pub fn exchange(&mut self, frames: u32, audio: &mut [f32]) -> bool {
        let Some(stream) = self.stream.as_mut() else {
            return false;
        };
        // Every f32 bit pattern is valid. The exclusive byte slice covers exactly the samples
        // and is only used for native-endian Float32 I/O with the local Dart process.
        let bytes = unsafe {
            slice::from_raw_parts_mut(audio.as_mut_ptr().cast::<u8>(), size_of_val(audio))
        };
        let deadline = Instant::now() + AUDIO_TIMEOUT;
        // Zero frames is a control packet. Send it with the next audio request
        // so a host reset does not wait for the worker.
        let reset = if matches!(self.state, StreamState::ResetPending) {
            write_all(stream, &0_i32.to_ne_bytes(), deadline)
        } else {
            Ok(())
        };
        if reset
            .and_then(|()| write_all(stream, &frames.to_ne_bytes(), deadline))
            .and_then(|()| write_all(stream, bytes, deadline))
            .and_then(|()| read_all(stream, bytes, deadline))
            .is_ok()
        {
            self.state = StreamState::Processed;
            return true;
        }
        // A partial transaction cannot be retried without breaking framing. Release the
        // socket now and let deactivation reap the child outside the audio callback.
        self.stream = None;
        false
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.stream = None;
        if child_exited_within(self.pid, EXIT_GRACE) {
            return;
        }
        // The previous waitpid reported that this child is still running.
        unsafe { libc::kill(self.pid, libc::SIGTERM) };
        if !child_exited_within(self.pid, EXIT_GRACE) {
            unsafe { libc::kill(self.pid, libc::SIGKILL) };
            let _ = wait_for_child(self.pid, 0);
        }
    }
}

fn worker_path() -> io::Result<CString> {
    let mut info = MaybeUninit::<libc::Dl_info>::uninit();
    // dladdr searches the image containing this function and writes info on success.
    let found = unsafe { libc::dladdr(worker_path as *const libc::c_void, info.as_mut_ptr()) };
    if found == 0 {
        return Err(io::Error::new(
            ErrorKind::NotFound,
            "Could not locate VST3 module",
        ));
    }
    // The loader owns the null-terminated image path while this module is loaded.
    let module = unsafe { CStr::from_ptr(info.assume_init().dli_fname) };
    let worker = Path::new(OsStr::from_bytes(module.to_bytes())).with_file_name("hum_gain_worker");
    Ok(CString::new(worker.as_os_str().as_bytes())?)
}

fn prepare_socket(stream: UnixStream) -> io::Result<UnixStream> {
    let stream = if stream.as_raw_fd() <= IPC_FD {
        // Keep both socket endpoints clear of descriptors targeted by the child's file actions.
        let fd = unsafe { libc::fcntl(stream.as_raw_fd(), libc::F_DUPFD_CLOEXEC, IPC_FD + 1) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // fcntl returned a new descriptor owned by this function.
        UnixStream::from(unsafe { OwnedFd::from_raw_fd(fd) })
    } else {
        stream
    };
    let enabled: libc::c_int = 1;
    // setsockopt copies the stack value before returning. Apply to both ends so worker death
    // while writing cannot raise SIGPIPE in the DAW (and vice versa).
    let result = unsafe {
        libc::setsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            ptr::from_ref(&enabled).cast(),
            size_of_val(&enabled) as libc::socklen_t,
        )
    };
    if result == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(stream)
}

fn spawn_worker(args: &[CString], socket: RawFd) -> io::Result<libc::pid_t> {
    let mut actions = MaybeUninit::uninit();
    // Darwin initializes the opaque action list and attributes through these out parameters.
    spawn_result(unsafe { libc::posix_spawn_file_actions_init(actions.as_mut_ptr()) })?;
    let mut actions = SpawnActions(unsafe { actions.assume_init() });
    let mut attrs = MaybeUninit::uninit();
    spawn_result(unsafe { libc::posix_spawnattr_init(attrs.as_mut_ptr()) })?;
    let mut attrs = SpawnAttributes(unsafe { attrs.assume_init() });
    let mut pid = 0;
    let argv: Vec<_> = args
        .iter()
        .map(|arg| arg.as_ptr().cast_mut())
        .chain([ptr::null_mut()])
        .collect();

    // Initialize the child's descriptor table without inheriting unrelated host resources.
    // The pointers outlive posix_spawn, and the child receives its own descriptor table.
    unsafe {
        spawn_result(libc::posix_spawnattr_setflags(
            &mut attrs.0,
            libc::POSIX_SPAWN_CLOEXEC_DEFAULT as libc::c_short,
        ))?;
        for (fd, mode) in [
            (libc::STDIN_FILENO, libc::O_RDONLY),
            (libc::STDOUT_FILENO, libc::O_WRONLY),
        ] {
            spawn_result(libc::posix_spawn_file_actions_addopen(
                &mut actions.0,
                fd,
                c"/dev/null".as_ptr(),
                mode,
                0,
            ))?;
        }
        if libc::fcntl(libc::STDERR_FILENO, libc::F_GETFD) == -1 {
            spawn_result(libc::posix_spawn_file_actions_addopen(
                &mut actions.0,
                libc::STDERR_FILENO,
                c"/dev/null".as_ptr(),
                libc::O_WRONLY,
                0,
            ))?;
        } else {
            spawn_result(posix_spawn_file_actions_addinherit_np(
                &mut actions.0,
                libc::STDERR_FILENO,
            ))?;
        }
        spawn_result(libc::posix_spawn_file_actions_adddup2(
            &mut actions.0,
            socket,
            IPC_FD,
        ))?;
        spawn_result(libc::posix_spawn(
            &mut pid,
            args[0].as_ptr(),
            &actions.0,
            &attrs.0,
            argv.as_ptr(),
            *_NSGetEnviron(),
        ))?;
    }
    Ok(pid)
}

struct SpawnActions(libc::posix_spawn_file_actions_t);

impl Drop for SpawnActions {
    fn drop(&mut self) {
        // This guard is constructed only after successful initialization.
        unsafe { libc::posix_spawn_file_actions_destroy(&mut self.0) };
    }
}

struct SpawnAttributes(libc::posix_spawnattr_t);

impl Drop for SpawnAttributes {
    fn drop(&mut self) {
        // This guard is constructed only after successful initialization.
        unsafe { libc::posix_spawnattr_destroy(&mut self.0) };
    }
}

fn spawn_result(result: libc::c_int) -> io::Result<()> {
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(result))
    }
}

fn wait_for_child(pid: libc::pid_t, options: libc::c_int) -> io::Result<bool> {
    loop {
        // No status is needed. A positive return also reaps this child.
        let result = unsafe { libc::waitpid(pid, ptr::null_mut(), options) };
        if result >= 0 {
            return Ok(result != 0);
        }
        let error = io::Error::last_os_error();
        if error.kind() != ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

fn child_exited_within(pid: libc::pid_t, limit: Duration) -> bool {
    let deadline = Instant::now() + limit;
    while matches!(wait_for_child(pid, libc::WNOHANG), Ok(false)) {
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(1));
    }
    true
}

fn wait_ready(fd: RawFd, events: libc::c_short, deadline: Instant) -> io::Result<()> {
    let mut event = libc::pollfd {
        fd,
        events,
        revents: 0,
    };
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(ErrorKind::TimedOut.into());
        }
        let millis = remaining
            .as_nanos()
            .div_ceil(1_000_000)
            .min(i32::MAX as u128) as i32;
        // The stack event pointer stays live for this call, and the socket is still open.
        match unsafe { libc::poll(&mut event, 1, millis) } {
            ..0 => {
                let error = io::Error::last_os_error();
                if error.kind() != ErrorKind::Interrupted {
                    return Err(error);
                }
            }
            0 => return Err(ErrorKind::TimedOut.into()),
            _ => return Ok(()),
        }
    }
}

fn write_all(stream: &mut UnixStream, mut data: &[u8], deadline: Instant) -> io::Result<()> {
    while !data.is_empty() && Instant::now() < deadline {
        match stream.write(data) {
            Ok(0) => return Err(ErrorKind::WriteZero.into()),
            Ok(n) => data = &data[n..],
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                wait_ready(stream.as_raw_fd(), libc::POLLOUT, deadline)?
            }
            Err(error) => return Err(error),
        }
    }
    if data.is_empty() {
        Ok(())
    } else {
        Err(ErrorKind::TimedOut.into())
    }
}

fn read_all(mut stream: &UnixStream, mut data: &mut [u8], deadline: Instant) -> io::Result<()> {
    while !data.is_empty() && Instant::now() < deadline {
        match stream.read(data) {
            Ok(0) => return Err(ErrorKind::UnexpectedEof.into()),
            Ok(n) => data = &mut data[n..],
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                wait_ready(stream.as_raw_fd(), libc::POLLIN, deadline)?
            }
            Err(error) => return Err(error),
        }
    }
    if data.is_empty() {
        Ok(())
    } else {
        Err(ErrorKind::TimedOut.into())
    }
}
