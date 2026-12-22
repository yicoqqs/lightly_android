use super::*;

const MAGIC: &[u8; 16] = b"LIGHTLY-PART-001";
const MAX: usize = 4 * 1024 * 1024;
const BAD: &str = "续传信息不完整或已损坏，请在原设备暂停任务后重新复制";

fn trailer(path: &Path) -> Result<Option<(u64, Value)>, String> {
    let mut f = match fs::File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.to_string()),
    };
    let size = f.metadata().map_err(|e| e.to_string())?.len();
    if size < 52 {
        return Ok(None);
    }
    f.seek(SeekFrom::End(-52)).map_err(|e| e.to_string())?;
    let mut tail = [0u8; 52];
    f.read_exact(&mut tail).map_err(|_| BAD)?;
    if &tail[36..] != MAGIC {
        return Ok(None);
    }
    let n = u32::from_le_bytes(tail[32..36].try_into().unwrap()) as usize;
    if n > MAX || n as u64 > size - 52 {
        return Err(BAD.into());
    }
    let len = size - 52 - n as u64;
    f.seek(SeekFrom::Start(len)).map_err(|_| BAD)?;
    let mut bytes = vec![0; n];
    f.read_exact(&mut bytes).map_err(|_| BAD)?;
    if Sha256::digest(&bytes)[..] != tail[..32] {
        return Err(BAD.into());
    }
    let m: Value = serde_json::from_slice(&bytes).map_err(|_| BAD)?;
    if m["length"] != len || m["version"] != 1 {
        return Err(BAD.into());
    }
    Ok(Some((len, m)))
}

pub(super) fn inspect(path: &Path) -> Result<Value, String> {
    if !path.is_absolute()
        || !path
            .extension()
            .is_some_and(|v| v.eq_ignore_ascii_case("clear-part"))
        || !fs::symlink_metadata(path).is_ok_and(|m| m.is_file())
    {
        return Err("请选择本地 .clear-part 临时文件".into());
    }
    let (_, m) = trailer(path)?
        .ok_or("文件没有续传信息。请先在原设备用新版暂停任务，或选择「定位续传文件」后再复制")?;
    let name = m["name"].as_str().ok_or(BAD)?;
    let total = m["total"].as_u64().ok_or(BAD)?;
    let completed = m["completed"].as_u64().ok_or(BAD)?;
    let length = m["length"].as_u64().ok_or(BAD)?;
    if name.is_empty()
        || name.len() > 200
        || sanitize_filename(name) != name
        || total > i64::MAX as u64
        || completed == 0
        || completed >= total
        || completed > length
        || length > total
        || (!m["source"].is_null() && !m["source"].is_string())
        || (!m["sha256"].is_null() && !m["sha256"].as_str().is_some_and(valid_hash))
    {
        return Err(BAD.into());
    }
    Ok(m)
}

pub(super) fn restore(t: &mut Task, path: &Path, token: &str) -> Result<(), String> {
    let m = inspect(path)?;
    let bad = "续传包的分段记录无效";
    if fingerprint(&m) != token
        || m["name"] != t.filename
        || path.parent() != Some(Path::new(&t.dir))
        || !path
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with(".lightly-import-")
        || Path::new(&t.part_path).exists()
    {
        return Err(BAD.into());
    }
    t.total = m["total"].as_u64().ok_or(bad)?;
    t.completed = m["completed"].as_u64().ok_or(bad)?;
    let ranges = m["ranges"].as_array().ok_or(bad)?;
    if t.completed == 0
        || t.completed >= t.total
        || t.total > i64::MAX as u64
        || ranges.len() > 100_000
    {
        return Err(bad.into());
    }
    let mut end = 0;
    for r in ranges {
        let start = r[0].as_u64().ok_or(bad)?;
        let len = r[1].as_u64().ok_or(bad)?;
        if start < end || start >= t.total || len == 0 || len > t.total - start {
            return Err(bad.into());
        }
        if start > end {
            t.segments.push(Segment {
                start: end,
                end: start - 1,
                done: 0,
            });
        }
        end = start + len;
        t.segments.push(Segment {
            start,
            end: end - 1,
            done: len,
        });
    }
    if end < t.total {
        t.segments.push(Segment {
            start: end,
            end: t.total - 1,
            done: 0,
        });
    }
    t.range_supported = true;
    let len = m["length"].as_u64().ok_or(bad)?;
    if end > t.total
        || len > t.total
        || len != trailer(path)?.ok_or(BAD)?.0
        || t.segments
            .iter()
            .any(|s| s.done > 0 && s.start + s.done > len)
        || t.segments.iter().map(|s| s.done).sum::<u64>() != t.completed
    {
        return Err(bad.into());
    }
    t.expected_sha256 = m["sha256"].as_str().map(|v| v.to_ascii_lowercase());
    t.import_check = Some(m);
    Ok(())
}

