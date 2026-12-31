//! ORDER 3124-twya: R2 through its S3 address, signed on this host.
//!
//! @trace order:3124-twya
//! (design: openspec/changes/r2-storage-tools)
//!
//! [`Store`] is the seam: a gateway can take the place of [`S3`] later and no
//! tool changes. The key signs here and never leaves this process.

use base64::Engine;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use std::time::Duration;

/// One answer: enough for the gate and the caller, never a header dump.
pub(crate) struct Answer {
    pub status: u16,
    pub retry_after_s: Option<u64>,
    pub body: Vec<u8>,
    pub size: Option<u64>,
    /// Hex, as storage itself keeps it.
    pub sha256: Option<String>,
    /// Hex, as we wrote it beside the content.
    pub note: Option<String>,
}

pub(crate) trait Store: Send + Sync {
    /// Store new content; 412 when the name is taken.
    fn put(
        &self,
        bucket: &str,
        key: &str,
        body: &[u8],
        sha256: &str,
        kind: &str,
    ) -> Result<Answer, String>;
    fn head(&self, bucket: &str, key: &str) -> Result<Answer, String>;
    fn get(&self, bucket: &str, key: &str) -> Result<Answer, String>;
    fn delete(&self, bucket: &str, key: &str) -> Result<Answer, String>;
    /// One page of at most 1000, as the ListObjectsV2 XML.
    fn list(&self, bucket: &str, prefix: &str, from: Option<&str>) -> Result<Answer, String>;
}

pub(crate) struct S3 {
    /// `https://<account>.r2.cloudflarestorage.com`
    pub endpoint: String,
    pub id: String,
    pub secret: String,
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

pub(crate) fn sha256_hex(b: &[u8]) -> String {
    hex(&Sha256::digest(b))
}

/// RFC 3986, as the signature wants it; `/` stays in a path.
fn encode(s: &str, keep_slash: bool) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) || (keep_slash && b == b'/') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn mac(key: &[u8], text: &str) -> Vec<u8> {
    let mut m = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes any key length");
    m.update(text.as_bytes());
    m.finalize().into_bytes().to_vec()
}

struct Signing<'a> {
    id: &'a str,
    secret: &'a str,
    region: &'a str,
    /// `20130524T000000Z`
    time: &'a str,
}

/// AWS Signature Version 4. `query` and `headers` are sorted by name, header
/// names in lower case; `path` and `query` are already encoded.
fn authorization(
    s: &Signing,
    method: &str,
    path: &str,
    query: &str,
    headers: &[(String, String)],
    body_sha256: &str,
) -> String {
    let names = headers
        .iter()
        .map(|h| h.0.as_str())
        .collect::<Vec<_>>()
        .join(";");
    let lines: String = headers.iter().map(|(k, v)| format!("{k}:{v}\n")).collect();
    let request = format!("{method}\n{path}\n{query}\n{lines}\n{names}\n{body_sha256}");
    let day = &s.time[..8];
    let scope = format!("{day}/{}/s3/aws4_request", s.region);
    let text = format!(
        "AWS4-HMAC-SHA256\n{}\n{scope}\n{}",
        s.time,
        sha256_hex(request.as_bytes())
    );
    let mut key = mac(format!("AWS4{}", s.secret).as_bytes(), day);
    for part in [s.region, "s3", "aws4_request"] {
        key = mac(&key, part);
    }
    format!(
        "AWS4-HMAC-SHA256 Credential={}/{scope},SignedHeaders={names},Signature={}",
        s.id,
        hex(&mac(&key, &text))
    )
}

