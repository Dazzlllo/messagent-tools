//! OS-specific definitions.

// Android is a linux target with bionic as its libc, and this crate's `linux` module describes the kernel's
// line discipline, which bionic shares. The one difference that matters — the shape of `struct termios` — is
// handled inside `linux` itself, so the module is reused rather than copied.
#[cfg(any(target_os = "linux", target_os = "android"))] pub use self::linux as target;
#[cfg(target_os = "macos")] pub use self::macos as target;
#[cfg(target_os = "freebsd")] pub use self::freebsd as target;
#[cfg(target_os = "openbsd")] pub use self::openbsd as target;

#[cfg(any(target_os = "linux", target_os = "android"))] pub mod linux;
#[cfg(target_os = "macos")] pub mod macos;
#[cfg(target_os = "freebsd")] pub mod freebsd;
#[cfg(target_os = "openbsd")] pub mod openbsd;