pub(super) fn fingerprint(m: &Value) -> String {
    format!("{:x}", Sha256::digest(m.to_string().as_bytes()))
}

pub(super) fn remote_generation(t: &Task) -> Option<u64> {
    (t.status == "active"
        && t.import_check.is_some()
        && t.comparing_generation == Some(t.generation)
        && t.verified_source_bytes < t.completed)
        .then_some(t.generation)
}

pub(super) fn verify(
    task: &Shared,
    generation: u64,
    t: &Task,
    http: &Client,
    m: &Value,
) -> Result<Option<String>, String> {
    use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine as _};
    // Only reuse a strong ETag for the identical URL. Renewed links and
    // legacy exports require byte comparison against the new source.
    let tag = m["validator"]
        .as_str()
        .filter(|v| v.len() > 1 && v.starts_with('"') && v.ends_with('"'));
    let tag = tag.filter(|_| m["source"] == t.source && !m["checksums"].is_null());
    if tag.is_none() && t.skip_remote_generation != Some(generation) {
        {
            let mut current = task.lock().map_err(|e| e.to_string())?;
            if current.status != "active" || current.generation != generation {
                return Err("核对已停止".into());
            }
            current.comparing_generation = Some(generation);
            current.verified_source_bytes = 0;
        }
        let result = quark_recovery::compare_ranges(task, generation, t, http, None);
        let mut current = task.lock().map_err(|e| e.to_string())?;
        if current.comparing_generation == Some(generation) {
            current.comparing_generation = None;
        }
        return result;
    }
    // Legacy files lack hashes. Still read every saved range to catch truncation.
    let hashes = if m["checksums"].is_null() {
        None
    } else {
        Some(m["checksums"].as_object().ok_or(BAD)?)
    };
    let mut file = fs::File::open(&t.part_path).map_err(|e| e.to_string())?;
    let mut buf = vec![0; 4 * 1024 * 1024];
    let mut verified = 0;
    for seg in t.segments.iter().filter(|s| s.done > 0) {
        file.seek(SeekFrom::Start(seg.start)).map_err(|_| BAD)?;
        let mut offset = seg.start;
        while offset <= seg.end {
            quark_recovery::report_verified(task, generation, verified)?;
            let record = hashes
                .map(|h| h.get(&offset.to_string()).ok_or(BAD))
                .transpose()?;
            let n = match record {
                Some(r) => r[0].as_u64().ok_or(BAD)?,
                None => (seg.end - offset + 1).min(buf.len() as u64),
            };
            if n == 0 || n > seg.end - offset + 1 || n > buf.len() as u64 {
                return Err(BAD.into());
            }
            let data = &mut buf[..n as usize];
            file.read_exact(data).map_err(|_| BAD)?;
            if record.is_some_and(|r| r[1] != STANDARD_NO_PAD.encode(Sha256::digest(data))) {
                return Err("续传文件分段校验失败，请重新复制".into());
            }
            offset += n;
            verified += n;
        }
    }
    Ok(tag.map(str::to_owned))
}