impl S3 {
    fn send(
        &self,
        method: reqwest::Method,
        path: &str,
        query: &str,
        extra: &[(&str, String)],
        body: &[u8],
        timeout_s: u64,
    ) -> Result<Answer, String> {
        let base = self.endpoint.trim_end_matches('/');
        let host = base.split("://").nth(1).ok_or("request-build")?;
        let time = chrono::Utc::now().format("%Y%m%dT%H%M%SZ").to_string();
        let body_sha = sha256_hex(body);
        let mut headers: Vec<(String, String)> = vec![
            ("host".into(), host.into()),
            ("x-amz-content-sha256".into(), body_sha.clone()),
            ("x-amz-date".into(), time.clone()),
        ];
        headers.extend(extra.iter().map(|(k, v)| (k.to_string(), v.clone())));
        headers.sort();
        let signing = Signing {
            id: &self.id,
            secret: &self.secret,
            region: "auto",
            time: &time,
        };
        let auth = authorization(&signing, method.as_str(), path, query, &headers, &body_sha);
        let url = if query.is_empty() {
            format!("{base}{path}")
        } else {
            format!("{base}{path}?{query}")
        };
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| "runtime".to_string())?;
        // Fixed words only: reqwest's own text names the address.
        let word = |e: reqwest::Error| {
            if e.is_timeout() {
                "timeout"
            } else if e.is_connect() {
                "connect"
            } else if e.is_builder() {
                "request-build"
            } else {
                "request"
            }
            .to_string()
        };
        rt.block_on(async {
            let client = reqwest::Client::builder()
                .connect_timeout(Duration::from_secs(10))
                .timeout(Duration::from_secs(timeout_s))
                // The signature is for this address only.
                .redirect(reqwest::redirect::Policy::none())
                .build()
                .map_err(word)?;
            let mut r = client.request(method, url).header("authorization", auth);
            for (k, v) in headers.iter().filter(|h| h.0 != "host") {
                r = r.header(k, v);
            }
            let resp = r.body(body.to_vec()).send().await.map_err(word)?;
            let get = |n: &str| Some(resp.headers().get(n)?.to_str().ok()?.trim().to_string());
            let sha256 = get("x-amz-checksum-sha256")
                .and_then(|b| base64::engine::general_purpose::STANDARD.decode(b).ok())
                .filter(|b| b.len() == 32)
                .map(|b| hex(&b));
            let note = get("x-amz-meta-sha256").filter(|s| s.len() == 64);
            let (status, retry, size) = (
                resp.status().as_u16(),
                get("retry-after").and_then(|v| v.parse::<u64>().ok()),
                get("content-length").and_then(|v| v.parse().ok()),
            );
            Ok(Answer {
                status,
                retry_after_s: retry.map(|s| s.min(600)),
                size,
                sha256,
                note,
                body: resp.bytes().await.map_err(word)?.to_vec(),
            })
        })
    }

    fn path(bucket: &str, key: &str) -> String {
        format!("/{}/{}", encode(bucket, false), encode(key, true))
    }
}

impl Store for S3 {
    fn put(
        &self,
        bucket: &str,
        key: &str,
        body: &[u8],
        sha256: &str,
        kind: &str,
    ) -> Result<Answer, String> {
        let raw: Vec<u8> = (0..sha256.len() / 2)
            .filter_map(|i| u8::from_str_radix(&sha256[i * 2..i * 2 + 2], 16).ok())
            .collect();
        let extra = [
            ("content-type", kind.to_string()),
            ("if-none-match", "*".to_string()),
            (
                "x-amz-checksum-sha256",
                base64::engine::general_purpose::STANDARD.encode(raw),
            ),
            ("x-amz-meta-sha256", sha256.to_string()),
        ];
        let path = Self::path(bucket, key);
        self.send(reqwest::Method::PUT, &path, "", &extra, body, 600)
    }
    fn head(&self, bucket: &str, key: &str) -> Result<Answer, String> {
        let extra = [("x-amz-checksum-mode", "ENABLED".to_string())];
        self.send(
            reqwest::Method::HEAD,
            &Self::path(bucket, key),
            "",
            &extra,
            b"",
            15,
        )
    }
    fn get(&self, bucket: &str, key: &str) -> Result<Answer, String> {
        self.send(
            reqwest::Method::GET,
            &Self::path(bucket, key),
            "",
            &[],
            b"",
            45,
        )
    }
    fn delete(&self, bucket: &str, key: &str) -> Result<Answer, String> {
        self.send(
            reqwest::Method::DELETE,
            &Self::path(bucket, key),
            "",
            &[],
            b"",
            15,
        )
    }
    fn list(&self, bucket: &str, prefix: &str, from: Option<&str>) -> Result<Answer, String> {
        let mut q = String::new();
        if let Some(t) = from {
            q = format!("continuation-token={}&", encode(t, false));
        }
        q.push_str(&format!("list-type=2&prefix={}", encode(prefix, false)));
        let path = format!("/{}", encode(bucket, false));
        self.send(reqwest::Method::GET, &path, &q, &[], b"", 15)
    }
}

