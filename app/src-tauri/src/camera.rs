//! Strictly loopback-only mock camera frame fetcher for Tauri Web UI (Issue #708 / #710).
//!
//! 生产严格 CSP 的 `connect-src` 只放行 `'self' ipc: http://ipc.localhost`，前端页面不能直接
//! `fetch("http://127.0.0.1:6769/frame.jpg")`；也不能为了模拟器 MOCK 通道放宽 CSP。
//! 本模块提供无任何 URL 参数的 Tauri 命令 `camera_fetch_mock_frame`：
//! - 目标写死为 `127.0.0.1:6769` + `GET /frame.jpg`，不接受前端传任何主机/端口/路径；
//! - 裸 `TcpStream` 直连，不跟随任何 HTTP 重定向（非 `200` 一律报错）；
//! - 连接、读写与总耗时上限 ≤ 2 秒，响应头上限 16 KiB，帧体上限 4 MiB；
//! - 校验 `Content-Type: image/jpeg` 与 JPEG SOI 魔数（`0xFF 0xD8`），返回 `data:image/jpeg;base64,...`
//!   （生产 CSP 的 `img-src` 已放行 `data:`）。
use std::io::{ErrorKind, Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::time::{Duration, Instant};

/// 模拟器 MOCK 摄像头通道的固定本机回环端口。
pub const MOCK_CAMERA_PORT: u16 = 6769;
/// 固定请求路径。
pub const MOCK_CAMERA_PATH: &str = "/frame.jpg";
/// 单帧最大字节数（4 MiB）。
pub const MAX_FRAME_BYTES: usize = 4 * 1024 * 1024;
/// 响应头最大字节数（16 KiB）。
const MAX_HEADER_BYTES: usize = 16 * 1024;
/// 连接、读写与整次拉取的超时上限（≤ 2s）。
pub const IO_TIMEOUT: Duration = Duration::from_secs(2);

/// 从本机模拟器 MOCK 通道 `http://127.0.0.1:6769/frame.jpg` 拉取一帧 JPEG，返回 data URL。
/// 严禁接收任何来自前端的 URL / host / port / path 参数；使用 `spawn_blocking` 避免阻塞 UI 主线程。
#[tauri::command]
pub async fn camera_fetch_mock_frame() -> Result<String, String> {
    tauri::async_runtime::spawn_blocking(|| fetch_mock_frame_from_loopback_port(MOCK_CAMERA_PORT))
        .await
        .map_err(|error| format!("camera fetch task failed: {error}"))?
}

/// 仅供本模块与测试使用：只允许连接 `127.0.0.1:<port>` 并请求固定路径 `/frame.jpg`。
pub fn fetch_mock_frame_from_loopback_port(port: u16) -> Result<String, String> {
    fetch_mock_frame_from_loopback_port_with_timeout(port, IO_TIMEOUT)
}

/// 同上，但允许测试注入更短超时以验证超时路径（超时值仍被钳制在 `IO_TIMEOUT` 以内）。
pub fn fetch_mock_frame_from_loopback_port_with_timeout(
    port: u16,
    timeout: Duration,
) -> Result<String, String> {
    let timeout = timeout.min(IO_TIMEOUT);
    let deadline = Instant::now() + timeout;
    let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let mut stream =
        TcpStream::connect_timeout(&addr, timeout).map_err(|error| format!("connect failed: {error}"))?;
    let remaining = remaining_until(deadline)?;
    stream
        .set_write_timeout(Some(remaining))
        .map_err(|error| format!("set write timeout failed: {error}"))?;
    stream
        .set_read_timeout(Some(remaining))
        .map_err(|error| format!("set read timeout failed: {error}"))?;

    let request = format!(
        "GET {MOCK_CAMERA_PATH} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\nAccept: image/jpeg\r\n\r\n"
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|error| format!("write request failed: {error}"))?;

    let body = read_jpeg_http_response(&mut stream, deadline)?;
    Ok(format!("data:image/jpeg;base64,{}", encode_base64(&body)))
}

fn remaining_until(deadline: Instant) -> Result<Duration, String> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|remaining| !remaining.is_zero())
        .ok_or_else(|| "camera request timed out".to_string())
}