// Fragments are not sent by HTTP and can hold browser-only credentials.
pub(super) fn http_source(source: &str) -> Option<(&str, reqwest::Url)> {
    let raw = source.split('#').next()?;
    if raw.len() > 32 * 1024 || raw.contains('\\') || raw.chars().any(char::is_control) {
        return None;
    }
    let url = reqwest::Url::parse(raw).ok()?;
    (matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none())
    .then_some((raw, url))
}

enum Policy {
    Public,
    Confirm,
    Private,
}

fn classify(url: &reqwest::Url) -> Policy {
    let mut mode = Policy::Public;
    for (key, value) in url.query_pairs() {
        let key = key.to_ascii_lowercase().replace(['-', '_'], "");
        match key.as_str() {
            "password" | "passwd" | "pwd" | "apikey" | "secret" | "clientsecret"
            | "accesstoken" | "refreshtoken" | "idtoken" | "authorization" | "cookie"
            | "session" | "sessionid" | "jsessionid" | "phpsessid" => return Policy::Private,
            // Common file selectors, including APK distribution and model revisions.
            "revision" | "filepath" | "download" | "filename" | "id" | "fileid" | "name"
            | "version" | "versioncode" | "versionname" | "v" | "ver" | "platform" | "arch"
            | "os" | "lang" | "channel" | "package" | "packagename" | "appid" | "type"
            | "format" | "mirror" | "size" | "file" | "model" | "attachment"
                if !value.contains(['?', '&', '=']) => {}
            // A signature or an unfamiliar field may grant temporary access.
            _ => mode = Policy::Confirm,
        }
    }
    mode
}

pub(super) fn recoverable(source: &str) -> Option<&str> {
    let (raw, url) = http_source(source)?;
    match classify(&url) {
        Policy::Public => Some(raw),
        Policy::Confirm => Some(raw),
        Policy::Private => None,
    }
}

// Android does not persist block hashes. Compare the local bytes against
// the Windows records on a worker, without holding any task locks.
fn matches_blocks(m: &Value, task: &Task) -> bool {
    use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine as _};
    let Some(blocks) = m["checksums"].as_object() else {
        return false;
    };
    if blocks.is_empty() || m["completed"] != task.completed {
        return false;
    }
    let Ok(mut file) = fs::File::open(&task.part_path) else {
        return false;
    };
    let mut buf = vec![0; 4 * 1024 * 1024];
    let mut count = 0;
    let mut segments = task.segments.clone();
    segments.sort_by_key(|s| s.start);
    let mut end = 0;
    for seg in segments.iter().filter(|s| s.done > 0) {
        if seg.start < end || seg.start >= task.total || seg.done > task.total - seg.start {
            return false;
        }
        end = seg.start + seg.done;
        if file.seek(SeekFrom::Start(seg.start)).is_err() {
            return false;
        }
        let mut pos = seg.start;
        while pos < end {
            let Some(record) = blocks.get(&pos.to_string()) else {
                return false;
            };
            let Some(n) = record[0].as_u64() else {
                return false;
            };
            if n == 0 || n > buf.len() as u64 || n > end - pos {
                return false;
            }
            let data = &mut buf[..n as usize];
            if file.read_exact(data).is_err()
                || record[1] != STANDARD_NO_PAD.encode(Sha256::digest(data))
            {
                return false;
            }
            pos += n;
            count += 1;
        }
    }
    count == blocks.len()
}

