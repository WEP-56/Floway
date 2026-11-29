fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("android") {
        // Cover every statically linked core dependency (TCP, UDP, QUIC, DNS,
        // DoH), including sockets created outside vp-transport.
        println!("cargo:rustc-cdylib-link-arg=-Wl,--wrap=socket");
        println!("cargo:rustc-cdylib-link-arg=-Wl,--wrap=getaddrinfo");
    }
}