fn read_jpeg_http_response(stream: &mut TcpStream, deadline: Instant) -> Result<Vec<u8>, String> {
    let mut raw = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        if let Some(pos) = find_header_end(&raw) {
            break pos;
        }
        if raw.len() >= MAX_HEADER_BYTES {
            return Err("HTTP response headers too large".into());
        }
        let remaining = remaining_until(deadline)?;
        let _ = stream.set_read_timeout(Some(remaining));
        match stream.read(&mut chunk) {
            Ok(0) => return Err("unexpected EOF before HTTP headers completed".into()),
            Ok(n) => {
                raw.extend_from_slice(&chunk[..n]);
                if raw.len() > MAX_HEADER_BYTES + 4 && find_header_end(&raw).is_none() {
                    return Err("HTTP response headers too large".into());
                }
            }
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(error) => return Err(format!("read response failed: {error}")),
        }
    };

    let header_bytes = &raw[..header_end];
    let header_text =
        std::str::from_utf8(header_bytes).map_err(|_| "HTTP response headers are not valid UTF-8".to_string())?;
    let mut lines = header_text.split("\r\n");
    let status_line = lines.next().ok_or_else(|| "missing HTTP status line".to_string())?;
    let status_code = parse_status_code(status_line)?;
    // 不跟随任何重定向，也不接受非 200 状态码。
    if status_code != 200 {
        return Err(format!("unexpected HTTP status: {status_code}"));
    }

    let mut content_length: Option<usize> = None;
    let mut content_type: Option<String> = None;
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((name, value)) = line.split_once(':') else {
            return Err("malformed HTTP header".into());
        };
        let name = name.trim().to_ascii_lowercase();
        let value = value.trim();
        match name.as_str() {
            "content-length" => {
                let parsed = value
                    .parse::<usize>()
                    .map_err(|_| "invalid Content-Length header".to_string())?;
                if let Some(prev) = content_length {
                    if prev != parsed {
                        return Err("conflicting Content-Length headers".into());
                    }
                }
                if parsed > MAX_FRAME_BYTES {
                    return Err(format!("JPEG frame exceeds {MAX_FRAME_BYTES} bytes"));
                }
                content_length = Some(parsed);
            }
            "content-type" => {
                let media_type = value
                    .split(';')
                    .next()
                    .unwrap_or("")
                    .trim()
                    .to_ascii_lowercase();
                content_type = Some(media_type);
            }
            "transfer-encoding" => {
                if !value.eq_ignore_ascii_case("identity") {
                    return Err(format!("unsupported Transfer-Encoding: {value}"));
                }
            }
            _ => {}
        }
    }

    if content_type.as_deref() != Some("image/jpeg") {
        return Err("non-JPEG Content-Type".into());
    }

    let body_start = header_end + 4;
    let initial_body = &raw[body_start..];
    if initial_body.len() > MAX_FRAME_BYTES {
        return Err(format!("JPEG frame exceeds {MAX_FRAME_BYTES} bytes"));
    }

    let mut body = Vec::with_capacity(content_length.unwrap_or(initial_body.len()).min(MAX_FRAME_BYTES));
    body.extend_from_slice(initial_body);

    if let Some(expected) = content_length {
        if body.len() > expected {
            body.truncate(expected);
        }
        while body.len() < expected {
            let remaining = remaining_until(deadline)?;
            let _ = stream.set_read_timeout(Some(remaining));
            let want = (expected - body.len()).min(chunk.len());
            match stream.read(&mut chunk[..want]) {
                Ok(0) => return Err("truncated JPEG response".into()),
                Ok(n) => body.extend_from_slice(&chunk[..n]),
                Err(error) if error.kind() == ErrorKind::Interrupted => continue,
                Err(error) => return Err(format!("read body failed: {error}")),
            }
        }
    } else {
        loop {
            let remaining = remaining_until(deadline)?;
            let _ = stream.set_read_timeout(Some(remaining));
            match stream.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    if body.len().saturating_add(n) > MAX_FRAME_BYTES {
                        return Err(format!("JPEG frame exceeds {MAX_FRAME_BYTES} bytes"));
                    }
                    body.extend_from_slice(&chunk[..n]);
                }
                Err(error) if error.kind() == ErrorKind::Interrupted => continue,
                Err(error) => return Err(format!("read body failed: {error}")),
            }
        }
    }

    validate_jpeg_bytes(&body)?;
    Ok(body)
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|window| window == b"\r\n\r\n")
}

fn parse_status_code(status_line: &str) -> Result<u16, String> {
    let mut parts = status_line.split_whitespace();
    let version = parts.next().ok_or_else(|| "missing HTTP version".to_string())?;
    if version != "HTTP/1.1" && version != "HTTP/1.0" {
        return Err(format!("unsupported HTTP version: {version}"));
    }
    let code_str = parts.next().ok_or_else(|| "missing HTTP status code".to_string())?;
    if code_str.len() != 3 || !code_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!("invalid HTTP status code: {code_str}"));
    }
    code_str
        .parse::<u16>()
        .map_err(|_| format!("invalid HTTP status code: {code_str}"))
}

/// 校验 JPEG 响应体：非空（> 4 字节，与原生 CameraView 一致）、不超过 4 MiB、且以 JPEG SOI（`0xFF 0xD8`）开头。
pub fn validate_jpeg_bytes(bytes: &[u8]) -> Result<(), String> {
    if bytes.len() <= 4 {
        return Err("JPEG frame is too short".into());
    }
    if bytes.len() > MAX_FRAME_BYTES {
        return Err(format!("JPEG frame exceeds {MAX_FRAME_BYTES} bytes"));
    }
    if bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return Err("response body is not a JPEG (missing 0xFF 0xD8 SOI)".into());
    }
    Ok(())
}