pub(super) fn find_source(path: &Path, token: &str, tasks: &[Shared]) -> Result<Value, String> {
    let m = inspect(path)?;
    if fingerprint(&m) != token || !m["source"].is_null() {
        return Ok(Value::Null);
    }
    let mut found = None;
    for item in tasks {
        let task = {
            let t = item.lock().map_err(|e| e.to_string())?;
            if t.quark_file.is_some()
                || t.cloud_file.is_some()
                || t.douyin_video
                || t.bilibili_video
                || t.import_check.is_some()
                || m["total"] != t.total
                || m["name"] != t.filename
            {
                continue;
            }
            t.clone()
        };
        let Some(url) = recoverable(&task.source) else {
            continue;
        };
        let same = match (m["sha256"].as_str(), task.expected_sha256.as_deref()) {
            (Some(a), Some(b)) => a.eq_ignore_ascii_case(b),
            _ => matches_blocks(&m, &task),
        };
        if !same {
            continue;
        }
        if found.as_deref().is_some_and(|old: &str| old != url) {
            return Ok(Value::Null);
        }
        found = Some(url.to_owned());
    }
    Ok(json!(found))
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine as _};

    #[test]
    fn windows_sparse_import_checks_footer_ranges_and_payload() {
        let dir = std::env::temp_dir().join(format!("lightly-import-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(".lightly-import-test.clear-part");
        let digest = |v: &[u8]| STANDARD_NO_PAD.encode(Sha256::digest(v));
        let mut m = json!({"version":1,"length":6,"total":8,"completed":4,"name":"test.bin",
            "source":"https://example.org/test","validator":"\"v1\"","ranges":[[0,2],[4,2]],
            "checksums":{"0":[2,digest(b"ab")],"4":[2,digest(b"ef")]}});
        let write = |m: &Value| {
            let bytes = serde_json::to_vec(m).unwrap();
            let mut f = fs::File::create(&path).unwrap();
            f.write_all(b"ab00ef").unwrap();
            f.write_all(&bytes).unwrap();
            f.write_all(&Sha256::digest(&bytes)).unwrap();
            f.write_all(&(bytes.len() as u32).to_le_bytes()).unwrap();
            f.write_all(MAGIC).unwrap();
        };
        let mut t:Task=serde_json::from_value(json!({
            "gid":"http-test","source":m["source"],"dir":dir,"connections":1,"status":"active",
            "filename":"test.bin","output_path":"test.bin","part_path":dir.join("target.clear-part"),
            "total":0,"completed":0,"speed":0,"range_supported":false,"validator":null,
            "generation":1,"segments":[],"error":""
        })).unwrap();
        write(&m);
        restore(&mut t, &path, &fingerprint(&m)).unwrap();
        assert_eq!(
            t.segments.iter().map(|s| s.done).collect::<Vec<_>>(),
            vec![2, 0, 2, 0]
        );
        t.part_path = path.to_string_lossy().into_owned();
        let shared = Arc::new(Mutex::new(t.clone()));
        let client = Client::new();
        assert_eq!(
            verify(&shared, 1, &t, &client, &m).unwrap(),
            Some("\"v1\"".into())
        );
        m["source"] = Value::Null;
        t.skip_remote_generation = Some(1);
        assert_eq!(verify(&shared, 1, &t, &client, &m).unwrap(), None);
        t.comparing_generation = Some(1);
        assert_eq!(remote_generation(&t), Some(1));
        t.comparing_generation = Some(0);
        assert_eq!(remote_generation(&t), None);
        OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .write_all(b"x")
            .unwrap();
        assert!(verify(&shared, 1, &t, &client, &m).is_err());
        t.part_path = dir.join("target.clear-part").to_string_lossy().into_owned();
        m["source"] = Value::Null;
        write(&m);
        let token = fingerprint(&m);
        let mut local = t.clone();
        local.part_path = path.to_string_lossy().into_owned();
        local.import_check = None;
        let candidate = Arc::new(Mutex::new(local.clone()));
        let find = |items: &[Shared]| find_source(&path, &token, items).unwrap();
        assert_eq!(find(&[candidate.clone()]), local.source);
        local.source = "https://example.org/other".into();
        assert!(find(&[candidate.clone(), Arc::new(Mutex::new(local))]).is_null());
        candidate.lock().unwrap().source = "https://example.org/file?password=private".into();
        assert!(find(&[candidate.clone()]).is_null());
        candidate.lock().unwrap().source = "https://example.org/file".into();
        OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .write_all(b"x")
            .unwrap();
        assert!(find(&[candidate]).is_null());
        t.segments.clear();
        m["ranges"] = json!([[0, 2], [1, 2]]);
        write(&m);
        assert!(restore(&mut t, &path, &fingerprint(&m)).is_err());
        OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"x")
            .unwrap();
        assert!(inspect(&path).is_err());
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
