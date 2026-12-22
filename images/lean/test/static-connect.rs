// @trace order:3054-bviw
// A stand-in for a crt-static service binary: it reaches the inference
// endpoint only through TILLANDSIAS_INFERENCE_URL (an IP URL the host
// resolved), never by resolving a name, and prints one verdict line.
// Built by litmus:static-service-reaches-inference-by-ip-env with
//   rustc -O -C target-feature=+crt-static static-connect.rs
use std::net::TcpStream;
use std::time::Duration;

fn main() {
    let url = match std::env::var("TILLANDSIAS_INFERENCE_URL") {
        Ok(u) => u,
        Err(_) => {
            println!("FAIL: TILLANDSIAS_INFERENCE_URL is not set");
            std::process::exit(1);
        }
    };
    let hostport = url
        .trim_start_matches("http://")
        .trim_end_matches('/')
        .split('/')
        .next()
        .unwrap_or("");
    let addr = match hostport.parse::<std::net::SocketAddr>() {
        Ok(a) => a,
        Err(_) => {
            println!("FAIL: {url} does not carry an IP address and port");
            std::process::exit(1);
        }
    };
    match TcpStream::connect_timeout(&addr, Duration::from_secs(5)) {
        Ok(_) => println!("ok:static-connect:{addr}"),
        Err(e) => {
            println!("FAIL: connect {addr}: {e}");
            std::process::exit(1);
        }
    }
}