/// 标准 RFC 4648 Base64 编码（零额外 crate 依赖）。
pub fn encode_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    let mut chunks = input.chunks_exact(3);
    for chunk in &mut chunks {
        let n = ((chunk[0] as u32) << 16) | ((chunk[1] as u32) << 8) | (chunk[2] as u32);
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 6) & 0x3F) as usize] as char);
        out.push(TABLE[(n & 0x3F) as usize] as char);
    }
    match chunks.remainder() {
        [a] => {
            let n = (*a as u32) << 16;
            out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
            out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
            out.push('=');
            out.push('=');
        }
        [a, b] => {
            let n = ((*a as u32) << 16) | ((*b as u32) << 8);
            out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
            out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
            out.push(TABLE[((n >> 6) & 0x3F) as usize] as char);
            out.push('=');
        }
        _ => {}
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    fn serve_once(response: Vec<u8>) -> u16 {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("bind loopback");
        let port = listener.local_addr().expect("local addr").port();
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut req = [0u8; 1024];
                let _ = stream.read(&mut req);
                let _ = stream.write_all(&response);
                let _ = stream.flush();
            }
        });
        port
    }

    #[test]
    fn base64_matches_rfc4648_vectors() {
        assert_eq!(encode_base64(b""), "");
        assert_eq!(encode_base64(b"f"), "Zg==");
        assert_eq!(encode_base64(b"fo"), "Zm8=");
        assert_eq!(encode_base64(b"foo"), "Zm9v");
        assert_eq!(encode_base64(b"foob"), "Zm9vYg==");
        assert_eq!(encode_base64(b"fooba"), "Zm9vYmE=");
        assert_eq!(encode_base64(b"foobar"), "Zm9vYmFy");
        assert_eq!(encode_base64(&[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]), "/9j/4AAQ");
    }

    #[test]
    fn fetches_valid_jpeg_over_loopback_and_returns_data_url() {
        let jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0xFF, 0xD9];
        let mut response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            jpeg.len()
        )
        .into_bytes();
        response.extend_from_slice(&jpeg);
        let port = serve_once(response);

        let url = fetch_mock_frame_from_loopback_port(port).expect("valid JPEG must succeed");
        assert_eq!(url, format!("data:image/jpeg;base64,{}", encode_base64(&jpeg)));
    }

    #[test]
    fn rejects_redirects_without_following() {
        let response = b"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/other.jpg\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec();
        let port = serve_once(response);
        let err = fetch_mock_frame_from_loopback_port(port).expect_err("302 redirect must be rejected");
        assert!(err.contains("302"), "error should mention status 302: {err}");
    }

    #[test]
    fn rejects_non_jpeg_soi_and_non_jpeg_content_type() {
        let png = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
        let mut bad_soi = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            png.len()
        )
        .into_bytes();
        bad_soi.extend_from_slice(&png);
        let port = serve_once(bad_soi);
        let err = fetch_mock_frame_from_loopback_port(port).expect_err("non-JPEG SOI must fail");
        assert!(err.contains("SOI"), "expected SOI error: {err}");

        let jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
        let mut bad_ct = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            jpeg.len()
        )
        .into_bytes();
        bad_ct.extend_from_slice(&jpeg);
        let port2 = serve_once(bad_ct);
        assert!(fetch_mock_frame_from_loopback_port(port2).is_err(), "text/html must be rejected");
    }

    #[test]
    fn rejects_frames_exceeding_4mib_cap() {
        let too_big_header = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            MAX_FRAME_BYTES + 1
        )
        .into_bytes();
        let port = serve_once(too_big_header);
        let err = fetch_mock_frame_from_loopback_port(port).expect_err("oversized Content-Length must fail");
        assert!(err.contains("exceeds"), "expected size cap error: {err}");

        // Streamed without Content-Length exceeding 4 MiB must also be rejected
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("bind loopback");
        let stream_port = listener.local_addr().expect("local addr").port();
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut req = [0u8; 1024];
                let _ = stream.read(&mut req);
                let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nConnection: close\r\n\r\n");
                let mut block = vec![0u8; 64 * 1024];
                block[0] = 0xFF;
                block[1] = 0xD8;
                let mut sent = 0usize;
                while sent <= MAX_FRAME_BYTES + 64 * 1024 {
                    if stream.write_all(&block).is_err() {
                        break;
                    }
                    sent += block.len();
                }
            }
        });
        let err = fetch_mock_frame_from_loopback_port(stream_port).expect_err("streamed >4MiB must fail");
        assert!(err.contains("exceeds"), "expected streaming size cap error: {err}");
    }

    #[test]
    fn enforces_timeout_when_server_stalls() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("bind loopback");
        let port = listener.local_addr().expect("local addr").port();
        let _server = std::thread::spawn(move || {
            if let Ok((_stream, _)) = listener.accept() {
                std::thread::sleep(Duration::from_secs(3));
            }
        });
        let started = Instant::now();
        let err = fetch_mock_frame_from_loopback_port_with_timeout(port, Duration::from_millis(250))
            .expect_err("stalled server must time out");
        assert!(started.elapsed() < Duration::from_secs(2), "timeout took too long: {:?}", started.elapsed());
        assert!(!err.is_empty());
    }
}