/// One listed object: name, size, date.
pub(crate) type Listed = (String, u64, String);

/// The parts of a ListObjectsV2 answer we use. `None` when it is not one.
pub(crate) fn listing(xml: &[u8]) -> Option<(Vec<Listed>, Option<String>)> {
    let xml = std::str::from_utf8(xml).ok()?;
    if !xml.contains("<ListBucketResult") {
        return None;
    }
    fn tag(s: &str, name: &str) -> Option<String> {
        let from = s.split_once(&format!("<{name}>"))?.1;
        let v = from.split_once(&format!("</{name}>"))?.0;
        Some(
            v.replace("&lt;", "<")
                .replace("&gt;", ">")
                .replace("&quot;", "\"")
                .replace("&apos;", "'")
                .replace("&#39;", "'")
                .replace("&amp;", "&"),
        )
    }
    let mut out = Vec::new();
    for part in xml.split("<Contents>").skip(1) {
        let one = part.split_once("</Contents>")?.0;
        out.push((
            tag(one, "Key")?,
            tag(one, "Size")?.parse().ok()?,
            tag(one, "LastModified").unwrap_or_default(),
        ));
    }
    let next = match tag(xml, "IsTruncated").as_deref() {
        Some("true") => Some(tag(xml, "NextContinuationToken")?),
        _ => None,
    };
    Some((out, next))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// AWS's own published example ("GET Object", header-based auth).
    #[test]
    fn r2_store_signs_as_the_published_example() {
        let s = Signing {
            id: "example-id",
            secret: concat!("wJalrXUtnFEMI/K7MDENG", "/bPxRfiCYEXAMPLEKEY"),
            region: "us-east-1",
            time: "20130524T000000Z",
        };
        let empty = sha256_hex(b"");
        let h = [
            ("host", "examplebucket.s3.amazonaws.com"),
            ("range", "bytes=0-9"),
            ("x-amz-content-sha256", empty.as_str()),
            ("x-amz-date", "20130524T000000Z"),
        ]
        .map(|(k, v)| (k.to_string(), v.to_string()));
        let a = authorization(&s, "GET", "/test.txt", "", &h, &empty);
        assert!(
            a.ends_with(
                "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
            ),
            "{a}"
        );
    }

    #[test]
    fn r2_store_reads_a_listing_and_refuses_what_is_not_one() {
        let xml = b"<?xml?><ListBucketResult><IsTruncated>true</IsTruncated><Contents><Key>a &amp; b.mp4</Key><LastModified>2026-12-31T00:00:00Z</LastModified><Size>7</Size></Contents><NextContinuationToken>t/1</NextContinuationToken></ListBucketResult>";
        let (l, next) = listing(xml).unwrap();
        assert_eq!(
            l,
            [(
                "a & b.mp4".to_string(),
                7,
                "2026-12-31T00:00:00Z".to_string()
            )]
        );
        assert_eq!(next.as_deref(), Some("t/1"));
        assert!(listing(b"<Error/>").is_none());
        // Truncated without a token must not read as the end.
        assert!(
            listing(b"<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>")
                .is_none()
        );
    }

    #[test]
    fn r2_store_encodes_names_once() {
        assert_eq!(S3::path("b", "a b/ü+.mp4"), "/b/a%20b/%C3%BC%2B.mp4");
        assert_eq!(encode("a/b", false), "a%2Fb");
    }
}
